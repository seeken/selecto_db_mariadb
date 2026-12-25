defmodule SelectoDBMariaDB.CommitOutcomeIntegrationTest do
  @moduledoc """
  What a write says when its COMMIT fails: that the outcome is unknown when no answer
  came, and the server's refusal when one did.

  Every test needs a MariaDB server. A TCP relay loses the connection or
  answers in the server's place.
  """
  use ExUnit.Case, async: false

  alias SelectoDBMariaDB.Adapter, as: Adapter

  @moduletag :requires_db
  @moduletag :mariadb
  @moduletag :capture_log

  @unknown "The connection was lost while the write was being saved. It may have been saved."

  defp opts(extra) do
    [
      hostname: System.fetch_env!("SELECTO_MARIADB_HOST"),
      port: String.to_integer(System.fetch_env!("SELECTO_MARIADB_PORT")),
      username:
        System.get_env("SELECTO_MARIADB_USERNAME") ||
          System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.get_env("SELECTO_MARIADB_PASSWORD", ""),
      database: System.get_env("SELECTO_MARIADB_DATABASE", "selecto_test"),
      pool_size: 1,
      backoff_min: 10
    ]
    |> Keyword.merge(extra)
  end

  defp open(extra \\ []) do
    {:ok, pool} = MyXQL.start_link(opts(extra))
    Process.unlink(pool)
    pool
  end

  setup do
    direct = open()

    for statement <- [
          "DROP TABLE IF EXISTS commit_orders",
          "CREATE TABLE commit_orders (id INT PRIMARY KEY, tenant_id INT NOT NULL, " <>
            "reference VARCHAR(40)) ENGINE=InnoDB"
        ],
        do: MyXQL.query!(direct, statement, [], query_type: :text)

    relay = relay()
    pool = open(hostname: "127.0.0.1", port: relay.port)

    on_exit(fn ->
      MyXQL.query!(direct, "DROP TABLE IF EXISTS commit_orders", [], query_type: :text)
      for pid <- [pool, direct], Process.alive?(pid), do: GenServer.stop(pid)
    end)

    %{direct: direct, relay: relay, pool: pool}
  end

  for form <- [:insert, :batch, :transaction] do
    describe "#{form} on a pool" do
      @describetag form: form

      test "that loses the answer to COMMIT is of unknown outcome, saved once", ctx do
        arm(ctx.relay, :lose_answer)
        assert_unknown(write(ctx.form, ctx.pool, 10))
        assert 10 in saved(ctx.direct)
        assert {:ok, _result} = write(:insert, ctx.pool, 20)
      end

      # 1180: an error during COMMIT. 1053: the server shuts down. 1317: a KILL.
      test "that has no definite answer to COMMIT is of unknown outcome", ctx do
        for code <- [1180, 1053, 1317] do
          arm(ctx.relay, {:error, code})
          assert_unknown(write(ctx.form, ctx.pool, 10))
          assert fired?(ctx.relay)
        end

        assert {:ok, _result} = write(:insert, ctx.pool, 20)
      end

      test "that loses the connection before COMMIT is an ordinary failure", ctx do
        arm(ctx.relay, :lose_before)
        assert {:error, error} = write(ctx.form, ctx.pool, 10)
        assert fired?(ctx.relay)
        refute error.code == :transaction_outcome_unknown
        assert saved(ctx.direct) == []
      end
    end
  end

  test "a refusal of COMMIT is the answer that the refusal of a statement is", ctx do
    for {code, reason} <- [
          {1213, :deadlock_detected},
          {1205, :lock_timeout},
          {1452, :foreign_key_violation}
        ],
        command <- ["COMMIT", "INSERT INTO"] do
      arm(ctx.relay, {:error, code}, command)
      assert {:error, error} = write(:insert, ctx.pool, 10)
      assert {code, command, error.type} == {code, command, :execution_failed}
      assert error.details.reason == reason
      assert saved(ctx.direct) == []
    end

    arm(ctx.relay, {:error, 1213})
    assert {:error, error} = write(:transaction, ctx.pool, 10)
    assert error.details.category == :deadlock_detected
    assert saved(ctx.direct) == []

    # The connection is as good as before.
    assert {:ok, _result} = write(:insert, ctx.pool, 10)
  end

  test "a connection that the host holds is not used again", ctx do
    arm(ctx.relay, {:error, 1180})

    DBConnection.run(ctx.pool, fn held ->
      assert_unknown(write(:insert, held, 10))
      assert {:error, _closed} = MyXQL.query(held, "SELECT 1", [], query_type: :text)
    end)
  end

  defp assert_unknown(result) do
    assert {:error, error} = result
    assert error.code == :transaction_outcome_unknown
    assert error.type == :transaction_outcome_unknown
    assert error.message == @unknown
    assert error.details == %{transaction_state: :unknown}
  end

  defp write(:insert, connection, id),
    do: connection |> engine() |> insert(id)

  defp write(:batch, connection, id) do
    SelectoUpdato.multi()
    |> SelectoUpdato.multi_insert(:first, domain(), order(id))
    |> SelectoUpdato.multi_insert(:second, domain(), order(id + 1))
    |> SelectoUpdato.run(engine(connection))
  end

  defp write(:transaction, connection, id),
    do: Selecto.transaction(engine(connection), &insert(&1, id))

  defp insert(engine, id) do
    engine
    |> Selecto.write()
    |> SelectoUpdato.insert(order(id))
    |> SelectoUpdato.execute()
  end

  defp order(id), do: %{id: id, reference: "new #{id}"}

  defp saved(direct) do
    direct
    |> MyXQL.query!("SELECT id FROM commit_orders ORDER BY id", [], query_type: :text)
    |> Map.fetch!(:rows)
    |> List.flatten()
  end

  defp engine(connection) do
    domain()
    |> Selecto.configure!(connection, adapter: Adapter)
    |> Selecto.with_tenant(7)
  end

  defp domain do
    columns = %{id: :integer, tenant_id: :integer, reference: :string}

    %{
      name: "Orders",
      source: %{
        source_table: "commit_orders",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: Map.keys(columns),
        columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      writes: %{
        operations: %{insert: %{enabled: true}},
        fields: Map.new(columns, fn {name, _} -> {name, %{insertable: true}} end),
        scope: %{tenant: %{required: true, field: :tenant_id}}
      }
    }
  end

  # The relay ------------------------------------------------------------------
  #
  # `arm/3` sets what happens to the next command that holds `text`:
  #
  #   * `:lose_answer`: the server carries it out, and its answer does not come back
  #   * `:lose_before`: the connection ends at the first INSERT, unsent
  #   * `{:error, code}`: the relay answers with that error, and nothing is sent

  @socket [:binary, packet: :raw, active: false, nodelay: true]

  defp relay do
    {:ok, armed} = Agent.start_link(fn -> nil end)
    {:ok, listener} = :gen_tcp.listen(0, [ip: {127, 0, 0, 1}] ++ @socket)
    {:ok, port} = :inet.port(listener)
    target = Keyword.fetch!(opts([]), :port)
    acceptor = spawn_link(fn -> accept(listener, target, armed) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
    %{port: port, armed: armed}
  end

  defp arm(relay, fault, text \\ "COMMIT")
  defp arm(relay, :lose_before, _text), do: arm(relay, :lose, "INSERT INTO")
  defp arm(relay, fault, text), do: Agent.update(relay.armed, fn _ -> {fault, text} end)

  defp fired?(relay), do: Agent.get(relay.armed, &is_nil/1)

  defp accept(listener, target, armed) do
    with {:ok, client} <- :gen_tcp.accept(listener) do
      {:ok, server} = :gen_tcp.connect({127, 0, 0, 1}, target, @socket)
      {:ok, lost} = Agent.start_link(fn -> false end)
      spawn(fn -> commands(client, server, armed, lost) end)
      spawn(fn -> answers(client, server, lost) end)
      accept(listener, target, armed)
    end
  end

  defp commands(client, server, armed, lost) do
    with {:ok, <<size::little-24, sequence>> = header} <- :gen_tcp.recv(client, 4),
         {:ok, body} <- :gen_tcp.recv(client, size),
         :ok <- command(take(armed, body), client, server, {header, sequence, body}, lost) do
      commands(client, server, armed, lost)
    else
      _closed -> close(client, server)
    end
  end

  defp take(armed, body) do
    Agent.get_and_update(armed, fn
      {fault, text} = waiting ->
        # READ COMMITTED is no COMMIT.
        if String.contains?(body, text) and not String.contains?(body, "READ COMMITTED"),
          do: {fault, nil},
          else: {nil, waiting}

      nil ->
        {nil, nil}
    end)
  end

  defp command(:lose, _client, _server, _packet, _lost), do: :lost

  defp command({:error, code}, client, _server, {_header, sequence, _body}, _lost) do
    error = <<0xFF, code::little-16, "#HY000", "secret text">>
    :gen_tcp.send(client, <<byte_size(error)::little-24, sequence + 1>> <> error)
  end

  defp command(fault, _client, server, {header, _sequence, body}, lost) do
    if fault == :lose_answer, do: Agent.update(lost, fn _ -> true end)
    :gen_tcp.send(server, header <> body)
  end

  # The server has carried out the command once it answers.
  defp answers(client, server, lost) do
    with {:ok, data} <- :gen_tcp.recv(server, 0),
         false <- Agent.get(lost, & &1),
         :ok <- :gen_tcp.send(client, data) do
      answers(client, server, lost)
    else
      _closed -> close(client, server)
    end
  end

  defp close(client, server) do
    :gen_tcp.close(client)
    :gen_tcp.close(server)
  end
end

defmodule SelectoDBMariaDB.CommitRefusalTest do
  # Needs no server.
  use ExUnit.Case, async: true

  alias SelectoDBMariaDB.Session

  test "commit_refused?/1 needs an answer of the server that says so" do
    server = &%MyXQL.Error{mysql: %{code: &1, name: nil}}

    for code <- [1213, 1205, 1452, 1062, 1290, 3101],
        do: assert(Session.commit_refused?(server.(code)))

    for code <- [1180, 1053, 1317, 2006, 2013, 9999],
        do: refute(Session.commit_refused?(server.(code)))

    refute Session.commit_refused?(%DBConnection.ConnectionError{message: "closed"})
    refute Session.commit_refused?(:timeout)
  end
end
