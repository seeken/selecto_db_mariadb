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

  test "lag and lead with a default, in an order of a computed column", context do
    # Each constant is a parameter of its own, bound where it stands in the statement.
    computed = %{
      "total_or_30" => %{select: {:coalesce, ["total", {:literal, 30}]}, type: :decimal},
      "kind_no" => %{
        select: {:case, [{[{"kind", "shop"}], {:literal, 1}}], {:literal, 2}},
        type: :integer
      },
      "number" => %{
        select: {:case, [{[{"kind", "web"}], "id"}], {:literal, 100}},
        type: :integer
      }
    }

    sales =
      sales_domain()
      |> Map.put(:custom_columns, computed)
      |> Selecto.configure!(context.connection, adapter: @adapter)
      |> Selecto.select(["id"])
      |> Selecto.order_by(["id"])

    by_total = [order_by: [{"total_or_30", :desc}]]

    for {function, arguments, over, expected} <- [
          {:lag, ["id", 1, -7], by_total, [2, 4, -7, 3]},
          {:lag, ["number", 1, -5], [partition_by: ["kind_no"]] ++ by_total, [2, -5, -5, 100]},
          {:lag, ["id", 2, -7], [order_by: ["id"]], [-7, -7, 1, 2]},
          # The default is for a missing row, not for the NULL of row 4.
          {:lead, ["total", 1, 0], [order_by: ["id"]], [25, 40, nil, 0]},
          {:lead, ["total", 1], [order_by: ["id"]], [25, 40, nil, nil]},
          {:lead, ["total", 1, nil], [order_by: ["id"]], [25, 40, nil, nil]}
        ] do
      query = Selecto.window_function(sales, function, arguments, over: over, as: "w")
      assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)

      values =
        Enum.map(rows, fn
          [_id, %Decimal{} = value] -> Decimal.to_integer(value)
          [_id, value] -> value
        end)

      assert {function, arguments, values} == {function, arguments, expected}
    end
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

  test "a number in a JSON path is an index or a key, whichever the value has", context do
    documents = [
      ~s({"a":5}),
      ~s({"a":"x"}),
      ~s({"a":true}),
      ~s({"a":null}),
      ~s({}),
      ~s({"a":{"b":1}}),
      ~s({"a":{"0":7,"1":[4]}}),
      ~s({"a":[9,[3,{"0":"x"}]]}),
      ~s({"a":[null]}),
      ~s([6,[7]])
    ]

    MyXQL.query!(context.connection, "CREATE TABLE documents (id INT, doc JSON)", [])

    for {document, id} <- Enum.with_index(documents, 1),
        do:
          MyXQL.query!(context.connection, "INSERT INTO documents VALUES (?, ?)", [id, document])

    base =
      sales_domain()
      |> put_in([:source, :source_table], "documents")
      |> put_in([:source, :fields], [:id, :doc])
      |> put_in([:source, :associations], %{})
      |> Map.put(:joins, %{})
      |> Selecto.configure!(context.connection, adapter: @adapter)

    for {path, texts, ids} <- [
          {["a", 0], %{7 => "7", 8 => "9"}, [7, 8, 9]},
          {["a", 1, 0], %{7 => "4", 8 => "3"}, [7, 8]},
          {["a", 1, 1, 0], %{8 => "x"}, [8]},
          {["a", 2], %{}, []},
          {["a", "01", 0], %{8 => "3"}, [8]},
          {[0], %{10 => "6"}, [10]},
          {[1, 0], %{10 => "7"}, [10]}
        ],
        dotted <- dotted(path) do
      query =
        base
        |> Selecto.select([
          "id",
          {:computed_value, ["json_text", "doc", path]}
        ])
        |> Selecto.json_select({:json_extract_text, "doc", dotted, as: "text"})
        |> Selecto.order_by(["id"])

      assert for([id, text, _] <- rows(query), text, into: %{}, do: {id, text}) == texts

      extracted = for [id, _, text] <- rows(query), text != nil, do: {id, text}
      assert Map.new(extracted) == texts

      exists = Selecto.filter(query, Expr.json_path_exists("doc", dotted))
      assert Enum.map(rows(exists), &hd/1) == ids
    end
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

  test "instants keep theirs, and readings without a zone are in the query's", context do
    tokyo = DateTime.shift_zone!(~U[2026-03-08 06:30:00Z], "Asia/Tokyo", Tzdata.TimeZoneDatabase)
    query = instants(context)
    kolkata = Selecto.timezone(query, "Asia/Kolkata")

    ids = fn query, filter ->
      query |> Selecto.select(["id"]) |> Selecto.filter(filter) |> rows()
    end

    for query <- [query, kolkata], value <- [tokyo, "2026-03-08T15:30:00+09:00"] do
      assert ids.(query, {"paid_at", value}) == [[1]]
      assert ids.(query, {"paid_at", {:in, [value]}}) == [[1]]
      assert ids.(query, {Expr.nullif("paid_at", Expr.lit(value)), nil}) == [[1]]
      assert ids.(query, {Expr.coalesce(["paid_at", Expr.lit(value)]), value}) == [[1]]
    end

    for {query, id} <- [{query, 1}, {kolkata, 2}],
        value <- ["2026-03-08 06:30:00", ~N[2026-03-08 06:30:00]] do
      assert ids.(query, {"paid_at", value}) == [[id]]
      assert ids.(query, {Expr.nullif("paid_at", Expr.lit(value)), nil}) == [[id]]

      assert ids.(
               query,
               {{:computed_value,
                 ["nullif", ["field", "paid_at"], ["literal", to_string(value), "utc_datetime"]]},
                nil}
             ) == [[id]]
    end

    assert query |> ids.({Expr.cast("paid_at", :date), ~D[2026-03-08]}) |> Enum.sort() == [
             [1],
             [2]
           ]

    assert query
           |> Selecto.select([Expr.cast("text", :utc_datetime)])
           |> Selecto.order_by(["id"])
           |> rows()
           |> Enum.map(fn [value] -> to_string(value) |> binary_part(0, 19) end) ==
             ["2026-03-08 06:30:00", "2026-03-08 01:00:00"]

    # This database has no zones to make a local date or an instant with.
    for expression <- [Expr.cast("paid_at", :date), Expr.cast("text", :utc_datetime)] do
      assert {:error, %Selecto.Error{details: %{unsupported_feature: :computed_value}}} =
               kolkata |> Selecto.select([expression]) |> Selecto.execute()
    end
  end

  test "a date or time beside an instant can be part of a group key", context do
    query = instants(context)

    values = [
      "2026-03-08",
      "2026-03-08 06:30:00",
      "2026-03-08T15:30:00+09:00",
      ~D[2026-03-08],
      ~N[2026-03-08 06:30:00],
      ~U[2026-03-08 06:30:00Z]
    ]

    for value <- values,
        literal = Expr.lit(value),
        key <- [
          Expr.coalesce(["paid_at", literal]),
          Expr.nullif("paid_at", literal),
          Expr.greatest(["paid_at", literal]),
          Expr.case_when([{{"paid_at", :not_null}, {:field, "paid_at"}}], literal),
          {:computed_value,
           ["coalesce", ["field", "paid_at"], ["literal", to_string(value), "utc_datetime"]]}
        ] do
      each = query |> Selecto.select([key]) |> rows() |> List.flatten()

      for selected <- [key, Expr.as(key, "moment")] do
        groups =
          query
          |> Selecto.select([selected, Expr.count()])
          |> Selecto.group_by([key])
          |> rows()

        assert {selected, Map.new(groups, &List.to_tuple/1)} ==
                 {selected, Enum.frequencies(each)}
      end
    end
  end

  defp instants(%{connection: connection}) do
    for sql <- [
          "DROP TABLE IF EXISTS instants",
          "CREATE TABLE instants (id INT, paid_at DATETIME(6), text VARCHAR(40))",
          "INSERT INTO instants VALUES (1, '2026-03-08 06:30:00', '2026-03-08T15:30:00+09:00'), " <>
            "(2, '2026-03-08 01:00:00', '2026-03-08 01:00:00')"
        ],
        do: MyXQL.query!(connection, sql, [], query_type: :text)

    columns = %{id: %{type: :integer}, paid_at: %{type: :utc_datetime}, text: %{type: :string}}

    source = %{
      source_table: "instants",
      primary_key: :id,
      fields: Map.keys(columns),
      redact_fields: [],
      columns: columns,
      associations: %{}
    }

    Selecto.configure!(%{name: "Instants", source: source, schemas: %{}, joins: %{}}, connection,
      adapter: @adapter
    )
  end

  test "a decimal can be selected as a literal", context do
    for literal <- [Decimal.new("1.50"), Expr.lit(Decimal.new("1.50"))] do
      query = context |> sales() |> Selecto.select([literal]) |> Selecto.filter({"id", 1})
      assert [[value]] = rows(query)
      assert Decimal.equal?(value, "1.5")
    end
  end

  defp dotted(path) do
    ["$." <> Enum.join(path, "."), "$" <> Enum.map_join(path, &step/1)]
  end

  defp step(key) when is_binary(key), do: "." <> key
  defp step(index), do: "[#{index}]"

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
