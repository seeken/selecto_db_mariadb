Code.require_file("test/support/several_tenants_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBMariaDB.SeveralTenantsCasesIntegrationTest do
  @moduledoc """
  References in the tenant of the row, for a host with several tenants or without a limit. The adapter writes no graphs.
  """
  use ExUnit.Case, async: false

  # Before the cases, which define the tests that it marks.
  @moduletag :requires_db
  use SelectoTest.SeveralTenantsCases, without: [:graphs], holds: true

  alias SelectoDBMariaDB.Adapter

  @moduletag :mariadb

  setup_all do
    {:ok, connection} = Adapter.connect(connection_options())
    {:ok, other} = Adapter.connect(connection_options())
    db = %{adapter: Adapter, connection: connection, other: other}
    id = "INTEGER"
    %{db: Map.merge(db, %{name: :mariadb, id: id, text: "VARCHAR(40)"})}
  end

  defp connection_options do
    [
      hostname: System.fetch_env!("SELECTO_MARIADB_HOST"),
      port: System.fetch_env!("SELECTO_MARIADB_PORT") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD"),
      database: System.fetch_env!("SELECTO_MARIADB_DATABASE")
    ]
  end
end
