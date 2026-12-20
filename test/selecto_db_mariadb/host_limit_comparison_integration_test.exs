defmodule SelectoDBMariaDB.HostLimitComparisonIntegrationTest do
  @moduledoc """
  A host's limit compares text as it is stored, also where it reads another
  table: in related rows and in a nested query. The caller's own filters keep
  the column's collation.
  """
  use ExUnit.Case, async: false

  alias Selecto.Expr
  alias SelectoDBMariaDB.Adapter

  @moduletag :requires_db
  @moduletag :mariadb
  @moduletag timeout: 120_000

  @installers [
    domain: quote(do: &configure(&1, required_filters: [&2])),
    require_tenant_filter: quote(do: &Selecto.Tenant.require_tenant_filter(configure(&1), &2)),
    host_filter: quote(do: &Selecto.Tenant.host_filter(configure(&1), &2)),
    mark_host_scope:
      quote(do: &(&1 |> configure() |> Selecto.filter(&2) |> Selecto.Tenant.mark_host_scope()))
  ]

  setup do
    {:ok, admin} = Adapter.connect(connection_options())

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_hostlim_" <>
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
    create(db, "VARCHAR(20)")
    %{db: db}
  end

  for {name, installer} <- @installers do
    test "#{name} compares exactly in related rows and nested queries", %{db: db} do
      # A domain can declare only a nested IN query.
      for {name, filter, expected} <- limits(db),
          unquote(name) != :domain or name not in [:exists, :site_any, :site_all, :nested_any] do
        query = unquote(installer).(db, filter)
        assert {name, ids(query)} == {name, expected}
      end
    end
  end

  test "the caller's filters keep the column's collation", %{db: db} do
    main = {:subquery, :in, lines(db, {"site", "main"}, "order_id")}

    # The same nested query compiles differently in the two roles.
    for _ <- 1..2 do
      assert db |> configure() |> Selecto.filter({"id", main}) |> ids() == [1, 2]
      assert db |> configure(required_filters: [{"id", main}]) |> ids() == [1]
    end
  end

  test "a write under such a limit is refused", %{db: db} do
    for {name, filter, _expected} <- limits(db), operation <- [:update, :delete] do
      write = db |> configure() |> Selecto.Tenant.host_filter(filter) |> Selecto.write()

      write =
        if operation == :update,
          do: SelectoUpdato.update(write, %{note: "taken"}),
          else: SelectoUpdato.delete(write)

      assert {:error, %{type: type}} =
               write |> SelectoUpdato.filter({"id", 2}) |> SelectoUpdato.execute()

      assert {name, type} == {name, :query_enforcement}
    end

    assert db |> configure() |> Selecto.filter({"note", "old"}) |> ids() == [1, 2, 3]
  end

  # Order 1 has the line of "main", order 2 that of "MAIN", order 3 another's.
  defp limits(db) do
    related = &Expr.related_exists("lines", &1)
    nested = &{"id", {:subquery, :in, lines(db, &1, "order_id")}}
    sites = lines(db, {"id", 2}, "site")

    [
      {:related, related.({"site", "main"}), [1]},
      {:related_not, {:not, related.({"site", "main"})}, [2, 3]},
      {:related_in, related.({"site", {:in, ["main", "zz"]}}), [1]},
      {:related_not_in, related.({"site", {:not_in, ["main"]}}), [2, 3]},
      {:nested, nested.({"site", "main"}), [1]},
      {:nested_not, {:not, nested.({"site", "main"})}, [2, 3]},
      {:nested_in, nested.({"site", {:in, ["main", "zz"]}}), [1]},
      {:nested_twice, nested.({"id", {:subquery, :in, lines(db, {"site", "main"}, "id")}}), [1]},
      {:exists, {:exists, lines(db, [{"site", "main"}, {"id", 2}], "id")}, []},
      {:site_in, {"site", {:subquery, :in, sites}}, []},
      {:site_not_in, {:not, {"site", {:subquery, :in, sites}}}, [1, 2, 3]},
      {:site_any, Expr.compare_any(:eq, "site", sites), []},
      {:site_all, Expr.compare_all(:ne, "site", sites), [1, 2, 3]},
      {:nested_any, Expr.compare_any(:eq, "id", lines(db, {"site", "main"}, "order_id")), [1]}
    ]
  end

  defp lines(db, filter, field) do
    "lines"
    |> relation(%{id: :integer, order_id: :integer, site: :string})
    |> domain(%{})
    |> Selecto.configure!(db, adapter: Adapter)
    |> Selecto.filter(filter)
    |> Selecto.select([field])
  end

  defp configure(db, extra \\ []) do
    association = %{
      queryable: :lines,
      field: :lines,
      owner_key: :id,
      related_key: :order_id,
      cardinality: :many
    }

    "orders"
    |> relation(%{id: :integer, site: :string, note: :string})
    |> Map.put(:associations, %{lines: association})
    |> domain(%{lines: relation("lines", %{id: :integer, order_id: :integer, site: :string})})
    |> Map.merge(Map.new(extra))
    |> Selecto.configure!(db, adapter: Adapter)
  end

  defp domain(source, schemas) do
    %{
      name: source.source_table,
      source: source,
      schemas: schemas,
      joins: %{},
      writes: %{
        operations: %{update: %{enabled: true}, delete: %{enabled: true}},
        fields: %{note: %{updatable: true}}
      }
    }
  end

  defp relation(table, types) do
    %{
      source_table: "shop_#{table}",
      primary_key: :id,
      fields: Map.keys(types),
      redact_fields: [],
      columns: Map.new(types, fn {name, type} -> {name, %{type: type}} end),
      associations: %{}
    }
  end

  defp ids(query) do
    assert {:ok, {rows, _columns, _aliases}} =
             query |> Selecto.select(["id"]) |> Selecto.order_by(["id"]) |> Selecto.execute()

    List.flatten(rows)
  end

  defp create(db, text) do
    for statement <- [
          "CREATE TABLE shop_orders (id INTEGER PRIMARY KEY, site #{text}, note #{text})",
          "CREATE TABLE shop_lines (id INTEGER PRIMARY KEY, order_id INTEGER, site #{text})",
          "INSERT INTO shop_orders VALUES (1, 'main', 'old'), (2, 'main', 'old'), (3, 'main', 'old')",
          "INSERT INTO shop_lines VALUES (1, 1, 'main'), (2, 2, 'MAIN'), (3, 3, 'other')"
        ],
        do: assert({:ok, _result} = Adapter.execute(db, statement, [], []))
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
