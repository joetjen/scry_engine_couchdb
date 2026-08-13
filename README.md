# scry_engine_couchdb

A real [`Scry.Core.EngineBehaviour`](https://github.com/joetjen/scry_core)
implementation over [CouchDB](https://couchdb.apache.org/), via
[`req`](https://hex.pm/packages/req) -- not a dedicated CouchDB client.
Replaces `scry_document`'s own in-memory reference implementation
(`Scry.Document.Executor`) with genuine database-backed `DEEP`/
`PARENT`/`SIBLINGS`/`ANCESTORS` execution against a *second* real
document store, after
[`scry_engine_mongodb_driver`](https://github.com/joetjen/scry_engine_mongodb_driver)
-- confirming the design that landing found (database-per-tree-key, no
query-pushdown at all) genuinely generalizes to a structurally
different document store, not incidental to MongoDB's own driver/
collection model.

Source: <https://github.com/joetjen/scry_engine_couchdb>. Specs live in
the separate [`scry`](https://github.com/joetjen/scry) repository; the
behaviour this implements lives in
[`scry_core`](https://github.com/joetjen/scry_core).

## Usage

```elixir
{:ok, conn} = Scry.Engine.CouchDB.Conn.open(auth: {"admin", "..."})

{:ok, query} = Scry.Core.parse(~s(SELECT library.fiction.book { title, PARENT { name } }))
{:ok, cursor} = Scry.Core.Executor.run(query, Scry.Engine.CouchDB, conn)
rows = Scry.Core.Cursor.to_list(cursor)
# rows == [%{"title" => "Dune", "parent" => %{"name" => "Fiction"}}, ...]
```

Creating databases/documents is entirely the caller's own job -- this
package is schema-agnostic and issues nothing but ordinary `GET`/`PUT`/
`POST` reads against CouchDB's own REST API.

### Local development / running the test suite

```sh
docker run -d --name scry-couchdb -p 5984:5984 -e COUCHDB_USER=admin -e COUCHDB_PASSWORD=scrytest123 couchdb:3
```

## No dedicated driver -- confirmed, not assumed

`couchdb_connector` (impl_spec.md's own roadmap driver) is confirmed
stale: last Hex release January 2017, its own README states it's in
"maintenance mode," no commits since 2018. `icouch`, the one
alternative found, is equally stale (last release 2019). Neither
exposes `_all_dbs`/`_all_docs` cleanly either way. CouchDB's own wire
protocol is plain, stateless JSON-over-HTTP -- the identical situation
`scry_engine_elasticsearch` already resolved by talking to
Elasticsearch's own REST API directly via `req`, applied here for the
same reason.

## Database-per-tree-key, joined with `__`, not `.`

`scry_engine_mongodb_driver` maps the reference's own tree-position
keys (`["library", "catalog", "fiction"]`) onto one real collection per
key, joined with `.`. **CouchDB's own database-naming rule disallows a
literal `.` outright** -- confirmed directly, a real server rejects
`PUT /library.catalog.fiction` with `"illegal_database_name"`, only
lowercase letters, digits, and `_ $ ( ) + - /` permitted. `__` (double
underscore, confirmed to work directly against a real server) is the
join separator here instead -- a real, deliberate choice over a single
`_`: still CouchDB-legal, and meaningfully less likely to collide with
a real tree-key segment's own name than a single `_` would be (a
stated, reference-scale simplification, not silently relied upon: a
segment containing a literal `__` of its own would collide).

A stock CouchDB server is itself the "collection space" one level up
from MongoDB's own model -- there's no "database within a database"
concept the way Mongo has "collections within a database," so one real
CouchDB *database* is the direct structural analog to one Mongo
*collection*, exactly the level `DEEP`/`PARENT`/`SIBLINGS`/`ANCESTORS`
all operate at.

## No pushdown at all -- everything but hierarchy resolution is generic

The identical posture `scry_engine_mongodb_driver` already establishes:
every one of `WHERE`/`GROUP BY`/aggregates/`HAVING`/`DISTINCT`/
`ORDER BY`/`LIMIT`/`OFFSET`/projection applies generically via `Scry.
Core.QueryOps.run_flat/3`, never translated into a CouchDB Mango
selector or view. CouchDB does have real query facilities (`_find`/
Mango, map-reduce views) this package deliberately doesn't reach for --
the only real adapter-specific work is knowing *which database(s)* to
read.

## A real backend that happens to match the reference more closely, not less

Every prior document/graph adapter in this family (`scry_engine_neo4j`,
`scry_engine_mongodb_driver`) diverges from its own reference by
treating "matches nothing" as an honest empty result rather than the
reference's own stricter `{:error, {:query_error, {:no_such_source,
_}}}` -- both Neo4j and MongoDB implicitly create/tolerate an absent
label/collection with no error at all. **CouchDB doesn't**: a database
must be explicitly created (`PUT /{db}`) before anything can be read
from it -- confirmed directly, `GET /{db}/_all_docs` against a database
that was never created returns a real, clean `404`, not an empty
result. So for an ordinary (non-`DEEP`) source, this package matches
the reference's own strict behavior instead of diverging from it -- a
real backend forcing *more* alignment with the reference this time, not
a scope choice.

`_id`/`_rev` (CouchDB's own document-identity/revision fields, always
present) are stripped from every row before it reaches the pipeline --
the reference model's own rows have no implicit fields like these at
all.

## Parity testing against the reference

AGENTS.md's "Parity between multiple implementations" rule applies
directly here: `scry_document`'s reference `Executor` and this package
are two implementations of the identical `DEEP`/`PARENT`/`SIBLINGS`/
`ANCESTORS` semantics. `test/scry/engine/couch_db/parity_test.exs`
parses one query text once (`Scry.Document.parse/1`) and runs the exact
same `%Scry.Core.Query{}` against a byte-for-byte identical fixture in
both a real CouchDB container and the reference's own in-memory `Conn`,
asserting the results agree (`scry_document` is a `only: :test`
dependency for exactly this purpose).

## Installation

```elixir
def deps do
  [
    {:scry_engine_couchdb, "~> 0.1.0"}
  ]
end
```

## Documentation

Documentation is generated with [ExDoc](https://github.com/elixir-lang/ex_doc):

- Released versions are published to [HexDocs](https://hexdocs.pm) once the
  package ships, at <https://hexdocs.pm/scry_engine_couchdb>.
