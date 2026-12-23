defmodule SelectoDBMariaDB.GuardedInsertCollationIntegrationTest do
  # A write that a query limits reaches the rows that the query shows, and an
  # insert is admitted when the query shows the new row. The caller's filters
  # keep the column's collation; the host's limits and the tenant compare text
  # as it is stored, the caller's equal filter beside them or not.
  use ExUnit.Case, async: false

  alias SelectoDBMariaDB.Adapter

  @moduletag :requires_db
  @moduletag :mariadb
  @moduletag timeout: 240_000

  # Both take case and accents as equal, the default trailing spaces too.
  @collations ["utf8mb4_uca1400_ai_ci", "utf8mb4_uca1400_nopad_ai_ci"]
  @sites ["acme", "ACME", "ácme", "acme ", "beta"]

  for collation <- @collations do
    describe "COLLATE #{collation}" do
      @describetag collation: collation

      test "an insert is admitted when its query shows the new row", ctx do
        with_table(ctx.collation, fn conn ->
          for {host, engine} <- engines(conn), {caller, filter} <- filters(), site <- @sites do
            query = Selecto.filter(engine, filter)

            reset(conn, [{1, site}])
            shown = read(query)

            reset(conn, [])
            result = insert(site, [query], engine)
            stored = ids(conn, "SELECT id FROM collated_sites")

            assert {host, caller, site, stored} == {host, caller, site, shown}
            expected = if shown == [], do: :error, else: :ok
            assert {host, caller, site, elem(result, 0)} == {host, caller, site, expected}
          end
        end)
      end

      test "an insert outside a host's limit is refused, whatever the caller filters by", ctx do
        with_table(ctx.collation, fn conn ->
          for {host, engine} <- exact_engines(conn),
              filter <- [
                {"site", "acme"},
                {"site", {:in, ["acme", "ACME"]}},
                {"site", {:!=, "x"}}
              ] do
            caller =
              engine.domain
              |> Selecto.configure!(conn, adapter: Adapter)
              |> Selecto.filter(filter)

            for {guards, queries} <- [
                  one: [Selecto.filter(engine, filter)],
                  host_first: [engine, caller],
                  caller_first: [caller, engine]
                ],
                site <- @sites -- ["acme"] do
              reset(conn, [])
              result = insert(site, queries, engine)

              assert {host, filter, guards, site, elem(result, 0)} ==
                       {host, filter, guards, site, :error}

              assert ids(conn, "SELECT id FROM collated_sites") == []
            end

            reset(conn, [])
            assert {:ok, _result} = insert("acme", [engine, caller], engine)
          end
        end)
      end

      test "an update or delete changes the rows that its query shows", ctx do
        with_table(ctx.collation, fn conn ->
          rows = Enum.with_index(@sites, &{&2 + 1, &1})

          for {host, engine} <- engines(conn), {caller, filter} <- filters() do
            query = Selecto.filter(engine, filter)
            reset(conn, rows)
            shown = read(query)

            for operation <- [:update, :delete] do
              reset(conn, rows)
              change(operation, query, engine)
              left = ids(conn, "SELECT id FROM collated_sites WHERE touched = 0")
              changed = for {id, _site} <- rows, id not in left, do: id

              assert {host, caller, operation, changed} == {host, caller, operation, shown}
            end
          end
        end)
      end
    end
  end

  defp insert(site, queries, engine) do
    write =
      SelectoUpdato.new(engine.domain)
      |> SelectoUpdato.insert(%{"id" => 1, "site" => site, "touched" => 0})

    queries
    |> Enum.reduce(write, &SelectoUpdato.enforce_query(&2, &1))
    |> SelectoUpdato.execute(engine)
  end

  defp change(operation, query, engine) do
    write = SelectoUpdato.new(engine.domain)

    write =
      if operation == :update,
        do: SelectoUpdato.update(write, %{"touched" => 1}),
        else: SelectoUpdato.delete(write)

    write
    |> SelectoUpdato.enforce_query(query)
    |> SelectoUpdato.expected_cardinality(:many)
    |> SelectoUpdato.execute(engine)
  end

  defp filters do
    [
      equal: {"site", "acme"},
      other: {"site", "ACME"},
      in: {"site", {:in, ["acme", "x"]}},
      unequal: {"site", {:!=, "acme"}},
      not_in: {"site", {:not_in, ["acme", "x"]}},
      not_equal: {:not, {"site", "acme"}},
      or: {:or, [{"site", {:!=, "ACME"}}, {"id", 9}]}
    ]
  end

  defp engines(conn) do
    engine = Selecto.configure!(domain(), conn, adapter: Adapter)
    host = &Selecto.Tenant.host_filter(engine, &1)

    [
      none: engine,
      one: host.({"site", "ACME"}),
      same: host.({"site", "acme"}),
      same_unequal: host.({"site", {:!=, "acme"}}),
      any_of: host.({:or, [{"site", "acme"}, {"site", "beta"}]}),
      all_of: host.({:and, [{"site", "acme"}, {"site", {:!=, "x"}}]}),
      none_of: host.({:not, {:or, [{"site", "ACME"}, {"id", 9}]}}),
      not_all_of: host.({:not, {:and, [{"site", {:!=, "acme"}}, {"id", {:!=, 9}}]}}),
      required: Selecto.Tenant.require_tenant_filter(engine, {"site", {:!=, "x"}}),
      tenant: Keyword.fetch!(exact_engines(conn), :tenant)
    ]
  end

  # Each limits to "acme" as it is stored.
  defp exact_engines(conn) do
    acme = {"site", "acme"}
    engine = Selecto.configure!(domain(), conn, adapter: Adapter)
    declared = put_in(domain(), [:source, :tenant_field], :site)

    [
      host: Selecto.Tenant.host_filter(engine, acme),
      required: Selecto.Tenant.require_tenant_filter(engine, acme),
      tenant_filter: Selecto.with_tenant(engine, %{required_filters: [acme]}),
      tenant:
        declared
        |> Selecto.configure!(conn, adapter: Adapter)
        |> Selecto.with_tenant(%{tenant_id: "acme", tenant_field: "site"})
    ]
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
          insert: %{enabled: true},
          update: %{enabled: true, bulk: true},
          delete: %{enabled: true, bulk: true}
        },
        fields: %{
          id: %{insertable: true},
          site: %{insertable: true},
          touched: %{insertable: true, updatable: true}
        }
      }
    }
  end

  defp read(query) do
    {:ok, {rows, _columns, _aliases}} = query |> Selecto.select(["id"]) |> Selecto.execute()
    rows |> List.flatten() |> Enum.sort()
  end

  defp ids(conn, sql), do: conn |> sql!(sql) |> Map.fetch!(:rows) |> List.flatten() |> Enum.sort()

  defp reset(conn, rows) do
    sql!(conn, "DELETE FROM collated_sites")

    for {id, site} <- rows,
        do: sql!(conn, "INSERT INTO collated_sites VALUES (#{id}, '#{site}', 0)")
  end

  defp with_table(collation, fun) do
    {:ok, admin} = Adapter.connect(connection_options())

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_collated_" <>
        "#{System.system_time(:microsecond)}_#{System.unique_integer([:positive])}"

    sql!(admin, "CREATE DATABASE `#{database}`")

    try do
      {:ok, conn} = Adapter.connect(Keyword.put(connection_options(), :database, database))

      try do
        sql!(
          conn,
          "CREATE TABLE collated_sites (id INT PRIMARY KEY, " <>
            "site VARCHAR(20) COLLATE #{collation}, touched INT) ENGINE=InnoDB"
        )

        fun.(conn)
      after
        Adapter.disconnect(conn)
      end
    after
      MyXQL.query(admin, "DROP DATABASE IF EXISTS `#{database}`", [], query_type: :text)
      Adapter.disconnect(admin)
    end
  end

  defp sql!(conn, sql), do: MyXQL.query!(conn, sql, [], query_type: :text)

  defp connection_options do
    [
      hostname: System.get_env("SELECTO_MARIADB_HOST", "127.0.0.1"),
      port: System.get_env("SELECTO_MARIADB_PORT", "3306") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]
  end
end
