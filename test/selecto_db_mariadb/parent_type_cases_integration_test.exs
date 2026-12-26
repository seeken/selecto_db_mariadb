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

  # A customer of tenant 7 has the number 5, and so has a vendor of tenant 8. The foreign key
  # asks the customers only.
  test "a new row under a generated id is held to its type", %{db: db} do
    domain = Cases.notes("choice_fk_customers")

    for {parent, expected} <- [{5, :cardinality_mismatch}, {3, :stored}] do
      Cases.fill(db, %{})
      before = Cases.contents(db)

      result =
        Cases.execute(db, new_note(domain, %{"tenant_id" => 7, "parent_id" => parent}), domain)

      assert {parent, Cases.outcome(result)} == {parent, expected}

      if expected == :stored,
        do: assert(%{"parent_id" => 3, "parent_type" => "vendor"} = Cases.note(db, nil)),
        else: assert(Cases.contents(db) == before)
    end
  end

  test "one refused row of several leaves none of them", %{db: db} do
    domain = Cases.notes("choice_fk_customers")

    engine =
      domain |> Selecto.configure!(db.connection, adapter: Adapter) |> Selecto.with_tenant(7)

    for {parents, stored?} <- [{[3, 5], false}, {[5, 3], false}, {[3, 3], true}],
        ids <- [[%{}, %{}], [%{"id" => 40}, %{"id" => 41}]] do
      Cases.fill(db, %{})
      before = Cases.contents(db)

      operations =
        parents
        |> Enum.zip(ids)
        |> Enum.with_index(fn {parent, id}, index ->
          {index, new_note(domain, Map.merge(id, %{"tenant_id" => 7, "parent_id" => parent}))}
        end)

      result = SelectoUpdato.run(%SelectoUpdato.Multi{operations: operations}, engine)
      assert {parents, match?({:ok, _results}, result)} == {parents, stored?}
      if not stored?, do: assert(Cases.contents(db) == before)
    end
  end

  test "an upsert that inserts holds the new row to its type", %{db: db} do
    domain = untenanted(Cases.notes("choice_fk_customers"))
    engine = Selecto.configure!(domain, db.connection, adapter: Adapter)

    # Without a tenant every row counts, so the vendor of that number is taken away.
    for {id, parent, type, expected} <- [
          {40, 5, "vendor", :cardinality_mismatch},
          {40, 5, "customer", :stored},
          {40, 3, "vendor", :stored},
          {10, 5, "vendor", :cardinality_mismatch},
          {10, 5, "customer", :stored}
        ] do
      Cases.fill(db, %{})
      Cases.sql(db, "DELETE FROM vendors WHERE id = 5")
      before = Cases.contents(db)

      result =
        domain
        |> SelectoUpdato.new()
        |> SelectoUpdato.upsert(%{"id" => id, "parent_id" => parent, "parent_type" => type})
        |> SelectoUpdato.conflict_target([:id])
        |> SelectoUpdato.execute(engine)

      assert {id, parent, type, Cases.outcome(result)} == {id, parent, type, expected}
      if expected != :stored, do: assert(Cases.contents(db) == before)
    end
  end

  test "a new row that cannot be found again is refused", %{db: db} do
    domain = untenanted(Cases.notes("choice_fk_customers"))
    engine = Selecto.configure!(domain, db.connection, adapter: Adapter)
    insert = &SelectoUpdato.execute(new_note(domain, &1), engine)

    Cases.fill(db, %{})
    # Without a tenant every row counts, so the vendor of that number is taken away.
    Cases.sql(db, "DELETE FROM vendors WHERE id = 5")
    Cases.sql(db, "DELETE FROM notes WHERE parent_id IS NULL")
    before = Cases.contents(db)

    refused = fn values ->
      assert {:error, %{type: :query_enforcement, details: details}} = insert.(values)
      assert %{code: :query_rule_not_evaluable, reason: :reference_conditions} = details
      assert Cases.contents(db) == before
    end

    mismatch = fn values ->
      assert Cases.outcome(insert.(values)) == :cardinality_mismatch
      assert Cases.contents(db) == before
    end

    stored = fn values ->
      assert Cases.outcome(insert.(values)) == :stored
      Cases.sql(db, "DELETE FROM notes WHERE id > 28")
      assert Cases.contents(db) == before
    end

    keys = fn change -> Cases.sql(db, "ALTER TABLE notes " <> change) end

    # The database makes a key of its own from a NULL and from a zero.
    stored.(%{"id" => nil, "parent_id" => 3})
    mismatch.(%{"id" => nil, "parent_id" => 5})
    refused.(%{"id" => 0, "parent_id" => 3})

    ddl = &MyXQL.query!(db.connection, &1, [], query_type: :text)
    ddl.("CREATE TRIGGER other_id BEFORE INSERT ON notes FOR EACH ROW SET NEW.id = 60")
    refused.(%{"id" => 40, "parent_id" => 3})
    refused.(%{"parent_id" => 3})
    ddl.("DROP TRIGGER other_id")

    keys.("MODIFY id INTEGER NOT NULL DEFAULT 60")
    stored.(%{"id" => 40, "parent_id" => 3})
    refused.(%{"parent_id" => 3})

    keys.("DROP PRIMARY KEY")
    refused.(%{"id" => 40, "parent_id" => 3})

    keys.("ADD PRIMARY KEY (parent_id, id)")
    stored.(%{"id" => 40, "parent_id" => 3})
    mismatch.(%{"id" => 40, "parent_id" => 5})

    keys.(
      "DROP PRIMARY KEY, MODIFY parent_id INTEGER NULL, MODIFY id INTEGER NOT NULL AUTO_INCREMENT, ADD PRIMARY KEY (id)"
    )
  end

  # The checks that a graph gives the rows below a parent, in a command of its own.
  test "a check below a parent holds in every write", %{db: db} do
    alias Selecto.Write.Command

    %{source: notes, schemas: schemas} = domain = Cases.notes("choice")
    engine = Selecto.configure!(domain, db.connection, adapter: Adapter)

    parent = %{
      mode: :parent,
      field: :parent_id,
      own_key?: false,
      foreign_key?: false,
      associations: [
        %{
          relation: "vendors",
          target_field: :id,
          pairs: [],
          above: nil,
          conditions: [%{left: :parent_type, op: :eq, right: :kind}],
          key_per_tenant?: false,
          tenant: nil,
          relations: %{source: notes, target: schemas.vendor}
        }
      ]
    }

    vendors = %{
      source_table: "vendors",
      fields: [:id],
      columns: %{id: %{type: :integer}},
      associations: %{notes: %{queryable: :notes, where: %{body: "open"}}}
    }

    edge = %{parent: "vendors", parent_key: :id, child: "notes", child_key: :parent_id}

    {:ok, association} =
      Selecto.Write.AssociationRows.new(vendors, %{notes: notes}, :notes, notes, edge)

    child = %{mode: :child, association: association}

    write = fn
      :insert, set ->
        %Command{
          relation: "notes",
          operation: :insert,
          assignments: assignments(Map.put(set, :id, 40))
        }

      :update, set ->
        %Command{
          relation: "notes",
          operation: :update,
          assignments: assignments(set),
          predicate: {:eq, {:field, :id}, {:literal, 10}}
        }

      {:upsert, id}, set ->
        %Command{
          relation: "notes",
          operation: :upsert,
          assignments: assignments(Map.put(set, :id, id)),
          metadata: %{
            conflict_target: [:id],
            declared_conflict_targets: [[:id]],
            upsert_update_fields: Map.keys(set)
          }
        }
    end

    held = %{tenant_id: 7, parent_id: 3, parent_type: "vendor", body: "open"}

    for operation <- [:insert, :update, {:upsert, 40}, {:upsert, 10}],
        {check, other} <- [
          {parent, %{parent_type: "customer"}},
          {parent, %{parent_id: 99}},
          {child, %{body: "closed"}}
        ],
        {set, expected} <- [
          {held, :stored},
          {Map.merge(held, other), :cardinality_mismatch}
        ] do
      Cases.fill(db, %{})
      before = Cases.contents(db)
      command = write.(operation, set)
      metadata = Map.put(command.metadata, :reference_conditions, [check])
      result = Selecto.Write.execute_unsafe(engine, %{command | metadata: metadata})

      assert {operation, check.mode, set, Cases.outcome(result)} ==
               {operation, check.mode, set, expected}

      if expected != :stored, do: assert(Cases.contents(db) == before)
    end
  end

  defp assignments(set),
    do: for({field, value} <- set, do: %{field: field, value: {:literal, value}})

  defp new_note(domain, values) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.insert(Map.put(values, "parent_type", "vendor"))
  end

  defp untenanted(%{} = map) do
    for {key, value} <- map, key not in [:tenant_field, :tenant], into: %{} do
      if key == :conflict_targets, do: {key, [[:id]]}, else: {key, untenanted(value)}
    end
  end

  defp untenanted(value), do: value

  defp connection_options do
    [
      hostname: System.fetch_env!("SELECTO_MARIADB_HOST"),
      port: System.fetch_env!("SELECTO_MARIADB_PORT") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]
  end
end
