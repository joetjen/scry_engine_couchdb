defmodule Scry.Engine.CouchDB.Conn do
  @moduledoc """
  Wraps the base URL and credentials of a reachable CouchDB server -- no
  actual connection exists to open at all, unlike most other adapters
  in this family: CouchDB's own REST API is plain, stateless JSON-over-
  HTTP, the identical shape `Scry.Engine.Elasticsearch.Conn`'s own
  moduledoc already documents (`req`'s own connection pooling, via
  `Finch`, is managed transparently underneath every individual
  request). Unlike Elasticsearch's own stock, security-disabled local
  container, a real CouchDB server always requires HTTP Basic Auth once
  an admin user is configured (confirmed directly -- an unauthenticated
  request against a real container returns a clean `401`), so `auth` is
  a required field here, not an afterthought.

  Every read/write this package issues goes through `all_dbs/1`/
  `all_docs/2`/`limited_docs/3`/`create_db/2`/`insert_doc/3` here, never a
  raw `Req.get/post` call directly from `Scry.Engine.CouchDB` itself --
  `_id`/`_rev` (CouchDB's own document-identity/revision fields, always
  present, confirmed directly) are stripped from every row before it
  reaches any of `Scry.Core.QueryOps`'s own generic evaluation --
  `Scry.Document.Conn`'s own reference rows have no implicit fields
  like these at all -- and every `Req.*` call already returns/raises in
  a shape this module normalizes into the one two-tuple shape every
  caller in this package needs to handle.
  """

  @type t :: %__MODULE__{base_url: String.t(), auth: {String.t(), String.t()}}

  @enforce_keys [:auth]
  defstruct base_url: "http://localhost:5984", auth: nil

  @doc """
  Wraps `base_url` (default `"http://localhost:5984"`, a stock local
  CouchDB container) and `auth` (a required `{username, password}` pair
  -- every real CouchDB server needs one once an admin user exists,
  confirmed directly).
  """
  @spec open(keyword()) :: {:ok, t()}
  def open(opts \\ []) do
    base_url =
      opts |> Keyword.get(:base_url, "http://localhost:5984") |> String.trim_trailing("/")

    auth = Keyword.fetch!(opts, :auth)
    {:ok, %__MODULE__{base_url: base_url, auth: auth}}
  end

  @doc """
  Every real database name on the server, CouchDB's own `_`-prefixed
  system databases (`_users`, `_replicator`, `_global_changes`, ...)
  excluded -- `DEEP`'s own cross-database matching, and `PARENT`/
  `SIBLINGS`/`ANCESTORS`'s own relative-database resolution, both need
  the full set to filter against. Every real tree-key-derived database
  name this package itself creates always starts with a letter (CouchDB
  itself enforces this), so filtering on a leading `_` cleanly excludes
  only CouchDB's own reserved databases, never a real one.
  """
  @spec all_dbs(t()) :: {:ok, [String.t()]} | {:error, {:query_error, term()}}
  def all_dbs(%__MODULE__{} = conn) do
    case get(conn, "/_all_dbs") do
      {:ok, names} -> {:ok, Enum.reject(names, &String.starts_with?(&1, "_"))}
      {:error, _} = error -> error
    end
  end

  @doc """
  Every document in `db` (`_id`/`_rev` stripped), unfiltered -- ordinary
  `WHERE`/etc. apply generically afterward, never pushed down here
  (this package's own moduledoc has the full reasoning). `{:error,
  :not_found}` when `db` doesn't exist at all -- a real, confirmed
  divergence from `scry_engine_mongodb_driver`'s own `find/2`: CouchDB
  requires a database to be explicitly created before anything can be
  queried from it (`GET /{db}/_all_docs` against a nonexistent database
  returns a real, clean `404`, confirmed directly), unlike MongoDB's own
  implicit-collection-creation-on-write model -- `Scry.Engine.CouchDB`'s
  own moduledoc has the full "why this one adapter matches the
  reference's own strict behavior instead of diverging from it" story.
  """
  @spec all_docs(t(), String.t()) ::
          {:ok, [map()]} | {:error, :not_found} | {:error, {:query_error, term()}}
  def all_docs(%__MODULE__{} = conn, db) when is_binary(db) do
    fetch_docs(conn, "/#{db}/_all_docs", include_docs: true)
  end

  @doc "Up to `limit` documents from `db` (`_id`/`_rev` stripped) -- `PARENT`/`ANCESTORS`'s own \"first row only\" simplification uses `limit: 1`; `describe_source/2` uses a larger sample."
  @spec limited_docs(t(), String.t(), pos_integer()) ::
          {:ok, [map()]} | {:error, :not_found} | {:error, {:query_error, term()}}
  def limited_docs(%__MODULE__{} = conn, db, limit) when is_binary(db) and is_integer(limit) do
    fetch_docs(conn, "/#{db}/_all_docs", include_docs: true, limit: limit)
  end

  defp fetch_docs(conn, path, params) do
    case get(conn, path, params) do
      {:ok, %{"rows" => rows}} -> {:ok, rows |> Enum.map(& &1["doc"]) |> Enum.map(&strip_meta/1)}
      {:error, :not_found} = error -> error
      {:error, _} = error -> error
    end
  end

  @doc "Creates database `db` if it doesn't already exist -- idempotent, since a `412` (already exists) is treated the same as a fresh `201`."
  @spec create_db(t(), String.t()) :: :ok | {:error, {:query_error, term()}}
  def create_db(%__MODULE__{base_url: base_url, auth: auth}, db) when is_binary(db) do
    case Req.put(base_url <> "/" <> db, auth: {:basic, basic_auth(auth)}) do
      {:ok, %Req.Response{status: status}} when status in [201, 412] -> :ok
      {:ok, %Req.Response{body: body}} -> {:error, {:query_error, body}}
      {:error, reason} -> {:error, {:query_error, reason}}
    end
  end

  @doc "Inserts `doc` (a plain map) into `db`, letting CouchDB generate its own `_id`."
  @spec insert_doc(t(), String.t(), map()) :: :ok | {:error, {:query_error, term()}}
  def insert_doc(%__MODULE__{base_url: base_url, auth: auth}, db, doc) when is_binary(db) do
    case Req.post(base_url <> "/" <> db, auth: {:basic, basic_auth(auth)}, json: doc) do
      {:ok, %Req.Response{status: status}} when status in 200..299 -> :ok
      {:ok, %Req.Response{body: body}} -> {:error, {:query_error, body}}
      {:error, reason} -> {:error, {:query_error, reason}}
    end
  end

  defp get(%__MODULE__{base_url: base_url, auth: auth}, path, params \\ []) do
    case Req.get(base_url <> path, auth: {:basic, basic_auth(auth)}, params: params) do
      {:ok, %Req.Response{status: 200, body: body}} -> {:ok, body}
      {:ok, %Req.Response{status: 404}} -> {:error, :not_found}
      {:ok, %Req.Response{body: body}} -> {:error, {:query_error, body}}
      {:error, reason} -> {:error, {:query_error, reason}}
    end
  end

  defp basic_auth({username, password}), do: username <> ":" <> password

  defp strip_meta(doc), do: Map.drop(doc, ["_id", "_rev"])
end
