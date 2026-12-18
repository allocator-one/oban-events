alias ObanEvents.Test.{ObanMigration, Repo}

# Oban checks at startup (in testing mode) that its tables exist, so start an
# in-memory SQLite Repo and create them. Only the tests that switch to manual
# testing mode store jobs in it.
{:ok, _} = Application.ensure_all_started(:ecto_sql)
{:ok, _} = Repo.start_link(database: ":memory:", pool_size: 1, log: false)
:ok = Ecto.Migrator.up(Repo, 1, ObanMigration, log: false)

# Start Oban in test mode with inline execution: jobs run immediately in the
# calling process instead of being stored and picked up by queues
{:ok, _} =
  Oban.start_link(
    repo: Repo,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG,
    testing: :inline,
    queues: false,
    plugins: false
  )

# A second instance started only by name, with no `use Oban` module behind it,
# as apps do with `{Oban, name: MyApp.Oban, ...}` in their supervision tree
{:ok, _} =
  Oban.start_link(
    name: ObanEvents.Test.NamedOban,
    repo: Repo,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG,
    testing: :inline,
    queues: false,
    plugins: false
  )

# Tests tagged :needs_oban_2_21 or :needs_oban_2_24 cover behaviour that only
# exists from that Oban version on, so they are skipped on an older one. CI
# also runs the suite on the oldest supported Oban.
oban_version = :oban |> Application.spec(:vsn) |> List.to_string() |> Version.parse!()

exclude =
  for {tag, since} <- [needs_oban_2_21: "2.21.0", needs_oban_2_24: "2.24.0"],
      Version.compare(oban_version, since) == :lt,
      do: tag

ExUnit.start(exclude: exclude)
