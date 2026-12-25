defmodule SelectoDBMariaDB.JoinTableIntrospectionIntegrationTest do
  # `expand: true` finds the many-to-many associations of a table. The join table may say
  # whose row it is, with a tenant column of its own.
  use ExUnit.Case, async: false

  alias SelectoDBMariaDB.Adapter

  @moduletag :requires_db
  @moduletag :mariadb

  @keys "order_id INT, tag_id INT, FOREIGN KEY (order_id) REFERENCES orders (id), " <>
          "FOREIGN KEY (tag_id) REFERENCES tags (id)"

  test "a join table is found with and without a tenant column" do
    for columns <- [
          @keys,
          "tenant_id INT, #{@keys}",
          "tenant_id INT, FOREIGN KEY (tenant_id) REFERENCES tenants (id), #{@keys}",
          "tenant_id INT, order_id INT, tag_id INT, " <>
            "FOREIGN KEY (tenant_id, order_id) REFERENCES orders (tenant_id, id), " <>
            "FOREIGN KEY (tenant_id, tag_id) REFERENCES tags (tenant_id, id)"
        ] do
      assert %{
               association_type: :many_to_many,
               related_table: "tags",
               related_key: :id,
               join_through: "order_tags",
               join_keys: [order_id: :id, tag_id: :id]
             } = tags = tags(columns)

      scope = Enum.map([:source_scope_key, :through_scope_key, :target_scope_key], &tags[&1])

      if columns =~ "(tenant_id, tag_id)",
        do: assert(scope == [:tenant_id, :tenant_id, :tenant_id]),
        else: assert(scope == [nil, nil, nil])
    end
  end

  test "a foreign key of several columns gives one association that pairs them" do
    with_database(fn connection ->
      driver!(
        connection,
        "CREATE TABLE orders (id INT PRIMARY KEY, tenant_id INT, UNIQUE (id, tenant_id))"
      )

      driver!(
        connection,
        "CREATE TABLE areas (a INT, b INT, tenant_id INT, UNIQUE (tenant_id, a, b))"
      )

      driver!(connection, """
      CREATE TABLE invoices (
        id INT PRIMARY KEY, tenant_id INT, order_id INT, region INT, area_id INT,
        FOREIGN KEY (order_id, tenant_id) REFERENCES orders (id, tenant_id),
        FOREIGN KEY (tenant_id, region, area_id) REFERENCES areas (tenant_id, a, b)
      )
      """)

      for expand <- [false, true] do
        assert {:ok, invoices} = Adapter.introspect_table(connection, "invoices", expand: expand)

        assert keys(invoices.associations) == %{
                 order: [:order_id, :id, :tenant_id, :tenant_id, nil],
                 area: [:area_id, :b, :region, :a, [tenant_id: :tenant_id]]
               }
      end

      assert {:ok, orders} = Adapter.introspect_table(connection, "orders", expand: true)

      assert keys(orders.associations) == %{
               invoices: [:id, :order_id, :tenant_id, :tenant_id, nil]
             }
    end)
  end

  defp keys(associations) do
    names = [:owner_key, :related_key, :source_scope_key, :target_scope_key, :unpaired_keys]
    Map.new(associations, fn {name, a} -> {name, Enum.map(names, &a[&1])} end)
  end

  test "the caller names another tenant column" do
    columns = "org_id INT, FOREIGN KEY (org_id) REFERENCES tenants (id), #{@keys}"
    assert %{join_through: "order_tags"} = tags(columns, tenant_field: "org_id")
    assert tags(columns) == nil
  end

  test "a table with data of its own is no join table" do
    assert tags("tenant_id INT, position INT, #{@keys}") == nil
  end

  defp tags(columns, opts \\ []) do
    with_database(fn connection ->
      driver!(connection, "CREATE TABLE tenants (id INT PRIMARY KEY)")

      for name <- ["orders", "tags"] do
        columns = "id INT PRIMARY KEY, tenant_id INT, UNIQUE (tenant_id, id)"
        driver!(connection, "CREATE TABLE #{name} (#{columns})")
      end

      driver!(connection, "CREATE TABLE order_tags (#{columns})")
      opts = [expand: true] ++ opts
      assert {:ok, table} = Adapter.introspect_table(connection, "orders", opts)
      table.associations[:tags]
    end)
  end

  defp with_database(fun) do
    {:ok, admin} = Adapter.connect(connection_options())

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_join_" <>
        "#{System.system_time(:microsecond)}_#{System.unique_integer([:positive])}"

    driver!(admin, "CREATE DATABASE `#{database}`")

    try do
      {:ok, conn} = Adapter.connect(Keyword.put(connection_options(), :database, database))

      try do
        fun.(conn)
      after
        Adapter.disconnect(conn)
      end
    after
      MyXQL.query(admin, "DROP DATABASE IF EXISTS `#{database}`", [], query_type: :text)
      Adapter.disconnect(admin)
    end
  end

  defp driver!(connection, sql),
    do: assert({:ok, _result} = MyXQL.query(connection, sql, [], query_type: :text))

  defp connection_options do
    [
      hostname: System.fetch_env!("SELECTO_MARIADB_HOST"),
      port: System.fetch_env!("SELECTO_MARIADB_PORT") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]
  end
end
