Code.require_file("test/support/table_filter_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBMariaDB.TableFilterCasesIntegrationTest do
  @moduledoc "Tables that state filters of their own. The adapter writes no graphs."
  use ExUnit.Case, async: false

  # Before the cases, which define the tests that it marks.
  @moduletag :requires_db
  use SelectoTest.TableFilterCases,
    without: [:nested, :upserts, join: "full", read: "computed columns"]

  alias SelectoDBMariaDB.Adapter

  @moduletag :mariadb
  @moduletag timeout: 120_000

  setup_all do
    {:ok, admin} = Adapter.connect(connection_options())

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_tablefilters_" <>
        "#{System.system_time(:microsecond)}_#{System.unique_integer([:positive])}"

    MyXQL.query!(admin, "CREATE DATABASE `#{database}`", [], query_type: :text)
    {:ok, connection} = Adapter.connect(Keyword.put(connection_options(), :database, database))
    # The test's process ends before on_exit closes the connection.
    Process.unlink(connection)

    on_exit(fn ->
      Adapter.disconnect(connection)
      {:ok, admin} = Adapter.connect(connection_options())
      MyXQL.query!(admin, "DROP DATABASE `#{database}`", [], query_type: :text)
      Adapter.disconnect(admin)
    end)

    Adapter.disconnect(admin)
    db = %{adapter: Adapter, connection: connection}
    FilterCases.fill(db)
    %{db: db}
  end

  defp connection_options do
    [
      hostname: System.fetch_env!("SELECTO_MARIADB_HOST"),
      port: System.fetch_env!("SELECTO_MARIADB_PORT") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]
  end
end
