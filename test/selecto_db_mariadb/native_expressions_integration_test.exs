defmodule SelectoDBMariaDB.NativeExpressionsIntegrationTest do
  @moduledoc "Date truncation, sample dispersion, ANY/ALL, JSON paths and ordered arrays."
  use ExUnit.Case, async: false

  alias Selecto.Expr

  @moduletag :requires_db
  @moduletag :mariadb

  @adapter SelectoDBMariaDB.Adapter

  defp options do
    [
      hostname: System.get_env("SELECTO_MARIADB_HOST", "127.0.0.1"),
      port: System.get_env("SELECTO_MARIADB_PORT", "3306") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]
  end

  setup_all do
    {:ok, admin} = MyXQL.start_link(options())

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_native_" <>
        "#{System.unique_integer([:positive])}"

    MyXQL.query!(admin, "CREATE DATABASE `#{database}`", [], query_type: :text)
    {:ok, connection} = MyXQL.start_link(Keyword.put(options(), :database, database))

    for sql <- [
          "CREATE TABLE sales (id INT PRIMARY KEY, kind VARCHAR(10), total DECIMAL(10,2), " <>
            "placed_at DATETIME(6), due_on DATE, doc JSON)",
          "CREATE TABLE sale_lines (id INT PRIMARY KEY, sale_id INT, qty INT)",
          """
          INSERT INTO sales VALUES
            (1, 'web', 10, '2026-03-08 06:30:15.25', '2026-03-08', '{"a":{"b":null},"tags":["x","y"]}'),
            (2, 'web', 25, '2026-05-31 23:59:59', '2026-05-31', '{"a":{"b":5}}'),
            (3, 'shop', 40, '2026-12-28 00:00:00', '2026-12-28', '{"a":7}'),
            (4, 'shop', NULL, NULL, NULL, NULL)
          """,
          "INSERT INTO sale_lines VALUES (1, 1, 9), (2, 1, 3), (3, 1, 5), (4, 2, NULL), (5, 2, 30)"
        ],
        do: MyXQL.query!(connection, sql, [], query_type: :text)

    on_exit(fn ->
      {:ok, admin} = MyXQL.start_link(options())
      MyXQL.query!(admin, "DROP DATABASE `#{database}`", [], query_type: :text)
    end)

    %{connection: connection}
  end

  defp sales(%{connection: connection}),
    do: Selecto.configure!(sales_domain(), connection, adapter: @adapter)

  defp rows(query) do
    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    rows
  end

  defp sql_rows(%{connection: connection}, sql),
    do: MyXQL.query!(connection, sql, []).rows

  @starts [
    second: ["2026-03-08 06:30:15", "2026-05-31 23:59:59", "2026-12-28 00:00:00"],
    minute: ["2026-03-08 06:30:00", "2026-05-31 23:59:00", "2026-12-28 00:00:00"],
    hour: ["2026-03-08 06:00:00", "2026-05-31 23:00:00", "2026-12-28 00:00:00"],
    day: ["2026-03-08 00:00:00", "2026-05-31 00:00:00", "2026-12-28 00:00:00"],
    week: ["2026-03-02 00:00:00", "2026-05-25 00:00:00", "2026-12-28 00:00:00"],
    month: ["2026-03-01 00:00:00", "2026-05-01 00:00:00", "2026-12-01 00:00:00"],
    quarter: ["2026-01-01 00:00:00", "2026-04-01 00:00:00", "2026-10-01 00:00:00"],
    year: ["2026-01-01 00:00:00", "2026-01-01 00:00:00", "2026-01-01 00:00:00"]
  ]

  test "date_trunc gives a DATETIME at every unit", context do
    for {unit, starts} <- @starts do
      query =
        context
        |> sales()
        |> Selecto.select([Expr.date_trunc(unit, "placed_at")])
        |> Selecto.order_by(["id"])

      expected = Enum.map(starts, &[NaiveDateTime.from_iso8601!(&1)]) ++ [[nil]]
      assert rows(query) == expected, "at #{unit}"
    end

    assert [[~N[2026-03-01 00:00:00]]] =
             context
             |> sales()
             |> Selecto.select([Expr.date_trunc(:month, "due_on")])
             |> Selecto.filter({"id", 1})
             |> rows()
  end

  test "date_trunc groups, orders and filters, and refuses a zone", context do
    quarter = Expr.date_trunc(:quarter, "placed_at")

    query =
      context
      |> sales()
      |> Selecto.select([quarter, Expr.sum("total")])
      |> Selecto.filter(Expr.gte(quarter, ~N[2026-04-01 00:00:00]))
      |> Selecto.group_by([quarter])
      |> Selecto.order_by([Expr.desc(quarter)])

    assert rows(query) == [
             [~N[2026-10-01 00:00:00], Decimal.new("40.00")],
             [~N[2026-04-01 00:00:00], Decimal.new("25.00")]
           ]

    domain = put_in(sales_domain(), [:source, :columns, :placed_at, :type], :utc_datetime)
    instants = Selecto.configure!(domain, context.connection, adapter: @adapter)

    zoned =
      Selecto.select(instants, [Expr.date_trunc(:day, "placed_at", timezone: "Asia/Tokyo")])

    assert {:error, %Selecto.Error{}} = Selecto.execute(zoned)
  end

  test "stddev and variance are the sample estimators, also in a window", context do
    query =
      context
      |> sales()
      |> Selecto.select([Expr.stddev("total"), Expr.variance("total"), Expr.stddev_pop("total")])

    assert rows(query) ==
             sql_rows(
               context,
               "SELECT STDDEV_SAMP(total), VAR_SAMP(total), STDDEV_POP(total) FROM sales"
             )

    window =
      context
      |> sales()
      |> Selecto.select(["id"])
      |> Selecto.window_function(:stddev, ["total"], over: [partition_by: ["kind"]], as: "spread")
      |> Selecto.order_by(["id"])

    assert rows(window) ==
             sql_rows(
               context,
               "SELECT id, STDDEV_SAMP(total) OVER (PARTITION BY kind) FROM sales ORDER BY id"
             )

    one =
      context |> sales() |> Selecto.select([Expr.stddev("total")]) |> Selecto.filter({"id", 1})

    assert rows(one) == [[nil]]
  end

  test "ANY, ALL and JSON path existence", context do
    base = context |> sales() |> Selecto.select(["id"]) |> Selecto.order_by(["id"])

    quantities =
      lines_domain()
      |> Selecto.configure!(context.connection, adapter: @adapter)
      |> Selecto.select(["qty"])
      |> Selecto.filter({"qty", :not_null})

    assert rows(Selecto.filter(base, Expr.compare_any(:gt, "total", quantities))) == [
             [1],
             [2],
             [3]
           ]

    assert rows(Selecto.filter(base, Expr.compare_all(:gt, "total", quantities))) == [[3]]

    for {path, ids} <- [{"$.a.b", [[1], [2]]}, {"$.a", [[1], [2], [3]]}, {"$.tags[1]", [[1]]}],
        do: assert(rows(Selecto.filter(base, Expr.json_path_exists("doc", path))) == ids)
  end

  test "a text literal is compared under the collation of the column", context do
    web = {:literal, "WEB"}

    query =
      context
      |> sales()
      |> Selecto.select([
        Expr.nullif("kind", web),
        Expr.cast(Expr.nullif("kind", web), :string),
        Expr.cast(Expr.nullif(Expr.coalesce(["kind", {:literal, "x"}]), web), :string)
      ])
      |> Selecto.order_by(["id"])

    assert [[nil, nil, nil], [nil, nil, nil], ["shop", "shop", "shop"] | _] = rows(query)
  end

  test "a literal keeps its type in computed values", context do
    text = {:literal, "00701"}

    expressions = [
      Expr.cast(text, :string),
      Expr.cast(Expr.coalesce([Expr.nullif(text, text), text]), :string),
      Expr.cast(Expr.nullif(text, {:literal, "701"}), :string),
      Expr.cast(text, :integer),
      Expr.cast(Expr.nullif({:literal, Decimal.new("1.50")}, {:literal, 2.5}), :decimal),
      Expr.cast({:literal, "2026-03-08"}, :date)
    ]

    query = context |> sales() |> Selecto.select(expressions) |> Selecto.filter({"id", 1})

    assert [["00701", "00701", "00701", 701, decimal, date]] = rows(query)
    assert Decimal.equal?(decimal, "1.5")
    assert to_string(date) == "2026-03-08"
  end

  test "an array collection keeps its order and limit", context do
    collection = fn options ->
      context
      |> sales()
      |> Selecto.select(["id"])
      |> Selecto.subselect([
        Map.merge(
          %{fields: ["qty"], target_schema: :line, format: :array_agg, alias: "qtys"},
          options
        )
      ])
      |> Selecto.order_by(["id"])
      |> rows()
      |> Enum.map(fn [id, value] -> [id, value && Jason.decode!(value)] end)
    end

    # NULL last when ascending and first when descending, as on PostgreSQL.
    assert collection.(%{order_by: [{:asc, :qty}]}) ==
             [[1, [3, 5, 9]], [2, [30, nil]], [3, nil], [4, nil]]

    assert collection.(%{order_by: [{:desc, :qty}], limit: 2}) ==
             [[1, [9, 5]], [2, [nil, 30]], [3, nil], [4, nil]]

    for format <- [:array_agg, :json_agg] do
      nulls_last = %{order_by: [{:desc_nulls_last, :qty}], format: format}
      assert collection.(nulls_last) == [[1, [9, 5, 3]], [2, [30, nil]], [3, nil], [4, nil]]

      nulls_first = %{order_by: [{:asc_nulls_first, :qty}], format: format}
      assert collection.(nulls_first) == [[1, [3, 5, 9]], [2, [nil, 30]], [3, nil], [4, nil]]
    end
  end

  test "a decimal can be selected as a literal", context do
    for literal <- [Decimal.new("1.50"), Expr.lit(Decimal.new("1.50"))] do
      query = context |> sales() |> Selecto.select([literal]) |> Selecto.filter({"id", 1})
      assert [[value]] = rows(query)
      assert Decimal.equal?(value, "1.5")
    end
  end

  defp sales_domain do
    %{
      name: "Sales",
      source: %{
        source_table: "sales",
        primary_key: :id,
        fields: [:id, :kind, :total, :placed_at, :due_on, :doc],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          kind: %{type: :string},
          total: %{type: :decimal},
          placed_at: %{type: :naive_datetime},
          due_on: %{type: :date},
          doc: %{type: :json}
        },
        associations: %{
          lines: %{field: :lines, queryable: :line, owner_key: :id, related_key: :sale_id}
        }
      },
      schemas: %{line: lines_source()},
      joins: %{lines: %{name: "Lines", type: :left}}
    }
  end

  defp lines_domain, do: %{name: "Lines", source: lines_source(), schemas: %{}, joins: %{}}

  defp lines_source do
    %{
      source_table: "sale_lines",
      primary_key: :id,
      fields: [:id, :sale_id, :qty],
      redact_fields: [],
      columns: %{id: %{type: :integer}, sale_id: %{type: :integer}, qty: %{type: :integer}},
      associations: %{}
    }
  end
end
