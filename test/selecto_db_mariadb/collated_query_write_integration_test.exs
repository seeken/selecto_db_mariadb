defmodule SelectoDBMariaDB.CollatedQueryWriteIntegrationTest do
  @moduledoc """
  A write that a query limits changes the rows that the query shows. The caller's
  filters keep the column's collation, the host's compare text as it is stored.
  """
  use ExUnit.Case, async: false

  alias SelectoDBMariaDB.Adapter

  @moduletag :requires_db
  @moduletag :mariadb
  @moduletag timeout: 600_000

  # {id, site} of the table; its collation takes the first two as equal.
  @rows [{1, "acme"}, {2, "ACME"}, {3, "beta"}]

  setup do
    {:ok, admin} = Adapter.connect(connection_options())

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_collated_" <>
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

    sql(
      db,
      "CREATE TABLE collated_sites (id INTEGER PRIMARY KEY, site VARCHAR(20), touched INTEGER)"
    )

    %{db: db}
  end

  test "a write changes the rows that its query shows", %{db: db} do
    for {host, engine} <- engines(db), {caller, filter} <- filters() do
      reset(db)
      query = Selecto.filter(engine, filter)
      shown = read(query)

      for operation <- [:update, :delete] do
        changed = write(db, operation, &SelectoUpdato.enforce_query(&1, query), engine)
        assert {host, caller, operation, changed} == {host, caller, operation, shown}
      end
    end
  end

  test "a write's own filters compare like those of a query", %{db: db} do
    for {host, engine} <- engines(db),
        filter <- [{"site", "acme"}, {"site", "!=", "acme"}, {"site", :in, ["acme", "beta"]}] do
      query =
        case filter do
          {field, operator, value} -> Selecto.filter(engine, {field, {operator, value}})
          filter -> Selecto.filter(engine, filter)
        end

      reset(db)
      shown = read(query)
      changed = write(db, :update, &SelectoUpdato.filter(&1, filter), engine)
      assert {host, filter, changed} == {host, filter, shown}
    end
  end

  defp filters do
    [
      equal: {"site", "acme"},
      in: {"site", {:in, ["acme", "x"]}},
      unequal: {"site", {:!=, "acme"}},
      not_in: {"site", {:not_in, ["acme", "x"]}},
      not_equal: {:not, {"site", "acme"}},
      or: {:or, [{"site", {:!=, "ACME"}}, {"id", 9}]}
    ]
  end

  defp engines(db) do
    declared = put_in(domain(), [:source, :tenant_field], :site)
    engine = Selecto.configure!(domain(), db, adapter: Adapter)

    [
      none: engine,
      one: Selecto.Tenant.host_filter(engine, {"site", "ACME"}),
      two: Selecto.Tenant.host_filter(engine, {"site", {:in, ["acme", "ACME", "x"]}}),
      all: Selecto.Tenant.require_tenant_filter(engine, {"site", {:!=, "x"}}),
      same: Selecto.Tenant.host_filter(engine, {"site", "acme"}),
      same_unequal: Selecto.Tenant.host_filter(engine, {"site", {:!=, "acme"}}),
      required_unequal: Selecto.Tenant.require_tenant_filter(engine, {"site", {:!=, "acme"}}),
      same_not: Selecto.Tenant.host_filter(engine, {:not, {"site", "acme"}}),
      domain:
        Selecto.configure!(Map.put(domain(), :required_filters, [{"site", {:!=, "beta"}}]), db,
          adapter: Adapter
        ),
      tenant:
        declared
        |> Selecto.configure!(db, adapter: Adapter)
        |> Selecto.with_tenant(%{tenant_id: "acme", tenant_field: "site"})
    ]
  end

  defp read(query) do
    assert {:ok, {rows, _columns, _aliases}} =
             query |> Selecto.select(["id"]) |> Selecto.order_by(["id"]) |> Selecto.execute()

    List.flatten(rows)
  end

  # The rows that a write changes on the engine.
  defp write(db, operation, limit, engine) do
    reset(db)
    write = SelectoUpdato.new(engine.domain)

    write =
      if operation == :update,
        do: SelectoUpdato.update(write, %{"touched" => 1}),
        else: SelectoUpdato.delete(write)

    write
    |> limit.()
    |> SelectoUpdato.expected_cardinality(:many)
    |> SelectoUpdato.execute(engine)

    left = db |> sql("SELECT id FROM collated_sites WHERE touched = 0") |> List.flatten()
    for {id, _site} <- @rows, id not in left, do: id
  end

  defp reset(db) do
    values = Enum.map_join(@rows, ", ", fn {id, site} -> "(#{id}, '#{site}', 0)" end)
    sql(db, "DELETE FROM collated_sites")
    sql(db, "INSERT INTO collated_sites VALUES " <> values)
  end

  defp domain do
    columns = %{id: %{type: :integer}, site: %{type: :string}, touched: %{type: :integer}}

    %{
      name: "Sites",
      source: %{
        source_table: "collated_sites",
        primary_key: :id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{
          update: %{enabled: true, bulk: true},
          delete: %{enabled: true, bulk: true}
        },
        fields: %{touched: %{updatable: true}}
      }
    }
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = Adapter.execute(db, statement, [], [])
    rows
  end

  defp connection_options do
    [
      hostname: System.get_env("SELECTO_MARIADB_HOST", "127.0.0.1"),
      port: System.get_env("SELECTO_MARIADB_PORT", "3306") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]
  end
end
