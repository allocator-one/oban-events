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

ExUnit.start()
