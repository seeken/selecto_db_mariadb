ExUnit.start(exclude: [:requires_db])

defmodule InnoDBWait do
  import ExUnit.Assertions, only: [flunk: 1]

  # The peer has just one outstanding statement in this test's own database.
  def await_lock(tx, peer) do
    poll(tx, peer, System.monotonic_time(:millisecond) + 5_000)
  end

  defp poll(tx, peer, deadline) do
    sql = """
    SELECT 1 FROM information_schema.innodb_trx
    WHERE trx_mysql_thread_id = ? AND trx_state = 'LOCK WAIT'
    """

    case MyXQL.query!(tx, sql, [peer]).rows do
      [[1]] ->
        :ok

      [] ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: flunk("the peer never waited for the host row")

        # The server refreshes innodb_trx only if nobody has read it for 100 ms.
        Process.sleep(250)
        poll(tx, peer, deadline)
    end
  end
end
