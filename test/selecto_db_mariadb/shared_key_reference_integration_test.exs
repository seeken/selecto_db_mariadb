defmodule SelectoDBMariaDB.SharedKeyReferenceIntegrationTest do
  @moduledoc """
  A profile has the key of its user. Such a key names no other tenant's user, but
  the user may be missing, as either row can be the first.

  User 1 is tenant 7's, user 2 tenant 8's and user 3 tenant 9's.
  """
  use ExUnit.Case, async: false

  alias Selecto.Tenant
  alias SelectoDBMariaDB.Adapter

  @moduletag :requires_db
  @moduletag :mariadb
  @moduletag timeout: 120_000

  @writes [:insert, :multi]

  setup do
    {:ok, admin} = Adapter.connect(connection_options())

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_sharedkey_" <>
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

    for statement <- [
          "CREATE TABLE users (id INTEGER PRIMARY KEY, tenant_id INTEGER)",
          "CREATE TABLE teams (id INTEGER PRIMARY KEY, tenant_id INTEGER)",
          "CREATE TABLE profiles (id INTEGER PRIMARY KEY, tenant_id INTEGER, team_id INTEGER, " <>
            "bio VARCHAR(20), UNIQUE (tenant_id, id))",
          "INSERT INTO users VALUES (1, 7), (2, 8), (3, 9)",
          "CREATE TABLE tenant_users (id INTEGER, tenant_id INTEGER, PRIMARY KEY (tenant_id, id))",
          "INSERT INTO tenant_users VALUES (5, 8)"
        ],
        do: sql(db, statement)

    %{db: db}
  end

  @seven {"tenant_id", 7}

  test "a profile takes the key of its own tenant's user or of none", %{db: db} do
    bind = &Selecto.with_tenant(&1, %{tenant_id: 7, tenant_field: "tenant_id"})

    for {limit, engine, allowed} <- [
          {:none, & &1, [1, 2, 3, 5]},
          {:bound, bind, [1, 5]},
          {:host_filter, &Tenant.host_filter(&1, @seven), [1, 5]},
          {:required, &Tenant.require_tenant_filter(&1, @seven), [1, 5]},
          {:several, &Tenant.host_filter(&1, {"tenant_id", {:in, [7, 9]}}), [1, 3, 5]}
        ],
        write <- @writes,
        limit == :bound or write != :upsert,
        id <- [1, 2, 3, 5] do
      sql(db, "DELETE FROM profiles")
      profile = %{"id" => id, "tenant_id" => 7, "bio" => "new"}
      engine = profiles() |> Selecto.configure!(db, adapter: Adapter) |> engine.()

      result =
        case write(write, profile, engine) do
          {:ok, _result} -> :ok
          {:error, error} -> error.type
          {:error, _step, error, _changes} -> error.type
        end

      expected = if id in allowed, do: :ok, else: :cardinality_mismatch
      assert {limit, write, id, result} == {limit, write, id, expected}

      stored = if expected == :ok, do: [[id]], else: []
      assert {limit, write, id, sql(db, "SELECT id FROM profiles")} == {limit, write, id, stored}
    end
  end

  # Two tenants write one key at the same moment, to one table each.
  test "concurrent writes of a shared key see each other", %{db: db} do
    [[database]] = sql(db, "SELECT DATABASE()")

    for level <- ["REPEATABLE READ", "READ COMMITTED"],
        {key, row} <- [{"", %{"id" => 42}}, {"AUTO_INCREMENT", %{}}] do
      for table <- ["members", "cards"] do
        sql(db, "DROP TABLE IF EXISTS #{table}")
        sql(db, "CREATE TABLE #{table} (id INTEGER #{key} PRIMARY KEY, tenant_id INTEGER)")
      end

      [first, second] =
        for _ <- 1..2 do
          options = Keyword.merge(connection_options(), database: database, pool_size: 1)
          {:ok, connection} = Adapter.connect(options)
          sql(connection, "SET SESSION TRANSACTION ISOLATION LEVEL #{level}")
          connection
        end

      insert = fn connection, table, other, tenant ->
        domain = sharing(table, other)
        engine = domain |> Selecto.configure!(connection, adapter: Adapter)

        write(
          :insert,
          Map.put(row, "tenant_id", tenant),
          Selecto.with_tenant(engine, tenant),
          domain
        )
      end

      {:ok, other} =
        MyXQL.transaction(first, fn transaction ->
          assert {:ok, _result} = insert.(transaction, "members", "cards", 7)
          other = Task.async(fn -> insert.(second, "cards", "members", 8) end)
          # It ends at once, or waits for this transaction.
          Task.yield(other, 1_000) || other
        end)

      answer = if match?(%Task{}, other), do: Task.await(other), else: elem(other, 1)
      assert {level, key, {:error, %{type: :cardinality_mismatch}}} = {level, key, answer}
      assert sql(db, "SELECT tenant_id FROM members") == [[7]]
      assert sql(db, "SELECT tenant_id FROM cards") == []

      # Users and their profiles, side by side: other keys do not hold each other up.
      for {connection, worker} <- [{first, 0}, {second, 1}] do
        Task.async(fn ->
          for id <- 101..140//2, {table, other} <- [{"members", "cards"}, {"cards", "members"}] do
            domain = sharing(table, other)
            engine = domain |> Selecto.configure!(connection, adapter: Adapter)
            row = %{"id" => id + worker, "tenant_id" => 7}
            assert {:ok, _result} = write(:insert, row, Selecto.with_tenant(engine, 7), domain)
          end
        end)
      end
      |> Task.await_many(30_000)

      shared = "SELECT count(*) FROM members JOIN cards ON cards.id = members.id"
      assert {level, key, sql(db, shared)} == {level, key, [[40]]}

      for connection <- [first, second], do: Adapter.disconnect(connection)
    end
  end

  # At REPEATABLE READ the check of a key would hold off the keys next to it.
  test "a write's own transaction is READ COMMITTED, a host's keeps its level", %{db: db} do
    sql(db, "CREATE TABLE levels (level VARCHAR(30))")

    # InnoDB shows a list of transactions that is up to 0.1 seconds old.
    MyXQL.query!(
      db,
      "CREATE TRIGGER teams_level AFTER INSERT ON teams FOR EACH ROW BEGIN DO SLEEP(0.2); " <>
        "INSERT INTO levels SELECT trx_isolation_level FROM information_schema.INNODB_TRX " <>
        "WHERE trx_mysql_thread_id = CONNECTION_ID(); END",
      [],
      query_type: :text
    )

    teams = domain("teams", tenant_id: :integer)
    insert = &write(:insert, %{"id" => &2, "tenant_id" => 7}, configure(teams, &1), teams)
    assert {:ok, _result} = insert.(db, 1)
    assert {:ok, {:ok, _result}} = MyXQL.transaction(db, &insert.(&1, 2))
    assert sql(db, "SELECT level FROM levels") == [["READ COMMITTED"], ["REPEATABLE READ"]]
  end

  # Tenant 8 has a user 5, and tenant 7 may have one too.
  test "a pair of tenant columns gives each tenant its own rows of the key", %{db: db} do
    pair = %{source_scope_key: :tenant_id, target_scope_key: :tenant_id}
    profile = %{"id" => 5, "tenant_id" => 7, "bio" => "new"}

    for {authored, expected} <- [{pair, :ok}, {%{}, :error}] do
      domain =
        profiles()
        |> put_in([:schemas, :users, :source_table], "tenant_users")
        |> update_in([:source, :associations, :user], &Map.merge(&1, authored))

      engine = domain |> Selecto.configure!(db, adapter: Adapter) |> Selecto.with_tenant(7)
      assert {authored, elem(write(:insert, profile, engine, domain), 0)} == {authored, expected}
      sql(db, "DELETE FROM profiles")
    end
  end

  # The id and the label have no default, so the server refuses a row without them too.
  test "another tenant's reference is refused as such, whatever else is left out", %{db: db} do
    sql(db, "INSERT INTO teams VALUES (1, 7), (2, 8)")

    sql(
      db,
      "CREATE TABLE badges (id INTEGER PRIMARY KEY, tenant_id INTEGER, team_id INTEGER, " <>
        "label VARCHAR(20) NOT NULL, UNIQUE (tenant_id, id))"
    )

    team = %{
      queryable: :teams,
      field: :team,
      owner_key: :team_id,
      related_key: :id,
      cardinality: :one
    }

    domain =
      "badges"
      |> domain(tenant_id: :integer, team_id: :integer, label: :string)
      |> Map.put(:schemas, %{teams: source("teams", id: :integer, tenant_id: :integer)})
      |> put_in([:source, :associations], %{team: team})

    engine = domain |> Selecto.configure!(db, adapter: Adapter) |> Selecto.with_tenant(7)

    for {write, row, own} <- [
          {:insert, %{"id" => 9, "label" => "new"}, :ok},
          {:insert, %{"id" => 9}, :execution_failed},
          {:insert, %{"label" => "new"}, :execution_failed}
        ],
        {team, expected} <- [{1, own}, {2, :cardinality_mismatch}] do
      row = Map.merge(row, %{"tenant_id" => 7, "team_id" => team})

      result =
        case write(write, row, engine, domain) do
          {:ok, _result} -> :ok
          {:error, error} -> error.type
        end

      assert {write, row, result} == {write, row, expected}
      assert sql(db, "SELECT id FROM badges") == if(expected == :ok, do: [[9]], else: [])
      sql(db, "DELETE FROM badges")
    end

    # An upsert under a tenant is refused here, so this one has none: team 3 is missing.
    team = %{relation: "teams", field: :id, tenant_field: false}

    open =
      domain
      |> update_in([:source], &Map.delete(&1, :tenant_field))
      |> Map.put(:schemas, %{})
      |> put_in([:source, :associations], %{})
      |> put_in([:writes, :constraints], %{
        foreign_keys: %{team_id: %{source: :input, references: team}}
      })

    engine = Selecto.configure!(open, db, adapter: Adapter)

    for {team, expected} <- [{1, :execution_failed}, {3, :cardinality_mismatch}] do
      row = %{"id" => 9, "tenant_id" => 7, "team_id" => team}
      assert {:error, error} = write(:upsert, row, engine, open)
      assert {team, error.type} == {team, expected}
    end
  end

  defp configure(domain, db), do: Selecto.configure!(domain, db, adapter: Adapter)

  defp write(write, profile, engine, domain \\ profiles())

  defp write(:insert, profile, engine, domain) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.insert(profile)
    |> SelectoUpdato.execute(engine)
  end

  defp write(:upsert, profile, engine, domain) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.upsert(profile)
    |> SelectoUpdato.conflict_target([:tenant_id, :id])
    |> SelectoUpdato.execute(engine)
  end

  defp write(:multi, profile, engine, _domain) do
    SelectoUpdato.multi()
    |> SelectoUpdato.multi_insert(:profile, profiles(), profile)
    |> SelectoUpdato.run(engine)
  end

  defp sql(db, statement) do
    {:ok, result} = Adapter.execute(db, statement, [], [])
    result.rows
  end

  defp sharing(table, other) do
    association = %{
      queryable: :other,
      field: :other,
      owner_key: :id,
      related_key: :id,
      cardinality: :one
    }

    table
    |> domain(tenant_id: :integer)
    |> Map.put(:schemas, %{other: source(other, id: :integer, tenant_id: :integer)})
    |> put_in([:source, :associations], %{other: association})
  end

  defp profiles do
    user = %{
      queryable: :users,
      field: :user,
      owner_key: :id,
      related_key: :id,
      cardinality: :one
    }

    "profiles"
    |> domain(tenant_id: :integer, bio: :string)
    |> Map.put(:schemas, %{users: source("users", id: :integer, tenant_id: :integer)})
    |> put_in([:source, :associations], %{user: user})
  end

  defp domain(table, columns) do
    columns = [{:id, :integer} | columns]

    %{
      name: table,
      source: source(table, columns),
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          insert: %{enabled: true},
          update: %{enabled: true},
          upsert: %{enabled: true, conflict_targets: [[:tenant_id, :id]]}
        },
        fields:
          Map.new(columns, fn {name, _type} ->
            {name, %{insertable: true, updatable: name != :id}}
          end)
      }
    }
  end

  defp source(table, columns) do
    %{
      source_table: table,
      primary_key: :id,
      tenant_field: :tenant_id,
      fields: Keyword.keys(columns),
      redact_fields: [],
      columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
      associations: %{}
    }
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
