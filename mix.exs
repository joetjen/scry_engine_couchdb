defmodule Scry.Engine.CouchDB.MixProject do
  use Mix.Project

  @version "0.1.0"

  # `mix precommit` includes `test` as a step; without this, Mix runs
  # the whole alias chain (including `mix test`) in :dev, and `mix test`
  # itself refuses to run outside :test when invoked as a sub-task
  # rather than the top-level command.
  def cli do
    [preferred_envs: [precommit: :test]]
  end

  def project do
    [
      app: :scry_engine_couchdb,
      version: @version,
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      package: package(),
      name: "Scry.Engine.CouchDB",
      docs: docs(),
      aliases: aliases(),
      test_coverage: [tool: ExCoveralls]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # === SCRY CORE ===
      # A local path dependency, not a Hex version constraint, since
      # scry_core isn't published to Hex yet -- this package implements
      # `Scry.Core.EngineBehaviour` and returns `Scry.Core.Query.t()`-
      # shaped data, so it's the real dependency, not test-only. Switch
      # to a `~> x.y` Hex requirement once scry_core is actually
      # published (impl_spec.md's own dependency-versions convention).
      {:scry_core, path: "../scry_core"},

      # === PARITY TESTING ===
      # `scry_document`'s own reference `Scry.Document.Executor` --
      # test-only, since AGENTS.md's "Parity between multiple
      # implementations" rule applies directly here: the reference
      # executor and this real adapter are two implementations of the
      # identical DEEP/PARENT/SIBLINGS/ANCESTORS semantics (lang_spec.md
      # §8.3), the same posture already established for `scry_graph`/
      # `scry_engine_neo4j` and `scry_document`/`scry_engine_mongodb_driver`.
      {:scry_document, path: "../scry_document", only: :test},

      # === HTTP CLIENT, NOT A DEDICATED COUCHDB DRIVER ===
      # `couchdb_connector` (impl_spec.md's own roadmap driver) is
      # confirmed stale -- last Hex release January 2017, its own
      # README states it's in "maintenance mode", no commits since
      # 2018. The one alternative found, `icouch`, is equally stale
      # (last release 2019). Neither exposes `_all_dbs`/`_all_docs`
      # cleanly either way. CouchDB's own wire protocol is plain,
      # stateless JSON-over-HTTP -- the identical "no dedicated client
      # fits, talk to the REST API directly" situation `scry_engine_
      # elasticsearch` already resolved with `req`, applied here for
      # the same reason.
      {:req, "~> 0.5"},

      # === CODE QUALITY & STATIC ANALYSIS ===
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.14", only: [:dev, :test], runtime: false},
      {:excoveralls, "~> 0.18", only: [:dev, :test], runtime: false},
      # Credo is invoked via `MIX_ENV=test mix credo`
      # Dialyzer is invoked via `MIX_ENV=test mix dialyzer`
      # Sobelow is invoked via `MIX_ENV=test mix sobelow`
      # Coveralls is invoked via `MIX_ENV=test mix coveralls

      # === TESTING ===
      {:stream_data, "~> 1.1", only: [:dev, :test]},

      # === DEVELOPMENT TOOLING ===
      # Mix, and Hex are built-in (no deps needed)
      {:ex_doc, "~> 0.40", only: [:dev], runtime: false}
      # ExDoc is invoked via `MIX_ENV=dev mix docs`
    ]
  end

  # Fast/cheap checks first so a broken commit fails quickly; dialyzer
  # (slowest, especially its first PLT build) runs last.
  defp aliases do
    [
      precommit: [
        "format",
        "compile --warnings-as-errors",
        "credo --strict",
        "sobelow",
        "test",
        "dialyzer"
      ]
    ]
  end

  defp description do
    "A real Scry.Core.EngineBehaviour implementation over CouchDB, replacing scry_document's " <>
      "own in-memory reference Executor with genuine DEEP/PARENT/SIBLINGS/ANCESTORS execution " <>
      "against a second real document store, after scry_engine_mongodb_driver."
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => "https://github.com/joetjen/scry_engine_couchdb"},
      files: ~w(lib .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_url: "https://github.com/joetjen/scry_engine_couchdb",
      source_ref: "v#{@version}",
      extras: extras()
    ]
  end

  defp extras do
    [
      "README.md",
      "CHANGELOG.md",
      "LICENSE"
    ]
  end
end
