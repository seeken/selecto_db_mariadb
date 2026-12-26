Code.require_file("test/support/tenant_stays_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBMariaDB.TenantStaysCasesIntegrationTest do
  @moduledoc """
  Writes that give a stored row its tenant. The adapter writes no graphs.
  """
  use ExUnit.Case, async: false

  # Before the cases, which define the tests that it marks.
  @moduletag :requires_db
  use SelectoTest.TenantStaysCases, without: [:graphs]

  alias SelectoDBMariaDB.Adapter

  @moduletag :mariadb

  setup_all do
    {:ok, connection} = Adapter.connect(connection_options())
    db = %{adapter: Adapter, connection: connection}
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
