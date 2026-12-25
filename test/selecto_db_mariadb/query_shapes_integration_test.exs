defmodule SelectoDBMariaDB.QueryShapesIntegrationTest do
  # Query shapes that MariaDB or its driver takes differently: a CTE that nothing
  # reads, a union whose operand has a CTE, a limited subquery in IN, ANY and ALL,
  # and a search without its FULLTEXT index. The tenants share a row of `products`.
  use ExUnit.Case, async: false

  @moduletag :requires_db
  @moduletag :mariadb
  @moduletag timeout: 120_000

  @adapter SelectoDBMariaDB.Adapter

  defp opts do
    [
      hostname: System.fetch_env!("SELECTO_MARIADB_HOST"),
      port: System.fetch_env!("SELECTO_MARIADB_PORT") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]
  end

  setup_all do
    {:ok, admin} = MyXQL.start_link(opts())

    db =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_shapes_" <>
        "#{System.unique_integer([:positive])}"

    MyXQL.query!(admin, "CREATE DATABASE `#{db}`", [], query_type: :text)
    {:ok, ddl} = MyXQL.start_link(Keyword.put(opts(), :database, db))

    for sql <- [
          "CREATE TABLE products (id INT PRIMARY KEY, name VARCHAR(20))",
          "CREATE TABLE orders (id INT PRIMARY KEY, tenant_id INT, product_id INT, note VARCHAR(20))",
          "INSERT INTO products VALUES (1, 'shared'), (2, 'other')",
          "INSERT INTO orders VALUES (1, 1, 1, 'a'), (2, 2, 1, 'b'), (3, 1, 2, 'c'), (4, 2, 2, 'd')"
        ],
        do: MyXQL.query!(ddl, sql, [], query_type: :text)

    GenServer.stop(ddl)

    on_exit(fn ->
      {:ok, a} = MyXQL.start_link(opts())
      MyXQL.query!(a, "DROP DATABASE IF EXISTS `#{db}`", [], query_type: :text)
    end)

    %{db: db}
  end

  setup %{db: db} do
    {:ok, conn} = @adapter.connect(Keyword.put(opts(), :database, db))
    %{conn: conn}
  end

  defp orders(conn, tenant) do
    %{
      name: "orders",
      source: %{
        source_table: "orders",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id, :product_id, :note],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          tenant_id: %{type: :integer},
          product_id: %{type: :integer},
          note: %{type: :string}
        },
        associations: %{
          product: %{
            queryable: :products,
            field: :product,
            owner_key: :product_id,
            related_key: :id
          }
        }
      },
      schemas: %{
        products: %{
          source_table: "products",
          primary_key: :id,
          fields: [:id, :name],
          redact_fields: [],
          columns: %{id: %{type: :integer}, name: %{type: :string}},
          associations: %{}
        }
      },
      joins: %{product: %{type: :left, name: "product"}}
    }
    |> Selecto.configure!(conn, adapter: @adapter, validate: false)
    |> Selecto.Tenant.require_tenant_filter("tenant_id", tenant)
    |> Selecto.select(["id"])
  end

  defp rows(query) do
    assert {:ok, {rows, _, _}} = Selecto.execute(query)
    Enum.sort(rows)
  end

  test "a CTE that nothing reads changes no result", %{conn: conn} do
    for {tenant, expected} <- [{1, [[1], [3]]}, {2, [[2], [4]]}] do
      base = orders(conn, tenant)
      assert rows(Selecto.with_cte(base, "extra", fn -> base end, columns: ["id"])) == expected

      assert base
             |> Selecto.with_cte("extra", fn -> Selecto.filter(base, {"note", "a"}) end,
               columns: ["id"]
             )
             |> Selecto.filter({"product.name", "shared"})
             |> rows() == [hd(expected)]
    end
  end

  test "a union takes an operand with a CTE, on either side", %{conn: conn} do
    first = orders(conn, 1)
    second = Selecto.filter(first, {"note", "c"})
    with_cte = Selecto.with_cte(first, "extra", fn -> first end, columns: ["id"])

    joined =
      first
      |> Selecto.with_cte("mine", fn -> Selecto.filter(first, {"note", "a"}) end,
        columns: ["mine_id"],
        join: [
          owner_key: :id,
          related_key: :mine_id,
          type: :inner,
          fields: %{"mine_id" => %{type: :integer}}
        ]
      )

    assert rows(Selecto.union(with_cte, second)) == [[1], [3]]
    assert rows(Selecto.union(second, with_cte)) == [[1], [3]]
    assert rows(Selecto.union(with_cte, with_cte)) == [[1], [3]]
    assert rows(joined) == [[1]]
    assert rows(Selecto.union(joined, second)) == [[1], [3]]
    assert rows(Selecto.union(second, joined)) == [[1], [3]]

    assert rows(joined |> Selecto.union(second) |> Selecto.union(joined, all: true)) ==
             [[1], [1], [3]]
  end

  test "a limited subquery in IN, ANY and ALL is an unsupported feature", %{conn: conn} do
    base = orders(conn, 1)
    limited = base |> Selecto.order_by("id") |> Selecto.limit(1)

    for filter <- [
          {"id", {:subquery, :in, limited}},
          {"id", :>=, {:subquery, :any, limited}},
          {"id", :>=, {:subquery, :all, limited}}
        ] do
      assert {:error, %Selecto.Error{details: %{reason: :unsupported_feature}}} =
               base |> Selecto.filter(filter) |> Selecto.execute()
    end

    assert base |> Selecto.filter({"id", {:subquery, :in, base}}) |> rows() == [[1], [3]]
  end

  test "a search without its FULLTEXT index says so", %{conn: conn} do
    assert {:error, %Selecto.Error{details: %{category: :fulltext_index_missing}}} =
             orders(conn, 1)
             |> Selecto.filter({["note"], {:text_search, "a"}})
             |> Selecto.execute()
  end

  test "a prepared statement does not wait for a delayed acknowledgement", %{conn: conn, db: db} do
    # So that this connection is open before the ports are compared.
    {:ok, _} = @adapter.execute(conn, "SELECT 1", [], [])

    socket_options = fn options ->
      before = Port.list()
      {:ok, conn} = @adapter.connect(options ++ [database: db] ++ opts())
      {:ok, _} = @adapter.execute(conn, "SELECT ? + 1", [1], [])

      sockets =
        for port <- Port.list() -- before, Port.info(port, :name) == {:name, ~c"tcp_inet"} do
          {:ok, found} = :inet.getopts(port, [:nodelay, :keepalive])
          found
        end

      GenServer.stop(conn)
      sockets
    end

    assert [options] = socket_options.([])
    assert options[:nodelay]
    assert [options] = socket_options.(socket_options: [keepalive: true])
    assert options[:nodelay] and options[:keepalive]
    assert [options] = socket_options.(socket_options: [nodelay: false])
    refute options[:nodelay]
  end
end
