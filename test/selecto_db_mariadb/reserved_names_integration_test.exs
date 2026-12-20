defmodule SelectoDBMariaDB.ReservedNamesIntegrationTest do
  @moduledoc """
  Tables, joins and columns may have names that the database reserves.
  """
  use ExUnit.Case, async: false

  alias SelectoDBMariaDB.Adapter

  @moduletag :requires_db
  @moduletag :mariadb

  setup do
    {:ok, admin} = Adapter.connect(connection_options())

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_reserved_" <>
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
          "CREATE TABLE `lines` (id INTEGER PRIMARY KEY, `keys` INTEGER, `rows` INTEGER)",
          "CREATE TABLE `groups` (id INTEGER PRIMARY KEY, `rows` INTEGER)",
          "INSERT INTO `lines` VALUES (1, 1, 5), (2, 2, 6)",
          "INSERT INTO `groups` VALUES (1, 7)"
        ],
        do: sql(db, statement)

    %{db: db}
  end

  test "reserved names are quoted in reads and writes", %{db: db} do
    engine = Selecto.configure!(lines(), db, adapter: Adapter)

    for type <- [:left, :inner] do
      query =
        engine
        |> Selecto.join(:lines,
          type: type,
          source: "lines",
          on: [%{left: "id", right: "id"}],
          fields: %{rows: %{type: :integer}}
        )
        |> Selecto.select(["rows", "over.rows", "lines.rows"])
        |> Selecto.filter({"over.rows", 7})
        |> Selecto.order_by(["keys"])

      assert {:ok, {[[5, 7, 5]], _columns, _aliases}} = Selecto.execute(query)
    end

    assert {:ok, _result} =
             engine
             |> Selecto.write()
             |> SelectoUpdato.update(%{"rows" => 8})
             |> SelectoUpdato.filter({"keys", 1})
             |> SelectoUpdato.execute()

    assert sql(db, "SELECT `rows` FROM `lines` ORDER BY id") == [[8], [6]]
  end

  test "a related table with a reserved name is quoted in a subselect and related rows", %{
    db: db
  } do
    engine = Selecto.configure!(lines(), db, adapter: Adapter)

    assert {:ok, {[[1, _rows], [2, _none]], _columns, _aliases}} =
             engine
             |> Selecto.select(["id"])
             |> Selecto.subselect(["groups.rows"])
             |> Selecto.order_by(["id"])
             |> Selecto.execute()

    assert {:ok, {[[1, _rows], [2, _none]], _columns, _aliases}} =
             engine
             |> Selecto.select([
               "id",
               Selecto.Expr.as(Selecto.Expr.related_rows("over", ["rows"]), "r")
             ])
             |> Selecto.order_by(["id"])
             |> Selecto.execute()
  end

  defp lines do
    "lines"
    |> domain([:id, :keys, :rows])
    |> put_in([:source, :associations, :over], %{
      queryable: :groups,
      field: :over,
      owner_key: :keys,
      related_key: :id
    })
    |> put_in([:schemas, :groups], domain("groups", [:id, :rows]).source)
    |> put_in([:joins, :over], %{type: :left, name: "over"})
    |> Map.put(:writes, %{
      operations: %{update: %{enabled: true}},
      fields: %{rows: %{updatable: true}}
    })
  end

  defp domain(table, fields) do
    %{
      name: table,
      source: %{
        source_table: table,
        primary_key: :id,
        fields: fields,
        redact_fields: [],
        columns: Map.new(fields, &{&1, %{type: :integer}}),
        associations: %{}
      },
      schemas: %{},
      joins: %{}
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
