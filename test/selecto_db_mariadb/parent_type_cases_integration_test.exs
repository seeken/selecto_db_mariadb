Code.require_file("test/support/parent_type_cases.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBMariaDB.ParentTypeCasesIntegrationTest do
  @moduledoc """
  A key that names a row of one table or another by a type column. The adapter writes no
  graphs, so a note is written alone.
  """
  use ExUnit.Case, async: false

  # Before the cases, which define the tests that it marks.
  @moduletag :requires_db
  use SelectoTest.ParentTypeCases, ways: ["alone"], without: [:upserts, :expressions, :returning]

  alias SelectoDBMariaDB.Adapter

  @moduletag :mariadb
  @moduletag timeout: 120_000

  setup_all do
    {:ok, admin} = Adapter.connect(connection_options())

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_parenttype_" <>
        "#{System.system_time(:microsecond)}_#{System.unique_integer([:positive])}"

    MyXQL.query!(admin, "CREATE DATABASE `#{database}`", [], query_type: :text)
    {:ok, db} = Adapter.connect(Keyword.put(connection_options(), :database, database))
    # The test's process ends before on_exit closes the connection.
    Process.unlink(db)

    on_exit(fn ->
      Adapter.disconnect(db)
      {:ok, admin} = Adapter.connect(connection_options())
      MyXQL.query!(admin, "DROP DATABASE `#{database}`", [], query_type: :text)
      Adapter.disconnect(admin)
    end)

    Adapter.disconnect(admin)

    db = %{adapter: Adapter, connection: db}

    Cases.create_tables(db, "INTEGER NOT NULL AUTO_INCREMENT",
      key: "id",
      text: "VARCHAR(40)"
    )

    %{db: db}
  end

  test "a type changed inside a host's transaction leaves it as it was", %{db: db} do
    Cases.fill(db, %{})
    before = Cases.contents(db)
    domain = Cases.notes("choice")

    {:ok, _} =
      MyXQL.transaction(db.connection, fn tx ->
        inside = %{db | connection: tx}

        assert {:error, %{type: :cardinality_mismatch}} =
                 domain
                 |> SelectoUpdato.new()
                 |> SelectoUpdato.update(%{"parent_type" => "vendor"})
                 |> SelectoUpdato.filter({"id", 10})
                 |> then(&Cases.execute(inside, &1, domain))
      end)

    assert Cases.contents(db) == before
  end

  test "a parent that another session has committed counts, one that it deletes does not",
       %{db: db} do
    Cases.fill(db, %{})
    domain = Cases.notes("choice")
    %{rows: [[database]]} = MyXQL.query!(db.connection, "SELECT DATABASE()")
    {:ok, connection} = Adapter.connect(Keyword.put(connection_options(), :database, database))
    other = %{db | connection: connection}

    change = fn connection ->
      domain
      |> SelectoUpdato.new()
      |> SelectoUpdato.update(%{"parent_type" => "vendor"})
      |> SelectoUpdato.filter({"id", 10})
      |> then(&Cases.execute(%{db | connection: connection}, &1, domain))
    end

    for {statement, expected} <- [
          {"INSERT INTO vendors (id, tenant_id, kind) VALUES (1, 7, 'vendor')", :stored},
          {"DELETE FROM vendors WHERE id = 1", :cardinality_mismatch}
        ] do
      {:ok, outcome} =
        MyXQL.transaction(db.connection, fn tx ->
          # The first read fixes what the transaction's plain reads see.
          MyXQL.query!(tx, "SELECT COUNT(*) FROM vendors")

          Cases.sql(other, statement)

          Cases.outcome(change.(tx))
        end)

      assert outcome == expected
      Cases.sql(db, "UPDATE notes SET parent_type = 'customer' WHERE id = 10")
    end

    Adapter.disconnect(connection)
  end

  test "an upsert without a tenant holds the row that it updates to its type", %{db: db} do
    domain = untenanted(Cases.notes("choice"))
    engine = Selecto.configure!(domain, db.connection, adapter: Adapter)

    for {values, expected} <- [
          {%{"id" => 13, "parent_type" => "vendor"}, :cardinality_mismatch},
          {%{"id" => 13, "parent_type" => "customer"}, :stored},
          {%{"id" => 13, "body" => "x"}, :stored},
          {%{"id" => 100, "parent_type" => "vendor"}, :stored}
        ] do
      Cases.fill(db, %{})
      Cases.sql(db, "DELETE FROM vendors WHERE id = 3")
      before = Cases.contents(db)

      result =
        domain
        |> SelectoUpdato.new()
        |> SelectoUpdato.upsert(values)
        |> SelectoUpdato.conflict_target([:id])
        |> SelectoUpdato.execute(engine)

      assert Cases.outcome(result) == expected
      if expected != :stored, do: assert(Cases.contents(db) == before)
    end
  end

  test "an update of many rows", %{db: db} do
    domain = Cases.notes("choice")
    Cases.fill(db, %{})

    rows = Enum.map_join(1000..2100, ", ", &"(#{&1}, 7, 1, 'customer', NULL, NULL)")
    columns = "(id, tenant_id, parent_id, parent_type, weight, body)"
    Cases.sql(db, "INSERT INTO notes #{columns} VALUES #{rows}")

    update = fn values, filter ->
      domain
      |> SelectoUpdato.new()
      |> SelectoUpdato.update(values)
      |> SelectoUpdato.filter(filter)
      |> then(&Cases.execute(db, &1, domain))
      |> Cases.outcome()
    end

    assert update.(%{"parent_type" => "customer"}, {"id", :gte, 1000}) == :stored
    Cases.sql(db, "UPDATE notes SET parent_id = 999 WHERE id = 2100")
    before = Cases.contents(db)

    assert update.(%{"parent_type" => "customer"}, {"id", :gte, 1000}) == :cardinality_mismatch
    assert Cases.contents(db) == before
  end

  test "an update of the key itself reads the row by its new key", %{db: db} do
    domain = untenanted(Cases.notes("choice"))
    engine = Selecto.configure!(domain, db.connection, adapter: Adapter)
    Cases.fill(db, %{})
    Cases.sql(db, "DELETE FROM vendors WHERE id = 1")
    before = Cases.contents(db)

    update = fn type ->
      domain
      |> SelectoUpdato.new()
      |> SelectoUpdato.update(%{"id" => 3000, "parent_type" => type})
      |> SelectoUpdato.filter({"id", 10})
      |> SelectoUpdato.execute(engine)
      |> Cases.outcome()
    end

    assert update.("vendor") == :cardinality_mismatch
    assert Cases.contents(db) == before
    assert update.("customer") == :stored
    assert %{"parent_type" => "customer"} = Cases.note(db, 3000)
  end

  defp untenanted(%{} = map) do
    for {key, value} <- map, key not in [:tenant_field, :tenant], into: %{} do
      if key == :conflict_targets, do: {key, [[:id]]}, else: {key, untenanted(value)}
    end
  end

  defp untenanted(value), do: value

  defp connection_options do
    [
      hostname: System.get_env("SELECTO_MARIADB_HOST", "127.0.0.1"),
      port: System.get_env("SELECTO_MARIADB_PORT", "3306") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]
  end
end
