Code.require_file("test/support/owned_pairing_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBMariaDB.OwnedPairingCasesIntegrationTest do
  use ExUnit.Case, async: false

  # Before the cases, which define the tests that it marks.
  @moduletag :requires_db
  @moduletag :mariadb
  use SelectoTest.OwnedPairingCases,
    without: ["computed count", "retarget lines, count"]

  alias SelectoDBMariaDB.Adapter, as: Adapter

  setup do
    options = [
      hostname: System.fetch_env!("SELECTO_MARIADB_HOST"),
      port: System.fetch_env!("SELECTO_MARIADB_PORT") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]

    {:ok, admin} = Adapter.connect(options)

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_pairing_" <>
        "#{System.system_time(:microsecond)}_#{System.unique_integer([:positive])}"

    MyXQL.query!(admin, "CREATE DATABASE `#{database}`", [], query_type: :text)
    {:ok, connection} = Adapter.connect(Keyword.put(options, :database, database))

    on_exit(fn ->
      {:ok, admin} = Adapter.connect(options)
      MyXQL.query!(admin, "DROP DATABASE `#{database}`", [], query_type: :text)
      Adapter.disconnect(admin)
    end)

    %{db: %{adapter: Adapter, connection: connection}}
  end
end
