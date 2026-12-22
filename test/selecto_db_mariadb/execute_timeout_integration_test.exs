defmodule SelectoDBMariaDB.ExecuteTimeoutIntegrationTest do
  # execute/4 ends within its timeout on every connection it takes: the server
  # stops what it can, and a connection it did not stop in time closes.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Selecto.Write.Command

  @moduletag :requires_db
  @moduletag :mariadb
  @moduletag timeout: 60_000

  @adapter SelectoDBMariaDB.Adapter
  @slow "SELECT COUNT(*) FROM information_schema.COLUMNS a, information_schema.COLUMNS b, " <>
          "information_schema.COLUMNS c WHERE a.COLUMN_NAME <> b.COLUMN_NAME"

  setup do
    options = [
      hostname: System.get_env("SELECTO_MARIADB_HOST", "127.0.0.1"),
      port: System.get_env("SELECTO_MARIADB_PORT", "3306") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_timeout_" <>
        Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    {:ok, admin} = MyXQL.start_link(options)
    MyXQL.query!(admin, "CREATE DATABASE #{database}")
    Process.unlink(admin)

    on_exit(fn ->
      MyXQL.query!(admin, "DROP DATABASE #{database}")
      GenServer.stop(admin)
    end)

    options = Keyword.merge(options, database: database, pool_size: 1)
    conn = start_supervised!({MyXQL, options}, id: :conn)
    other = start_supervised!({MyXQL, options}, id: :other)
    MyXQL.query!(conn, "CREATE TABLE items (id INT PRIMARY KEY, name VARCHAR(20)) ENGINE=InnoDB")
    MyXQL.query!(conn, "INSERT INTO items VALUES (1, 'kept'), (2, 'kept')")
    {:ok, conn: conn, other: other}
  end

  defp id(conn), do: MyXQL.query!(conn, "SELECT CONNECTION_ID()").rows

  defp within(limit, fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    assert System.monotonic_time(:millisecond) - started < limit
    result
  end

  defp canceled(conn, opts \\ []) do
    within(1_000, fn ->
      assert {:error, %Selecto.Error{details: %{category: :query_canceled}}} =
               @adapter.execute(conn, @slow, [], Keyword.put(opts, :timeout, 200))
    end)
  end

  test "the server stops the statement, and the connection stays", %{conn: conn} do
    before = id(conn)

    for opts <- [
          [],
          [selecto_read: true],
          [selecto_read: true, selecto_generated: true]
        ] do
      canceled(conn, opts)
      assert id(conn) == before
    end
  end

  test "a held connection keeps its transaction", %{conn: conn} do
    assert {:ok, :done} =
             MyXQL.transaction(conn, fn tx ->
               MyXQL.query!(tx, "UPDATE items SET name = 'host' WHERE id = 1")
               canceled(tx)
               canceled(tx, selecto_read: true, selecto_generated: true)

               assert {:ok, %{rows: [["host"]]}} =
                        @adapter.execute(tx, "SELECT name FROM items WHERE id = 1", [],
                          timeout: 5_000
                        )

               :done
             end)

    assert MyXQL.query!(conn, "SELECT name FROM items ORDER BY id").rows == [["host"], ["kept"]]
  end

  # A session limit the server does not have stands in for one that never answers.
  test "a held connection the server does not free closes with its transaction",
       %{conn: conn, other: other} do
    capture_log(fn ->
      result =
        MyXQL.transaction(conn, fn tx ->
          MyXQL.query!(tx, "UPDATE items SET name = 'lost' WHERE id = 1")

          SelectoDBMariaDB.Session.within_deadline(tx, [timeout: 100], fn ->
            assert {:error, %DBConnection.ConnectionError{}} =
                     within(1_000, fn ->
                       SelectoDBMariaDB.Session.driver(tx, fn ->
                         MyXQL.query(tx, "SELECT 'late', SLEEP(0.4)")
                       end)
                     end)
          end)

          Process.sleep(500)
          # Never the late reply.
          assert {:error, %DBConnection.ConnectionError{}} = MyXQL.query(tx, "SELECT 'next'")
          :committed
        end)

      refute match?({:ok, _}, result)
    end)

    assert MyXQL.query!(other, "SELECT name FROM items WHERE id = 1").rows == [["kept"]]
    assert MyXQL.query!(conn, "SELECT 1").rows == [[1]]
  end

  test "a write waiting for a lock ends at its timeout and commits nothing",
       %{conn: conn, other: other} do
    {:ok, command} =
      Command.new(%{
        operation: :update,
        relation: "items",
        assignments: [%{field: :name, value: {:literal, "mine"}}],
        predicate: {:eq, {:field, :id}, {:literal, 1}}
      })

    write = &@adapter.execute_write_unsafe(&1, command, timeout: 300)

    capture_log(fn ->
      DBConnection.run(other, fn holder ->
        MyXQL.query!(holder, "BEGIN", [], query_type: :text)
        MyXQL.query!(holder, "SELECT * FROM items WHERE id = 1 FOR UPDATE")

        within(2_000, fn -> assert {:error, %Selecto.Write.Error{}} = write.(conn) end)

        within(2_000, fn ->
          MyXQL.transaction(conn, fn tx ->
            MyXQL.query!(tx, "UPDATE items SET name = 'host' WHERE id = 2")
            assert {:error, %Selecto.Write.Error{}} = write.(tx)
            MyXQL.rollback(tx, :done)
          end)
        end)

        MyXQL.query!(holder, "ROLLBACK", [], query_type: :text)
      end)
    end)

    assert {:ok, %{affected_rows: 1}} = write.(conn)
    assert MyXQL.query!(other, "SELECT name FROM items ORDER BY id").rows == [["mine"], ["kept"]]
  end

  test "Selecto.execute/2 runs in the caller and reports its own timeout", %{conn: conn} do
    MyXQL.query!(conn, "CREATE VIEW slow AS SELECT 1 AS id, (#{@slow}) AS n")

    read = fn table ->
      %{
        name: "T",
        source: %{
          source_table: table,
          primary_key: :id,
          fields: [:id],
          columns: %{id: %{type: :integer}},
          associations: %{}
        },
        schemas: %{},
        joins: %{}
      }
      |> put_in([:source, :fields], [:id, :n])
      |> put_in([:source, :columns, :n], %{type: :integer})
      |> Selecto.configure!(conn, adapter: @adapter, validate: false)
    end

    before = id(conn)

    assert {:error, %Selecto.Error{} = error} =
             within(1_500, fn ->
               read.("slow") |> Selecto.select(["n"]) |> Selecto.execute(timeout: 300)
             end)

    assert error.type == :timeout_error
    assert id(conn) == before

    assert {:ok, {[[1], [2]], _, _}} =
             read.("items") |> Selecto.select(["id"]) |> Selecto.execute()
  end

  test "in_transaction?/1 is the caller's own transaction only", %{conn: conn} do
    refute @adapter.in_transaction?(conn)

    DBConnection.run(conn, fn held ->
      refute @adapter.in_transaction?(held)
      MyXQL.query!(held, "BEGIN", [], query_type: :text)
      assert @adapter.in_transaction?(held)
      assert @adapter.in_transaction?(%{adapter: @adapter, connection: held})
      refute @adapter.in_transaction?(conn)
      MyXQL.query!(held, "ROLLBACK", [], query_type: :text)
      refute @adapter.in_transaction?(held)
    end)
  end
end
