Code.require_file("test/support/or_on_top_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBMariaDB.OrOnTopIntegrationTest do
  # A condition with an OR on top lifts no limit, on MariaDB.
  use ExUnit.Case, async: false

  # Before the cases, which define the tests that they mark.
  @moduletag :requires_db
  @moduletag :mariadb
  use SelectoTest.OrOnTopCases, without: [:graphs, :aggregates]

  alias SelectoDBMariaDB.Adapter

  setup_all do
    {:ok, admin} = Adapter.connect(connection_options())

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_or_" <>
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
    %{db: %{adapter: Adapter, connection: connection}}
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
