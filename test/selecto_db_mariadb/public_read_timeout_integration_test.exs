defmodule SelectoDBMariaDB.PublicReadTimeoutIntegrationTest do
  # A read for a public caller ends after five seconds, unless the host says otherwise.
  use ExUnit.Case, async: false

  @moduletag :requires_db
  @moduletag :mariadb
  @moduletag timeout: 180_000

  alias SelectoDBMariaDB.Adapter
  alias Selecto.Tenant

  setup_all do
    {:ok, admin} = Adapter.connect(options())

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_time_" <>
        "#{System.unique_integer([:positive])}"

    MyXQL.query!(admin, "DROP DATABASE IF EXISTS `#{database}`", [], query_type: :text)
    MyXQL.query!(admin, "CREATE DATABASE `#{database}`", [], query_type: :text)

    on_exit(fn ->
      {:ok, admin} = Adapter.connect(options())
      MyXQL.query!(admin, "DROP DATABASE `#{database}`", [], query_type: :text)
      Adapter.disconnect(admin)
    end)

    options = [database: database, pool_size: 1] ++ options()
    {:ok, connection} = Adapter.connect(options)

    # The view has more than a minute's work for each row.
    for sql <- [
          "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER, body VARCHAR(20))",
          "INSERT INTO notes SELECT a.n * 20 + b.n + 1, 7 + (b.n % 2), 'x' FROM " <>
            "(#{numbers()}) a CROSS JOIN (#{numbers()}) b",
          "CREATE VIEW slow_notes AS SELECT id, tenant_id FROM notes " <>
            "WHERE BENCHMARK(2000000000, MD5(id)) = 1"
        ],
        do: MyXQL.query!(connection, sql, [], query_type: :text)

    Adapter.disconnect(connection)
    %{options: options}
  end

  setup %{options: options} do
    {:ok, connection} = Adapter.connect(options)
    Process.unlink(connection)
    on_exit(fn -> Adapter.disconnect(connection) end)
    %{connection: connection}
  end

  defp numbers, do: Enum.map_join(0..19, " UNION ALL ", &"SELECT #{&1} AS n")

  defp options do
    [
      hostname: System.fetch_env!("SELECTO_MARIADB_HOST"),
      port: System.fetch_env!("SELECTO_MARIADB_PORT") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]
  end

  defp engine(connection, table, opts \\ []) do
    %{
      name: "Notes",
      source: %{
        source_table: table,
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: [:id, :tenant_id],
        columns: %{id: %{type: :integer}, tenant_id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
    |> Selecto.configure!(
      Selecto.Runtime.Context.new(Adapter, connection),
      [adapter: Adapter] ++ opts
    )
    |> Tenant.with_tenant(7)
    |> Selecto.select(["id"])
  end

  defp public(query) do
    {:ok, query} = Tenant.require_read_boundary(query)
    query
  end

  defp session_limit(connection, milliseconds),
    do:
      MyXQL.query!(connection, "SET SESSION max_statement_time = #{milliseconds / 1000}", [],
        query_type: :text
      )

  # The answer and its milliseconds.
  defp timed(read) do
    {microseconds, answer} = :timer.tc(read)
    {answer, div(microseconds, 1000)}
  end

  defp code({:error, error}), do: error.code
  defp code(answer), do: answer

  test "five seconds by default, and the connection stays usable", %{connection: connection} do
    {answer, spent} =
      timed(fn -> connection |> engine("slow_notes") |> public() |> Selecto.execute() end)

    assert code(answer) == :query_timeout
    assert spent in 4_000..20_000

    assert {:ok, {rows, _, _}} = connection |> engine("notes") |> public() |> Selecto.execute()
    assert length(rows) == 200
  end

  test "the host sets another limit", %{connection: connection} do
    query = connection |> engine("slow_notes", public_read_timeout: 300) |> public()
    {answer, spent} = timed(fn -> Selecto.execute(query) end)
    assert code(answer) == :query_timeout
    assert spent < 4_500

    # A limit given with the read counts instead.
    query = connection |> engine("slow_notes") |> public()
    {answer, spent} = timed(fn -> Selecto.execute(query, timeout: 300) end)
    assert code(answer) == :query_timeout
    assert spent < 4_500
  end

  test "without a limit it is as the host's own read", %{connection: connection} do
    queries = [
      engine(connection, "slow_notes"),
      connection |> engine("slow_notes", public_read_timeout: 0) |> public()
    ]

    for query <- queries do
      {answer, spent} = timed(fn -> Selecto.execute(query, timeout: 6_500) end)
      assert {:error, _timed_out} = answer
      assert spent > 6_000
    end
  end

  test "a stricter limit of the session stays", %{connection: connection} do
    session_limit(connection, 300)

    for query <- [
          connection |> engine("slow_notes") |> public(),
          engine(connection, "slow_notes")
        ] do
      {answer, spent} = timed(fn -> Selecto.execute(query) end)
      assert {:error, _timed_out} = answer
      assert spent < 4_500
    end
  end

  test "a stream has it too", %{connection: connection} do
    read = fn ->
      query = connection |> engine("slow_notes", public_read_timeout: 300) |> public()

      try do
        with {:ok, {rows, _columns, _aliases}} <- Selecto.execute_stream(query),
             do: Enum.to_list(rows)
      rescue
        error -> {:raised, error}
      end
    end

    {answer, spent} = timed(read)
    refute is_list(answer)
    assert spent < 4_500
  end
end
