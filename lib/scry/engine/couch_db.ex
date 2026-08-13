defmodule Scry.Engine.CouchDB do
  @moduledoc """
  A real `Scry.Core.EngineBehaviour` implementation over CouchDB, via
  [`req`](https://hex.pm/packages/req) -- not a dedicated CouchDB
  client. Replaces `scry_document`'s own in-memory reference
  implementation (`Scry.Document.Executor`) with genuine database-
  backed `DEEP`/`PARENT`/`SIBLINGS`/`ANCESTORS` execution against a
  *second* real document store, after
  [`scry_engine_mongodb_driver`](https://github.com/joetjen/scry_engine_mongodb_driver)
  -- confirming the design that landing found (database-per-tree-key,
  no query-pushdown at all) genuinely generalizes to a structurally
  different document store, not incidental to MongoDB's own driver/
  collection model.

  ## No dedicated driver -- confirmed, not assumed

  `couchdb_connector` (impl_spec.md's own roadmap driver) is confirmed
  stale: last Hex release January 2017, its own README states it's in
  "maintenance mode," no commits since 2018. `icouch`, the one
  alternative found, is equally stale (last release 2019). Neither
  exposes `_all_dbs`/`_all_docs` cleanly either way. CouchDB's own wire
  protocol is plain, stateless JSON-over-HTTP -- the identical
  situation `scry_engine_elasticsearch` already resolved by talking to
  Elasticsearch's own REST API directly via `req`, applied here for the
  same reason (`Scry.Engine.CouchDB.Conn`'s own moduledoc has the full
  "no persistent connection to open" consequence of that choice).

  ## Database-per-tree-key, joined with `__`, not `.`

  `scry_engine_mongodb_driver` maps the reference's own tree-position
  keys (`["library", "catalog", "fiction"]`) onto one real collection
  per key, joined with `.`. **CouchDB's own database-naming rule
  disallows a literal `.` outright** -- confirmed directly, a real
  server rejects `PUT /library.catalog.fiction` with `"illegal_database_name"`,
  only lowercase letters, digits, and `_ $ ( ) + - /` permitted. `__`
  (double underscore, confirmed to work directly against a real
  server) is the join separator here instead -- a real, deliberate
  choice over a single `_`: still CouchDB-legal, and meaningfully less
  likely to collide with a real tree-key segment's own name than a
  single `_` would be (the identical "stated, reference-scale
  simplification, not silently relied upon" caveat `scry_engine_
  mongodb_driver`/`scry_engine_neo4j` already state for their own join
  conventions still applies: a segment containing a literal `__` of its
  own would collide).

  A stock CouchDB server is itself the "collection space" one level up
  from MongoDB's own model -- there's no "database within a database"
  concept the way Mongo has "collections within a database," so one
  real CouchDB *database* (not, say, a design-doc-scoped view) is the
  direct structural analog to one Mongo *collection*, exactly the level
  `DEEP`/`PARENT`/`SIBLINGS`/`ANCESTORS` all operate at.

  ## No pushdown at all -- everything but hierarchy resolution is generic

  The identical posture `scry_engine_mongodb_driver`'s own moduledoc
  already establishes, for the identical reason: every one of `WHERE`/
  `GROUP BY`/aggregates/`HAVING`/`DISTINCT`/`ORDER BY`/`LIMIT`/`OFFSET`/
  projection applies generically via `Scry.Core.QueryOps.run_flat/3`,
  never translated into a CouchDB Mango selector or view. CouchDB does
  have real query facilities (`_find`/Mango, map-reduce views) this
  package deliberately doesn't reach for -- the only real adapter-
  specific work, mirroring the reference `Executor`'s own architecture
  exactly, is knowing *which database(s)* to read.

  ## A real backend that happens to match the reference *more* closely, not less

  Every prior document/graph adapter in this family (`scry_engine_
  neo4j`, `scry_engine_mongodb_driver`) diverges from its own reference
  by treating "matches nothing" as an honest empty result rather than
  the reference's own stricter `{:error, {:query_error, {:no_such_source,
  _}}}` -- both Neo4j and MongoDB implicitly create/tolerate an absent
  label/collection with no error at all. **CouchDB doesn't**: a
  database must be explicitly created (`PUT /{db}`) before anything can
  be read from it -- confirmed directly, `GET /{db}/_all_docs` against a
  database that was never created returns a real, clean `404`, not an
  empty result. So for an ordinary (non-`DEEP`) `resolve_source/3`,
  this package matches the reference's own strict behavior instead of
  diverging from it -- a real backend forcing *more* alignment with the
  reference this time, not a scope choice.

  `PARENT`/`SIBLINGS`/`ANCESTORS`/`DEEP` combined with `GROUP BY`, and
  `%Scry.Core.CombinedQuery{}`, decline exactly like the reference
  (`{:unsupported, :pseudo_field_with_group_by}`/`{:unsupported,
  :combined_query}`, atom names kept byte-for-byte identical). A
  `WITH`-bound top-level `source` delegates to `Scry.Core.QueryOps.
  run_document/4` rather than declining outright, the same upgrade
  `scry_engine_neo4j`/`scry_engine_mongodb_driver` already made over
  their own references.

  `_id`/`_rev` (CouchDB's own document-identity/revision fields,
  always present) are stripped from every row before it reaches this
  pipeline -- the reference model's own rows have no implicit fields
  like these at all, the identical reasoning `scry_engine_mongodb_
  driver` already states for Mongo's own `_id`.
  """

  @behaviour Scry.Core.EngineBehaviour

  alias Scry.Core.{CombinedQuery, Query, QueryOps}
  alias Scry.Engine.CouchDB.Conn

  @document_key_field "__scry_couchdb_key__"
  @separator "__"

  @impl true
  def execute(conn, %CombinedQuery{} = combined, params),
    do: QueryOps.run_document(conn, combined, params, __MODULE__)

  def execute(%Conn{} = conn, %Query{} = query, params) do
    if with_bound_source?(query) do
      QueryOps.run_document(conn, query, params, __MODULE__)
    else
      run(conn, query, params)
    end
  end

  defp with_bound_source?(%Query{source: [name], with_bindings: with_bindings}),
    do: Map.has_key?(with_bindings, name)

  defp with_bound_source?(_query), do: false

  defp run(conn, query, params) do
    with {:ok, matches} <- resolve_source(conn, query.source, deep?(query)) do
      if special_items?(query.select) do
        run_with_special_items(conn, query, matches, params)
      else
        run_flat_over_matches(matches, query, params)
      end
    end
  end

  # Neither a PARENT/SIBLINGS/ANCESTORS pseudo-field nor a nested SELECT
  # anywhere in this query's own top-level select -- nothing document-
  # specific to do. Delegating wholesale, unmodified query included, is
  # the correctness-critical path here -- the identical reasoning
  # `scry_document`'s own reference `run/3` and `scry_engine_mongodb_
  # driver`'s own `run/3` both state (GROUP BY/aggregation only works
  # correctly when `run_flat/3` sees every row belonging to a group *at
  # once*).
  defp run_flat_over_matches(matches, query, params) do
    rows = Enum.map(matches, fn {_key, row} -> row end)
    QueryOps.run_flat(rows, query, params)
  end

  defp run_with_special_items(conn, query, matches, params) do
    with :ok <- validate_no_grouping(query),
         {:ok, ordered} <- order_and_limit(matches, query, params) do
      own_name = List.last(query.source)
      project_all(ordered, query.select, conn, own_name, params)
    end
  end

  defp special_items?(body_items) do
    Enum.any?(body_items, fn
      {:variant, {kind, _body}} when kind in [:parent, :siblings, :ancestors] -> true
      %Query{} -> true
      _other -> false
    end)
  end

  defp deep?(%Query{variant: %{select_ep1a: :deep}}), do: true
  defp deep?(_query), do: false

  defp validate_no_grouping(%Query{group_bys: []}), do: :ok
  defp validate_no_grouping(_query), do: {:error, {:unsupported, :pseudo_field_with_group_by}}

  defp resolve_source(conn, source, false) do
    case Conn.all_docs(conn, db_name(source)) do
      {:ok, rows} -> {:ok, Enum.map(rows, &{source, &1})}
      {:error, :not_found} -> {:error, {:query_error, {:no_such_source, source}}}
      {:error, {:query_error, _}} = error -> error
    end
  end

  defp resolve_source(conn, source, true) do
    with {:ok, names} <- Conn.all_dbs(conn) do
      keys =
        names
        |> Enum.map(&String.split(&1, @separator))
        |> Enum.filter(&deep_match?(&1, source))
        |> Enum.sort()

      fetch_all(conn, keys)
    end
  end

  defp deep_match?(key, [only]), do: List.last(key) == only

  defp deep_match?(key, source),
    do: List.first(key) == List.first(source) and List.last(key) == List.last(source)

  defp fetch_all(conn, keys) do
    Enum.reduce_while(keys, {:ok, []}, fn key, {:ok, acc} ->
      case Conn.all_docs(conn, db_name(key)) do
        {:ok, rows} -> {:cont, {:ok, acc ++ Enum.map(rows, &{key, &1})}}
        {:error, :not_found} -> {:cont, {:ok, acc}}
        {:error, {:query_error, _}} = err -> {:halt, err}
      end
    end)
  end

  defp db_name(key), do: Enum.join(key, @separator)

  # Threads a unique, synthetic per-row index through `run_flat/3` (not
  # the tree key itself -- two distinct matched rows can legitimately
  # share the same key) so the post-filter/order/limit survivor list
  # can be mapped back to its own original `{key, row}` pair. Mirrors
  # `scry_document`'s reference `Executor`'s own identical technique.
  defp order_and_limit(matches, query, params) do
    indexed = Enum.with_index(matches)
    lookup = Map.new(indexed, fn {{key, row}, idx} -> {idx, {key, row}} end)

    tagged_rows =
      Enum.map(indexed, fn {{_key, row}, idx} -> Map.put(row, @document_key_field, idx) end)

    marker_query = %{query | select: [{:field, [@document_key_field]}]}

    with {:ok, marker_rows} <- QueryOps.run_flat(tagged_rows, marker_query, params) do
      ordered =
        marker_rows
        |> Enum.to_list()
        |> Enum.map(fn %{@document_key_field => idx} -> Map.fetch!(lookup, idx) end)

      {:ok, ordered}
    end
  end

  defp project_all(ordered, select, conn, own_name, params) do
    ordered
    |> Enum.map(fn {key, row} -> project_body(key, row, select, conn, own_name, params) end)
    |> Enum.split_with(&match?({:error, _}, &1))
    |> case do
      {[], oks} -> {:ok, Enum.map(oks, fn {:ok, row} -> row end)}
      {[first_error | _], _rows} -> first_error
    end
  end

  # Projects one already-resolved `{key, row}` against `body` -- plain
  # fields delegate to `Scry.Core.QueryOps.run_flat/3`, a nested `%Scry.
  # Core.Query{}` body item resolves via `resolve_correlated_nested/5`,
  # and `PARENT`/`SIBLINGS`/`ANCESTORS` resolve recursively through this
  # same function, one level relative to `key`. `own_name` is always the
  # *original, top-level* query's own source name, unchanged as this
  # recurses into a pseudo-field's own nested body -- the identical
  # scope limit `scry_document`'s reference `Executor` already states.
  defp project_body(key, row, body, conn, own_name, params) do
    pseudo_items = extract_pseudo_items(body)

    {nested_items, flat_select} =
      body |> strip_pseudo_items() |> Enum.split_with(&is_struct(&1, Query))

    with {:ok, base} <- project_ordinary(row, flat_select, params),
         {:ok, with_nested} <- add_nested_results(base, nested_items, row, conn, own_name, params) do
      resolve_pseudo_items(pseudo_items, with_nested, key, conn, own_name, params)
    end
  end

  defp resolve_pseudo_items([], base, _key, _conn, _own_name, _params), do: {:ok, base}

  defp resolve_pseudo_items(pseudo_items, base, key, conn, own_name, params) do
    Enum.reduce_while(pseudo_items, {:ok, base}, fn item, {:ok, acc} ->
      resolve_one_pseudo_item(item, acc, key, conn, own_name, params)
    end)
  end

  defp resolve_one_pseudo_item({output_key, kind, nested_body}, acc, key, conn, own_name, params) do
    case resolve_pseudo_field(kind, nested_body, key, conn, own_name, params) do
      {:ok, value} -> {:cont, {:ok, Map.put(acc, output_key, value)}}
      {:error, _} = err -> {:halt, err}
    end
  end

  defp extract_pseudo_items(body_items) do
    Enum.flat_map(body_items, fn
      {:variant, {kind, body}} when kind in [:parent, :siblings, :ancestors] ->
        [{Atom.to_string(kind), kind, body}]

      _other ->
        []
    end)
  end

  defp strip_pseudo_items(body_items) do
    Enum.reject(body_items, fn
      {:variant, {kind, _body}} when kind in [:parent, :siblings, :ancestors] -> true
      _other -> false
    end)
  end

  defp add_nested_results(base, [], _row, _conn, _own_name, _params), do: {:ok, base}

  defp add_nested_results(base, nested_items, row, conn, own_name, params) do
    Enum.reduce_while(nested_items, {:ok, base}, fn nested, {:ok, acc} ->
      resolve_nested(nested, acc, row, conn, own_name, params)
    end)
  end

  defp resolve_nested(nested, acc, row, conn, own_name, params) do
    fetch_fn = fn q, p -> fetch_and_drain(conn, q, p) end

    case QueryOps.resolve_correlated_nested(nested, row, own_name, params, fetch_fn) do
      {:ok, rows} -> {:cont, {:ok, Map.put(acc, List.last(nested.source), rows)}}
      {:error, _} = err -> {:halt, err}
    end
  end

  defp fetch_and_drain(conn, query, params) do
    with {:ok, enumerable} <- execute(conn, query, params) do
      {:ok, Enum.to_list(enumerable)}
    end
  end

  defp project_ordinary(_row, [], _params), do: {:ok, %{}}

  defp project_ordinary(row, select, params) do
    case QueryOps.run_flat([row], %Query{select: select}, params) do
      {:ok, enumerable} ->
        case Enum.to_list(enumerable) do
          [projected] -> {:ok, projected}
          [] -> {:ok, %{}}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp resolve_pseudo_field(:parent, body, key, conn, own_name, params) do
    case parent_key(key) do
      nil -> {:ok, nil}
      parent_key -> project_first(parent_key, body, conn, own_name, params)
    end
  end

  defp resolve_pseudo_field(:siblings, body, key, conn, own_name, params) do
    parent = parent_key(key)

    with {:ok, names} <- Conn.all_dbs(conn) do
      names
      |> Enum.map(&String.split(&1, @separator))
      |> Enum.filter(&(&1 != key and parent_key(&1) == parent))
      |> Enum.sort()
      |> project_all_rows(body, conn, own_name, params)
    end
  end

  defp resolve_pseudo_field(:ancestors, body, key, conn, own_name, params) do
    key
    |> ancestor_keys()
    |> Enum.reduce_while({:ok, []}, fn ancestor_key, {:ok, acc} ->
      case project_first(ancestor_key, body, conn, own_name, params) do
        {:ok, value} -> {:cont, {:ok, acc ++ [value]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp project_all_rows(keys, body, conn, own_name, params) do
    Enum.reduce_while(keys, {:ok, []}, fn key, {:ok, acc} ->
      fetch_and_project_rows(key, body, conn, own_name, params, acc)
    end)
  end

  defp fetch_and_project_rows(key, body, conn, own_name, params, acc) do
    case Conn.all_docs(conn, db_name(key)) do
      {:ok, rows} -> continue_with_projected(rows, key, body, conn, own_name, params, acc)
      {:error, :not_found} -> {:cont, {:ok, acc}}
      {:error, {:query_error, _}} = err -> {:halt, err}
    end
  end

  defp continue_with_projected(rows, key, body, conn, own_name, params, acc) do
    case project_rows(key, rows, body, conn, own_name, params) do
      {:ok, projected} -> {:cont, {:ok, acc ++ projected}}
      {:error, _} = err -> {:halt, err}
    end
  end

  defp project_rows(key, rows, body, conn, own_name, params) do
    rows
    |> Enum.map(fn row -> project_body(key, row, body, conn, own_name, params) end)
    |> Enum.split_with(&match?({:error, _}, &1))
    |> case do
      {[], oks} -> {:ok, Enum.map(oks, fn {:ok, r} -> r end)}
      {[first_error | _], _rows} -> first_error
    end
  end

  defp project_first(key, body, conn, own_name, params) do
    case Conn.limited_docs(conn, db_name(key), 1) do
      {:ok, [row | _rest]} -> project_body(key, row, body, conn, own_name, params)
      {:ok, []} -> {:ok, nil}
      {:error, :not_found} -> {:ok, nil}
      {:error, {:query_error, _}} = err -> err
    end
  end

  defp parent_key([_single]), do: nil
  defp parent_key(key), do: Enum.drop(key, -1)

  defp ancestor_keys(key) when length(key) <= 1, do: []
  defp ancestor_keys(key), do: for(i <- (length(key) - 1)..1//-1, do: Enum.take(key, i))

  @sample_size 100

  @doc """
  `Scry.Core.EngineBehaviour`'s optional `describe_source/2` callback --
  samples up to #{@sample_size} documents from `source`'s own real
  CouchDB database (`source` is the database name directly, `__`-joined
  tree-key segments included) and reports every field name observed,
  with a best-effort scalar type inferred from the first sampled value
  seen for it. `nullable: true` unconditionally -- CouchDB has no
  schema/required-field concept this package can generically introspect,
  the identical reasoning `scry_engine_mongodb_driver`/`scry_engine_
  elasticsearch`/`scry_engine_redisearch` each already give.
  """
  @impl true
  @spec describe_source(Conn.t(), String.t()) ::
          {:ok, [Scry.Core.EngineBehaviour.introspected_field()]}
          | {:error, :not_found}
          | {:error, {:introspection_error, term()}}
  def describe_source(%Conn{} = conn, source) do
    case Conn.limited_docs(conn, source, @sample_size) do
      {:ok, []} -> {:error, :not_found}
      {:ok, docs} -> {:ok, fields_from_sample(docs)}
      {:error, :not_found} -> {:error, :not_found}
      {:error, {:query_error, reason}} -> {:error, {:introspection_error, reason}}
    end
  end

  defp fields_from_sample(docs) do
    docs
    |> Enum.reduce(%{}, fn doc, acc ->
      Map.merge(acc, doc, fn _k, existing, _new -> existing end)
    end)
    |> Enum.map(fn {name, value} ->
      %{name: name, nullable: true, scalar: infer_scalar(value)}
    end)
  end

  defp infer_scalar(value) when is_binary(value), do: :string
  defp infer_scalar(value) when is_integer(value), do: :integer
  defp infer_scalar(value) when is_float(value), do: :float
  defp infer_scalar(value) when is_boolean(value), do: :boolean
  defp infer_scalar(value) when is_map(value) or is_list(value), do: :json
  defp infer_scalar(_other), do: :unknown
end
