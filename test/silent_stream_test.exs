defmodule SelectoDBMariaDB.Adapter.SilentStreamTest do
  use ExUnit.Case, async: true
  alias SelectoDBMariaDB.Adapter, as: Adapter

  # Closing a cursor gets no reply, so a server that went silent shows only at the next
  # statement.
  defmodule Connection do
    def connect(opts) do
      state = %{owner: opts[:owner], id: make_ref(), silent: false, drop: opts[:drop]}
      send(state.owner, {:connected, state.id})
      {:ok, state}
    end

    def checkout(state), do: {:ok, state}
    def ping(state), do: {:ok, state}
    def handle_status(_, state), do: {:idle, state}

    def disconnect(_, state) do
      send(state.owner, {:closed, state.id})
      :ok
    end

    def handle_execute(_, _, _, %{silent: true}) do
      Process.sleep(:infinity)
    end

    def handle_execute(%{statement: "SELECT 1"} = query, _, _, state) do
      send(state.owner, {:answered, state.id})
      {:ok, query, %MyXQL.Result{rows: [[1]]}, state}
    end

    def handle_execute(query, _, _, state) do
      row = [
        "UTC",
        "UTC",
        "utf8mb4",
        "utf8mb4",
        "utf8mb4",
        "STRICT_TRANS_TABLES",
        1,
        "DEFAULT",
        18_446_744_073_709_551_615,
        4,
        0
      ]

      {:ok, query, %MyXQL.Result{rows: [row]}, state}
    end

    def handle_prepare(query, _, state), do: {:ok, %{query | ref: make_ref()}, state}
    def handle_declare(query, _, _, state), do: {:ok, query, :cursor, state}

    def handle_fetch(_, _, _, state),
      do: {:halt, %MyXQL.Result{columns: ["id"], rows: [[1]]}, state}

    def handle_deallocate(_, _, _, state), do: {:ok, nil, %{state | silent: state.drop}}
  end

  defp pool(drop) do
    options = [owner: self(), drop: drop, pool_size: 1, backoff_min: 1]
    pool = start_supervised!(DBConnection.child_spec(Connection, options))
    assert_receive {:connected, first}, 1000
    {pool, first}
  end

  defp stream(pool) do
    options = [queue_timeout: 1500, stream_timeout: 3000]
    assert {:ok, stream, ["id"]} = Adapter.stream(pool, "SELECT 1 AS id", [], options)
    stream
  end

  test "a raw stream stopped early closes a connection that does not answer" do
    {pool, first} = pool(true)
    assert Enum.take(stream(pool), 1) == [[1]]
    assert_receive {:closed, ^first}, 2000
    assert_receive {:connected, _second}, 1000
    assert {:ok, _} = MyXQL.query(pool, "SELECT 1", [], query_type: :text, timeout: 500)
  end

  test "a raw stream stopped early keeps a connection that answers" do
    {pool, first} = pool(false)
    assert Enum.take(stream(pool), 1) == [[1]]
    assert_receive {:answered, ^first}
    refute_received {:closed, ^first}
  end

  test "a raw stream read to its end asks nothing more" do
    {pool, first} = pool(false)
    assert Enum.to_list(stream(pool)) == [[1]]
    refute_received {:answered, ^first}
    refute_received {:closed, ^first}
  end
end
