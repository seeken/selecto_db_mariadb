defmodule SelectoDBMariaDB.CallLimitIntegrationTest do
  use ExUnit.Case, async: false

  # A server that stops answering, before the statement that asks for the columns.

  alias SelectoDBMariaDB.Adapter, as: Adapter

  @moduletag :requires_db
  @moduletag :mariadb
  @table "call_limit_items"

  @domain %{
    name: "Items",
    source: %{
      source_table: @table,
      primary_key: :id,
      tenant_field: :tenant_id,
      fields: [:id, :name, :tenant_id],
      redact_fields: [],
      columns: %{
        id: %{type: :integer},
        name: %{type: :string},
        tenant_id: %{type: :integer}
      },
      associations: %{}
    },
    schemas: %{},
    joins: %{},
    writes: %{
      schema_version: 1,
      operations: %{insert: %{enabled: true}},
      fields: %{id: %{insertable: true}, name: %{insertable: true}, tenant_id: %{}},
      scope: %{tenant: %{field: :tenant_id, required: true}}
    }
  }

  setup do
    options = [
      hostname: "127.0.0.1",
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD"),
      database: System.fetch_env!("SELECTO_MARIADB_DATABASE"),
      pool_size: 1,
      backoff_min: 10
    ]

    port = "SELECTO_MARIADB_PORT" |> System.fetch_env!() |> String.to_integer()
    direct = start_supervised!({MyXQL, [port: port] ++ options}, id: :direct)

    for sql <- [
          "DROP TABLE IF EXISTS #{@table}",
          "CREATE TABLE #{@table} (id INT PRIMARY KEY, name VARCHAR(20), tenant_id INT)",
          "INSERT INTO #{@table} VALUES (1, 'one', 1), (2, 'two', 2)"
        ],
        do: MyXQL.query!(direct, sql)

    relay = relay(port)
    pool = start_supervised!({MyXQL, [port: relay.port] ++ options}, id: :relayed)

    engine =
      @domain
      |> Selecto.configure!(pool, adapter: Adapter)
      |> Selecto.with_tenant(%{tenant_id: 1, tenant_field: "tenant_id"})
      |> Selecto.require_tenant_filter("tenant_id", 1)

    %{engine: engine, relay: relay, direct: direct, pool: pool}
  end

  test "a read's timeout covers the whole call", %{engine: engine, relay: relay} do
    query = Selecto.select(engine, ["id"])

    for {name, read} <- [
          execute: &Selecto.execute(&1, timeout: 1_000),
          execute_with_metadata: &Selecto.execute_with_metadata(&1, timeout: 1_000),
          count: &Selecto.Executor.execute_count_with_metadata(&1, timeout: 1_000)
        ] do
      assert {:ok, _rows} = Selecto.execute(query)
      silence(relay)
      {milliseconds, result} = timed(fn -> read.(query) end)
      assert {:error, %Selecto.Error{type: :timeout_error, details: details}} = result
      assert details.timeout == 1_000
      assert milliseconds in 900..4_000, "#{name} took #{milliseconds} ms"
    end

    assert {:ok, {[[1]], _columns, _aliases}} = Selecto.execute(query)
  end

  test "halting a raw stream drops a silent connection before the next read", context do
    %{pool: pool, engine: engine, relay: relay} = context
    sql = "SELECT id FROM #{@table} WHERE tenant_id = 1 ORDER BY id"
    assert {:ok, stream, _} = Adapter.stream(pool, sql, [], max_rows: 1, queue_timeout: 2_000)
    silence(relay)
    assert [[1]] = Enum.take(stream, 1)
    assert {:ok, {[[1]], _, _}} = Selecto.execute(Selecto.select(engine, ["id"]), timeout: 1_000)
  end

  test "a stream's timeout covers what is sent before it opens", %{engine: engine, relay: relay} do
    query = Selecto.select(engine, ["id"])
    assert {:ok, _rows} = Selecto.execute(query)
    silence(relay)
    {milliseconds, result} = timed(fn -> Selecto.execute_stream(query, timeout: 1_000) end)
    assert {:error, %Selecto.Error{type: :timeout_error}} = result
    assert milliseconds in 900..4_000
  end

  test "a write's timeout covers the whole call", context do
    %{engine: engine, relay: relay, direct: direct} = context

    insert = fn id ->
      engine |> SelectoUpdato.new() |> SelectoUpdato.insert(%{id: id, name: "new"})
    end

    assert {:ok, _result} = SelectoUpdato.execute(insert.(3), engine, timeout: 5_000)
    silence(relay)

    {milliseconds, result} =
      timed(fn -> SelectoUpdato.execute(insert.(4), engine, timeout: 1_000) end)

    assert {:error, %Selecto.Error{type: :timeout_error}} = result
    assert milliseconds in 900..4_000

    batch = SelectoUpdato.multi() |> then(&%{&1 | operations: [{:one, insert.(5)}]})
    assert {:ok, _rows} = Selecto.execute(Selecto.select(engine, ["id"]))
    silence(relay)
    {milliseconds, result} = timed(fn -> SelectoUpdato.run(batch, engine, timeout: 1_000) end)
    assert {:error, %Selecto.Error{type: :timeout_error}} = result
    assert milliseconds in 900..4_000

    # The caller's own transaction holds the connection that falls silent.
    assert {:ok, _rows} = Selecto.execute(Selecto.select(engine, ["id"]))

    {milliseconds, result} =
      timed(fn ->
        Selecto.transaction(engine, fn inside ->
          silence(relay)
          SelectoUpdato.execute(insert.(6), inside, timeout: 1_000)
        end)
      end)

    assert {:error, %Selecto.Error{}} = result
    assert milliseconds in 900..8_000

    assert %{rows: [[1], [2], [3]]} = MyXQL.query!(direct, "SELECT id FROM #{@table} ORDER BY id")
  end

  defp timed(fun) do
    {microseconds, result} = :timer.tc(fun)
    {div(microseconds, 1_000), result}
  end

  # Passes bytes on until `silence/1`: the connections made before it then stay open and
  # say nothing more.
  defp relay(target_port) do
    socket = [:binary, packet: :raw, active: false, nodelay: true]
    silent = :atomics.new(1, [])
    opened = :atomics.new(1, [])
    {:ok, listener} = :gen_tcp.listen(0, [ip: {127, 0, 0, 1}] ++ socket)
    {:ok, port} = :inet.port(listener)

    acceptor =
      spawn_link(fn ->
        Stream.repeatedly(fn ->
          {:ok, client} = :gen_tcp.accept(listener)
          {:ok, server} = :gen_tcp.connect({127, 0, 0, 1}, target_port, socket)
          number = :atomics.add_get(opened, 1, 1)
          silent? = fn -> :atomics.get(silent, 1) >= number end

          for {from, to} <- [{client, server}, {server, client}],
              do: spawn(fn -> pass_on(from, to, silent?) end)
        end)
        |> Stream.run()
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
    %{port: port, silent: silent, opened: opened}
  end

  defp silence(relay), do: :atomics.put(relay.silent, 1, :atomics.get(relay.opened, 1))

  defp pass_on(from, to, silent?) do
    received = :gen_tcp.recv(from, 0)

    cond do
      silent?.() ->
        Process.sleep(:infinity)

      match?({:ok, _data}, received) and :gen_tcp.send(to, elem(received, 1)) == :ok ->
        pass_on(from, to, silent?)

      true ->
        :gen_tcp.close(to)
    end
  end
end
