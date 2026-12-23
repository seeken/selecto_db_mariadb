defmodule SelectoDBMariaDB.StringAggIntegrationTest do
  use ExUnit.Case, async: false

  alias SelectoDBMariaDB.Adapter

  @moduletag :requires_db
  @moduletag :mariadb

  test "the delimiter joins the values as it is written" do
    with_database(fn conn ->
      query = Selecto.configure!(domain(), conn, adapter: Adapter)

      assert rows(query, "tags_list") == [[1, "blue, red"], [2, "blue"], [3, nil]]

      for delimiter <- ["|", "'", "\\", "\\'", " → ", "?", ""],
          options <- [[order_by: "tags.name"], [order_by: "tags.name", distinct: true]] do
        assert rows(query, {:string_agg, "tags.name", delimiter, options}) ==
                 [[1, "blue" <> delimiter <> "red"], [2, "blue"], [3, nil]]
      end
    end)
  end

  defp rows(query, selector) do
    query =
      query
      |> Selecto.select(["id", selector])
      |> Selecto.group_by(["id"])
      |> Selecto.order_by(["id"])

    assert {:ok, {rows, _columns, _aliases}} = Selecto.execute(query)
    if selector == "tags_list", do: Enum.map(rows, &sorted/1), else: rows
  end

  defp sorted([id, nil]), do: [id, nil]

  defp sorted([id, list]),
    do: [id, list |> String.split(", ") |> Enum.sort() |> Enum.join(", ")]

  defp domain do
    tags = %{
      queryable: :tags,
      field: :tags,
      cardinality: :many,
      join_through: "post_tags",
      join_keys: [{:post_id, :id}, {:tag_id, :id}]
    }

    %{
      name: "posts",
      source: relation("posts", %{id: %{type: :integer}}, %{tags: tags}),
      schemas: %{
        tags: relation("tags", %{id: %{type: :integer}, name: %{type: :string}}, %{})
      },
      joins: %{tags: %{type: :tagging}}
    }
  end

  defp relation(table, columns, associations) do
    %{
      source_table: table,
      primary_key: :id,
      fields: Map.keys(columns),
      columns: columns,
      associations: associations,
      redact_fields: []
    }
  end

  defp with_database(test) do
    database = "selecto_string_agg_#{System.system_time(:microsecond)}"

    options = [
      hostname: System.get_env("SELECTO_MARIADB_HOST", "127.0.0.1"),
      port: System.get_env("SELECTO_MARIADB_PORT", "3306") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]

    {:ok, admin} = MyXQL.start_link(options)
    MyXQL.query!(admin, "CREATE DATABASE #{database} CHARACTER SET utf8mb4")

    try do
      {:ok, conn} = options |> Keyword.put(:database, database) |> MyXQL.start_link()

      for statement <- [
            "CREATE TABLE posts(id INT PRIMARY KEY)",
            "CREATE TABLE tags(id INT PRIMARY KEY, name VARCHAR(20))",
            "CREATE TABLE post_tags(post_id INT, tag_id INT)",
            "INSERT INTO posts VALUES(1),(2),(3)",
            "INSERT INTO tags VALUES(1,'red'),(2,'blue')",
            "INSERT INTO post_tags VALUES(1,1),(1,2),(2,2)"
          ],
          do: MyXQL.query!(conn, statement)

      test.(conn)
    after
      MyXQL.query!(admin, "DROP DATABASE #{database}")
    end
  end
end
