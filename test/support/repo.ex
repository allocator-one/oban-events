defmodule ObanEvents.Test.Repo do
  @moduledoc """
  Test Repo backed by an in-memory SQLite database.

  Tests run Oban in inline mode, so jobs never touch the database unless a
  test switches to manual mode with `Oban.Testing.with_testing_mode/2`. The
  Repo exists because Oban (since 2.22) checks at startup, in testing mode,
  that its `oban_jobs` table exists. `test/test_helper.exs` starts this Repo
  and creates the table before starting Oban.

  `pool_size` must stay at 1: every SQLite `:memory:` connection opens its own
  empty database, so a second connection would not see the table.
  """
  use Ecto.Repo,
    otp_app: :oban_events,
    adapter: Ecto.Adapters.SQLite3
end

defmodule ObanEvents.Test.ObanMigration do
  @moduledoc """
  Creates Oban's tables in the in-memory test database.
  """
  use Ecto.Migration

  def up, do: Oban.Migrations.up()
  def down, do: Oban.Migrations.down()
end
