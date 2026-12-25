defmodule SelectoDBMariaDB.Session do
  @moduledoc false

  # Every read, stream and write first proves, on the very connection it then
  # uses, that the session can carry Selecto's semantics. One round trip per
  # call; nothing is cached per connection, since a host can change session
  # variables between calls.
  #
  # - time_zone is UTC ('UTC', '+00:00', 'Etc/UTC'), or SYSTEM while the
  #   server's system zone is UTC. MyXQL decodes TIMESTAMP values as UTC and
  #   has no client-side zone option, so any other session zone (and 'GMT',
  #   which is Europe/London's winter abbreviation, not UTC) would shift them;
  #   CURRENT_TIMESTAMP would also store local time into UTC columns.
  # - character_set_client, _connection and _results are utf8mb4, so text
  #   travels unchanged both ways.
  # - sql_mode has STRICT_TRANS_TABLES or STRICT_ALL_TABLES, so a value the
  #   column cannot hold is an error rather than a silently converted row.
  # - system_versioning_asof is DEFAULT. Set, every SELECT on a SYSTEM VERSIONED
  #   table reads the past while UPDATE and DELETE hit current rows: a scope, a
  #   lock or a post-image guard would prove a row that is no longer there.
  # - sql_select_limit has no limit, or a read and a write's capture and catalog
  #   reads would come back short with nothing to say so.
  # - div_precision_increment is the default, or an AVG changes.
  #
  # Its time limit for a statement is read last: one with a limit of its own (timed/3)
  # keeps to the stricter of the two (capped/2).
  #
  # Anything else is refused before the statement runs, with an error naming
  # only the failing setting.

  #
  # The check also returns the session's time_zone and sql_mode (and
  # autocommit), the settings literal and TIMESTAMP interpretation depend on.
  # Nothing is compared after a statement: a stored function or trigger that
  # SETs them mid-statement is the host's own code (planted code is outside
  # the threat model). TIMESTAMP scope comparisons stay zone-independent
  # (item 62a, `UNIX_TIMESTAMP(col)`).

  @query "SELECT @@session.time_zone, @@system_time_zone, " <>
           "@@session.character_set_client, @@session.character_set_connection, " <>
           "@@session.character_set_results, @@session.sql_mode, @@session.autocommit, " <>
           "@@session.system_versioning_asof, @@session.sql_select_limit, " <>
           "@@session.div_precision_increment, " <>
           "CAST(CEILING(@@session.max_statement_time * 1000) AS UNSIGNED)"

  @no_select_limit 18_446_744_073_709_551_615
  @div_precision 4
  # GROUP_CONCAT or JSON_ARRAYAGG cut a row; a result over max_allowed_packet came
  # back NULL; max_recursive_iterations cut a CTE.
  @cut_warnings [1260, 1301, 1931]
  # The server keeps this many conditions under the pin: more could hide a cut.
  @warning_cap 65_535

  @utc_zones ["UTC", "+00:00", "Etc/UTC"]

  # Selecto's transaction endings. completion_type belongs to the host: at 1
  # a bare COMMIT or ROLLBACK opens a new transaction and at 2 it closes the
  # connection, so every ending Selecto sends names both clauses, on every
  # path. MyXQL's own commit and rollback callbacks send the bare statement
  # and are not used for transactions Selecto owns.
  @commit "COMMIT AND NO CHAIN NO RELEASE"
  @rollback "ROLLBACK AND NO CHAIN NO RELEASE"
  @not_ended "Selecto could not end its transaction"

  # The server ends a statement that carries its own time limit. The client waits
  # this much longer, so only a server that does not answer costs the connection.
  @client_grace 1_000
  @default_timeout 15_000
  # MAX_EXECUTION_TIME takes no more.
  @longest_limit 4_294_967_295

  @lock_probe_relation "selecto_lock_probe_absent.selecto_lock_probe_absent"
  @visible_tables "SELECT TABLE_SCHEMA, TABLE_NAME FROM information_schema.TABLES " <>
                    "WHERE TABLE_TYPE = 'BASE TABLE' AND TABLE_SCHEMA NOT IN " <>
                    "('information_schema', 'performance_schema') LIMIT 20"

  # The errors that say a name is no table this session can reach: no such
  # table, database or default database, text that is no name, no privilege,
  # not locked. A read of such a name fails on its own. Nothing else says the
  # name is absent, a kill above all: a guard does not pass on its own failure.
  @absent [1146, 1049, 1046, 1064, 1142, 1100]

  @doc false
  def commit_statement, do: @commit

  @doc false
  def rollback_statement, do: @rollback

  @doc false
  # Run `fun` on one checked-out connection after the session check. `conn`
  # is a pool or connection pid, a registered name, or a checked-out
  # `DBConnection` (inside a transaction). The statement runs as written.
  def run(conn, fun, opts \\ []) do
    checkout(
      conn,
      fn checked_out ->
        with {:ok, before} <- state(checked_out, opts) do
          work(fun, checked_out, before)
        end
      end,
      opts
    )
  end

  @doc false
  # A catalog read Selecto issues for itself. At autocommit=0 it can open a
  # transaction on an idle connection; that snapshot is Selecto's, so it ends
  # here and the read that follows finds the connection as the host left it.
  def catalog(conn, fun, opts \\ []) do
    checkout(
      conn,
      fn checked_out ->
        with {:ok, before} <- state(checked_out, opts) do
          if DBConnection.status(checked_out) == :idle do
            ended(checked_out, fn -> work(fun, checked_out, before) end, opts)
          else
            work(fun, checked_out, before)
          end
        end
      end,
      opts
    )
  end

  @doc false
  # A Selecto read of `query` (R55): see guarded_read/5.
  def read(conn, query, fun, opts \\ []) do
    checkout(
      conn,
      fn checked_out ->
        if host_text?(opts) do
          with {:ok, before} <- host_state(checked_out, opts) do
            guarded_read(
              checked_out,
              query,
              before,
              fn -> work(fun, checked_out, before) end,
              opts
            )
          end
        else
          with {:ok, before} <- state(checked_out, opts) do
            guarded_read(
              checked_out,
              query,
              before,
              fn -> work(fun, checked_out, before) end,
              opts
            )
          end
        end
      end,
      opts
    )
  end

  # A statement that takes a time limit gets the session's too (capped/2).
  defp work(fun, checked_out, before) when is_function(fun, 2), do: fun.(checked_out, before)
  defp work(fun, checked_out, _before), do: fun.(checked_out)

  @doc false
  # Text wholly the host's: no compile stamped it, and no compile carried it as a
  # fragment. It runs in the host's session (R71), under no time_zone or sql_mode
  # refusal; only the encoding check stays. A statement Selecto built that
  # carries a host fragment keeps every check.
  def host_text?(opts),
    do:
      Keyword.get(opts, :selecto_generated) != true and
        Keyword.get(opts, :selecto_raw_sql) != true

  @doc false
  # How a Selecto read runs on a checked-out connection.
  #
  # Inside a host transaction the read runs as written: no savepoint, no
  # anchor, no read-only mode (R66). A writing view reached that way is the
  # host's to undo. autocommit=0 is a host transaction from its first statement,
  # so a read there runs as written too: it opens what the host's own SELECT
  # would, and its snapshot and locks stay until the host ends them.
  #
  # On an idle connection, the read is its own START TRANSACTION READ ONLY,
  # ended by ROLLBACK AND NO CHAIN NO RELEASE, so a writing view reached by
  # the read refuses and nothing survives it. Read-only state lives only in
  # that transaction: there is no session setting to restore, and a failed
  # read cannot leave one behind. A row-locking read cannot be READ ONLY; it
  # gets a plain transaction with the same ending.
  #
  # START TRANSACTION releases LOCK TABLES and FLUSH TABLES t WITH READ LOCK,
  # so a read first asks whether the session holds them (host_locks/3). With
  # such locks the read runs as written and keeps them: the owned transaction
  # is not available there, and a writing view at autocommit=1 commits as it
  # would for the host's own SELECT. A global FLUSH TABLES WITH READ LOCK does
  # not show in the probe and survives START TRANSACTION.
  def guarded_read(conn, query, %{autocommit: autocommit}, work, opts \\ []) do
    hand_built? = host_text?(opts)

    # The text as the caller gave it: a statement prefix is not the host's.
    {text, params} = Keyword.get(opts, :selecto_statement, {IO.iodata_to_binary(query), []})

    with :ok <- if(hand_built?, do: hand_built_read(text), else: :ok) do
      as_written = fn ->
        with :ok <- if(hand_built?, do: no_write(conn, text, params, opts), else: :ok) do
          work.()
        end
      end

      if DBConnection.status(conn) == :idle and autocommit not in [0, "0"] do
        case host_locks(conn, relations(query), opts) do
          :none ->
            with {:ok, start} <- read_start(conn, query, {text, params}, hand_built?, opts) do
              case transact(conn, start, fn -> {:rollback, work.()} end, opts) do
                {:error, %MyXQL.Error{} = error} -> {:error, sanitize(error)}
                {:error, %DBConnection.ConnectionError{} = error} -> {:error, sanitize(error)}
                other -> other
              end
            end

          held when held in [:held, :unsettled] ->
            ended(conn, as_written, opts)

          {:error, reason} ->
            settle(conn, {:error, sanitize(reason)}, opts)
        end
      else
        as_written.()
      end
    end
  end

  @reads ~w(SELECT WITH VALUES TABLE SHOW EXPLAIN DESCRIBE DESC ANALYZE)

  # Hand-built text runs as written (R68), so its first word, past comments and
  # opening parentheses, must say it reads: COMMIT there would end the read's
  # transaction, or the host's. An executable comment is no comment.
  defp hand_built_read(text) do
    rest = past_comments(text)
    word = first_word(rest)

    cond do
      word == nil or String.upcase(word) not in @reads ->
        hand_built_refusal(:hand_built_not_a_read, "must be a read")

      String.upcase(word) == "ANALYZE" and not analyzes_select?(rest) ->
        hand_built_refusal(:hand_built_not_a_read, "must be a read")

      true ->
        :ok
    end
  end

  defp analyzes_select?(text),
    do: Regex.match?(~r/\AANALYZE\s+(?:FORMAT\s*=\s*\w+\s+)?\(*\s*SELECT\b/i, text)

  # Chooses the transaction, nothing more: READ ONLY refuses a locking read, so one
  # gets a plain transaction, ended by ROLLBACK as the driver's autocommit read
  # would end. Words split by comments are still the words: an executable
  # comment's text runs, and any other comment is whitespace. A string that says
  # FOR UPDATE gets the plain transaction too, and loses nothing by it.
  defp row_lock?(text) do
    bare =
      text
      |> then(&Regex.replace(~r/\/\*(?:M?!\d*)(.*?)\*\//s, &1, " \\1 "))
      |> then(&Regex.replace(~r/\/\*.*?\*\//s, &1, " "))

    Regex.match?(~r/\bFOR\s+(?:UPDATE|SHARE)\b|\bLOCK\s+IN\s+SHARE\s+MODE\b/i, bare)
  end

  defp past_comments(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r, ?\f, ?\v, ?(],
    do: past_comments(rest)

  defp past_comments(<<"/*!", _::binary>>), do: ""
  defp past_comments(<<"/*M!", _::binary>>), do: ""

  defp past_comments(<<"/*", rest::binary>>) do
    case :binary.split(rest, "*/") do
      [_comment, tail] -> past_comments(tail)
      [_never_closed] -> ""
    end
  end

  defp past_comments(<<"#", rest::binary>>), do: past_line(rest)

  defp past_comments(<<"--", c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r, ?\f, ?\v],
    do: if(c == ?\n, do: past_comments(rest), else: past_line(rest))

  defp past_comments(text), do: text

  defp past_line(rest) do
    case :binary.split(rest, "\n") do
      [_line, tail] -> past_comments(tail)
      [_no_end] -> ""
    end
  end

  defp first_word(text) do
    case Regex.run(~r/\A[A-Za-z]+(?![A-Za-z0-9_$])/, past_comments(text)) do
      [word] -> word
      nil -> nil
    end
  end

  # Where a read runs as written nothing stops a write. This stops honest
  # mistakes, not evasion (R73), and the first word does that here: MariaDB cannot
  # parse WITH ... UPDATE, and ANALYZE only reaches a SELECT past hand_built_read/1.
  # No EXPLAIN: it evaluates a table-less CTE, running the read's functions twice.
  defp no_write(_conn, _text, _params, _opts), do: :ok

  defp hand_built_refusal(reason, message) do
    {:error,
     %Selecto.Error{
       type: :query_enforcement,
       message: "MariaDB refuses hand-built SQL on a read path: it " <> message,
       details: %{code: :query_rule_not_evaluable, reason: reason, adapter: :mariadb}
     }}
  end

  # READ ONLY also refuses EXPLAIN UPDATE, which writes nothing.
  defp plans?(text),
    do: (text |> first_word() |> to_string() |> String.upcase()) in ~w(EXPLAIN DESC DESCRIBE)

  # A plain transaction stops no write, so hand-built text gets the check a read
  # that runs as written gets; the ROLLBACK then ends whatever a function did.
  defp read_start(conn, _query, {text, params}, true, opts) do
    if row_lock?(text) or plans?(text) do
      with :ok <- no_write(conn, text, params, opts), do: {:ok, "START TRANSACTION"}
    else
      {:ok, "START TRANSACTION READ ONLY"}
    end
  end

  defp read_start(_conn, query, _statement, false, _opts) do
    if Regex.match?(~r/\bFOR\s+(?:UPDATE|SHARE)\b/i, IO.iodata_to_binary(query)),
      do: {:ok, "START TRANSACTION"},
      else: {:ok, "START TRANSACTION READ ONLY"}
  end

  @doc false
  # Whether this session holds LOCK TABLES or FLUSH TABLES t WITH READ LOCK:
  # `:held`, `:none`, `:unsettled` when no probe could tell, or the error that
  # ended the probe. Under such locks a table not locked under this alias answers
  # 1100, and a name that exists nowhere does too: otherwise it answers 1146. The
  # probe is prepared and never executed: MariaDB evaluates a DETERMINISTIC
  # function of a view at optimisation, so running SELECT 1 FROM view WHERE FALSE
  # would commit that function's writes.
  #
  # No default database (1046) and table-only grants (1142) say nothing about
  # locks. Then a table this role can see answers: LOCK TABLES needs SELECT on
  # what it locks, so with none to see, there are none.
  def host_locks(conn, relations, opts \\ []) do
    case probe_names(conn, relations ++ [@lock_probe_relation], opts) do
      :unsettled -> probe_visible(conn, opts)
      settled -> settled
    end
  end

  defp probe_names(conn, names, opts) do
    Enum.reduce_while(names, :unsettled, fn relation, _ ->
      case lock_probe(conn, relation, opts) do
        :continue -> {:cont, :unsettled}
        settled -> {:halt, settled}
      end
    end)
  end

  defp lock_probe(conn, relation, opts) do
    statement = "SELECT 1 FROM #{relation} AS selecto_lock_probe WHERE FALSE"

    driver_opts = Keyword.take(opts, [:timeout])

    case driver(conn, fn -> MyXQL.prepare(conn, "", statement, driver_opts) end) do
      {:ok, query} ->
        _ = driver(conn, fn -> MyXQL.close(conn, query, driver_opts) end)
        :none

      {:error, %MyXQL.Error{mysql: %{code: 1100}}} ->
        :held

      {:error, %MyXQL.Error{mysql: %{code: code}}} when code in [1146, 1049] ->
        if relation == @lock_probe_relation, do: :none, else: :continue

      {:error, %MyXQL.Error{mysql: %{code: code}}} when code in @absent ->
        :continue

      {:error, _} = error ->
        error
    end
  end

  defp probe_visible(conn, opts) do
    driver_opts = Keyword.take(opts, [:timeout])

    case driver(conn, fn -> MyXQL.query(conn, @visible_tables, [], driver_opts) end) do
      {:ok, %MyXQL.Result{rows: []}} ->
        :none

      {:ok, %MyXQL.Result{rows: rows}} ->
        rows
        |> Enum.map(fn [schema, table] -> quoted_name(schema) <> "." <> quoted_name(table) end)
        |> then(&probe_names(conn, &1, opts))

      {:error, _} ->
        :unsettled
    end
  end

  defp quoted_name(name), do: "`" <> String.replace(to_string(name), "`", "``") <> "`"

  @doc false
  # One transaction Selecto owns on an idle checked-out connection. `work`
  # returns `{:commit, value}` or `{:rollback, value}`; whatever happens, the
  # connection leaves here idle or closes (settle/3).
  def transact(conn, start, work, opts \\ []) do
    case start(conn, List.wrap(start), opts) do
      {:ok, _} ->
        case attempt(work) do
          {:commit, value} ->
            case text(conn, @commit, opts) do
              {:ok, _} -> value
              {:error, reason} -> settle(conn, {:error, commit_error(conn, reason, opts)}, opts)
            end

          {:rollback, value} ->
            settle(conn, value, opts)

          {:selecto_session_raise, _, _, _} = raised ->
            settle(conn, raised, opts)
        end

      {:error, _} = error ->
        settle(conn, error, opts)
    end
  end

  defp start(conn, statements, opts) do
    Enum.reduce_while(statements, {:ok, nil}, fn statement, _started ->
      case text(conn, statement, opts) do
        {:ok, _} = ok -> {:cont, ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # The server's refusal of a COMMIT as it is; the caller rolls back. Without a definite
  # answer the write may have been saved: the connection closes, and nothing repeats it.
  # The transaction of a read (`selecto_read_transaction`) had nothing to save.
  defp commit_error(conn, reason, opts) do
    cond do
      opts[:selecto_read_transaction] == true ->
        reason

      commit_refused?(reason) ->
        reason

      true ->
        close_held(conn, "COMMIT got no answer")
        Selecto.Error.transaction_outcome_unknown()
    end
  end

  # Server errors after which the server has rolled the transaction back: constraints, a
  # changed row, a deadlock or lock timeout, a server that became read-only, and a refusal
  # by group replication. Any other, such as 1180 or a shutdown, does not say whether the
  # write was saved.
  @refused_commit_codes [1020, 1062, 1205, 1213, 1290, 1451, 1452, 1836, 3101]

  @doc false
  def commit_refused?(%MyXQL.Error{mysql: %{code: code}}) when is_integer(code),
    do: code in @refused_commit_codes

  def commit_refused?(_reason), do: false

  # `work` as written, then the end of whatever transaction it opened on a
  # connection that was idle: only a snapshot of Selecto's own read can be in
  # it. ROLLBACK keeps table locks.
  defp ended(conn, work, opts), do: settle(conn, attempt(work), opts)

  defp attempt(work) do
    work.()
  catch
    kind, reason -> {:selecto_session_raise, kind, reason, __STACKTRACE__}
  end

  @doc false
  # Returns `value` once the connection is idle. A rollback that fails (a kill
  # lands on it: MariaDB fails it with 1317, the transaction still open) is not
  # retried: the connection closes, since a connection that may still hold
  # Selecto's transaction must not be reused. Nothing else runs in between:
  # Selecto never sets autocommit, so no later statement can commit what the
  # rollback did not undo. `value` is the original result in every
  # case. The read-only state a read carries lives in the transaction this
  # ends: START TRANSACTION READ ONLY rather than one-shot SET TRANSACTION,
  # which survives a failed read and a table-less SELECT.
  def settle(conn, value, opts \\ []) do
    if idle?(conn, opts), do: value, else: {:selecto_session_close, value}
  end

  defp idle?(conn, opts) do
    case DBConnection.status(conn) do
      :transaction ->
        case text(conn, @rollback, opts) do
          {:ok, _} -> DBConnection.status(conn) != :transaction
          {:error, %MyXQL.Error{}} -> false
          {:error, _} -> DBConnection.status(conn) != :transaction
        end

      _idle_or_gone ->
        true
    end
  end

  @doc false
  # The undo of a savepoint that could not be returned to, inside a transaction
  # Selecto did not begin on this call. Under a DBConnection transaction no
  # statement is sent: the holder's own ending rolls back. On a transaction
  # Selecto owns, the owner's ending does. Any other transaction is the host's
  # and Selecto never ends it (R72): the connection closes, so the holder's next
  # statement fails, and no COMMIT can report what this write left behind.
  def fail_transaction(%DBConnection{conn_mode: :transaction, conn_ref: ref} = conn) do
    if Process.get({__MODULE__, :owned, ref}) do
      Process.put({__MODULE__, :owned, ref}, :failed)
    else
      _ = DBConnection.transaction(conn, &DBConnection.rollback(&1, :write_rolled_back))
    end

    :ok
  end

  def fail_transaction(conn), do: close_held(conn, @not_ended)

  @doc false
  # `fun` gets a connection DBConnection treats as inside a transaction, so
  # DBConnection.rollback/2 and nested transaction/3 calls keep working
  # against a transaction whose ending Selecto sends.
  def owned_transaction(%DBConnection{conn_ref: ref} = conn, fun, opts \\ []) do
    tx = %{conn | conn_mode: :transaction}
    key = {__MODULE__, :owned, ref}
    Process.put(key, :open)

    try do
      transact(
        conn,
        "START TRANSACTION",
        fn ->
          result =
            try do
              fun.(tx)
            catch
              :throw, {DBConnection, ^ref, reason} -> {:error, reason}
            end

          case {Process.get(key), result} do
            # An explicit rollback reason must survive a previously failed scope.
            {_, {:error, _} = error} -> {:rollback, error}
            {:failed, _} -> {:rollback, {:error, :rollback}}
            {_, {:ok, _} = ok} -> {:commit, ok}
            {_, other} -> {:commit, {:ok, other}}
          end
        end,
        opts
      )
    after
      Process.delete(key)
    end
  end

  @doc false
  def owned?(%DBConnection{conn_ref: ref}), do: Process.get({__MODULE__, :owned, ref}) != nil

  @doc false
  # The options of one adapter call, with the moment its statements must end
  # (`selecto_deadline`) and the moment the client gives up (`selecto_cut_at`).
  # `limited?` says whether the statement will carry a limit of the server's. On a
  # pool the driver's 15 seconds apply when the caller asked for nothing else. A
  # connection the caller holds has the limit of its own checkout then.
  def timed(conn, opts, limited?) do
    held? = is_struct(conn, DBConnection)

    timeout =
      case Keyword.get(opts, :timeout) do
        nil when not held? ->
          @default_timeout

        timeout when is_integer(timeout) ->
          if opts[:selecto_default_timeout] == true and not held?,
            do: min(timeout, @default_timeout),
            else: timeout

        _none ->
          nil
      end

    if timeout do
      deadline = now() + max(timeout, 0)
      grace = if limited?, do: @client_grace, else: 0

      Keyword.merge(opts,
        timeout: timeout,
        selecto_deadline: deadline,
        selecto_cut_at: deadline + grace
      )
    else
      opts
    end
  end

  @doc false
  # The server's limit for a statement sent now, in milliseconds, or nil.
  def time_left(opts) do
    case Keyword.get(opts, :selecto_deadline) do
      nil -> nil
      deadline -> (deadline - now()) |> max(1) |> min(opts[:selecto_longest] || @longest_limit)
    end
  end

  @doc false
  # A read of host SQL has no ROLLBACK to say, after a stop by its consumer, that the
  # server still answers: closing a cursor has no reply, and its last rows may have come
  # long ago. So the connection is asked once, and closes if nothing comes back. A cursor
  # read to its end was answered just now.
  def raw_cursor(conn, cursor, timeout) do
    cursor.()
  catch
    :throw, stopped ->
      ask = fn -> MyXQL.query(conn, "SELECT 1", [], query_type: :text) end
      _ = cut_off(conn, ask, min(timeout, @client_grace))
      :erlang.raise(:throw, stopped, __STACKTRACE__)
  end

  @doc false
  # The options of a stream's statement, sent now. Only a public read has a limit.
  def timed_stream(conn, opts, session) do
    opts = if opts[:selecto_public_read] == true, do: timed(conn, opts, true), else: opts
    capped(opts, session)
  end

  @doc false
  # The limit of a statement stands in for that of the session, so a stricter one of the
  # session has to be in it.
  def capped(opts, %{time_limit: limit}) when is_integer(limit) and limit > 0,
    do: Keyword.put(opts, :selecto_longest, min(limit, @longest_limit))

  def capped(opts, _session), do: opts

  @doc false
  # DBConnection ignores a per-call timeout on a connection the caller holds, so
  # driver/3 enforces the call's own there. The nearest of nested limits stands.
  def within_deadline(%DBConnection{conn_ref: ref}, opts, fun) do
    key = {__MODULE__, :cut_at, ref}
    outer = Process.get(key)

    case cut_at(opts) do
      nil ->
        fun.()

      cut_at ->
        Process.put(key, min(outer || cut_at, cut_at))

        try do
          fun.()
        after
          if outer, do: Process.put(key, outer), else: Process.delete(key)
        end
    end
  end

  defp cut_at(opts) do
    case {Keyword.get(opts, :selecto_cut_at), Keyword.get(opts, :timeout)} do
      {nil, timeout} when is_integer(timeout) -> now() + max(timeout, 0)
      {cut_at, _timeout} -> cut_at
    end
  end

  @doc false
  # One driver call on `conn`. Under within_deadline/3 it runs in a process of its
  # own, which is killed when the time is up. Its reply would then be read as the
  # next statement's, so the connection closes, and the holder's transaction with
  # it. `least` is what an ending gets even when no time is left: a statement that
  # finished in time does not cost the connection.
  def driver(conn, fun, least \\ 0)

  def driver(%DBConnection{conn_ref: ref} = conn, fun, least) do
    case Process.get({__MODULE__, :cut_at, ref}) do
      nil -> fun.()
      cut_at -> cut_off(conn, fun, max(cut_at - now(), least))
    end
  end

  # A pool, on which the driver enforces its own timeout.
  def driver(_pool, fun, _least), do: fun.()

  defp cut_off(conn, fun, timeout) do
    caller = self()
    reply = make_ref()
    callers = [caller | Process.get(:"$callers", [])]

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        send(caller, {reply, attempt(fun)})
      end)

    receive do
      {^reply, result} ->
        Process.demonitor(monitor, [:flush])
        finish(result)

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        cut(conn, "statement ended without a reply")
    after
      timeout ->
        Process.exit(pid, :kill)

        # Nothing may still be using the connection when it closes.
        receive do
          {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
        end

        receive do
          {^reply, _late} -> :ok
        after
          0 -> :ok
        end

        cut(conn, "statement exceeded its timeout")
    end
  end

  defp cut(conn, message) do
    close_held(conn, message)
    {:error, DBConnection.ConnectionError.exception(message)}
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc false
  # One connection for `fun`, without DBConnection.run/3's status comparison:
  # that closes a connection whose status changed, and the first InnoDB access
  # at autocommit=0 changes it, taking the host's connection, its locks and
  # its variables. Leaving the callback by throw is the public way past the
  # comparison.
  #
  # The comparison is what closes a connection `fun` could not return to idle
  # (settle/3): returning normally lets it run, and the original result
  # comes back after it.
  def checkout(conn, fun, opts \\ [])

  # A connection the caller holds: it cannot go on holding what could not be
  # undone, so it closes under the caller, whose next statement says so.
  def checkout(%DBConnection{} = conn, fun, opts) do
    case within_deadline(conn, opts, fn -> fun.(conn) end) do
      {:selecto_session_close, value} ->
        close_held(conn, @not_ended)
        finish(value)

      value ->
        finish(value)
    end
  end

  def checkout(conn, fun, opts) do
    ref = make_ref()

    try do
      DBConnection.run(
        conn,
        fn checked_out ->
          case fun.(checked_out) do
            {:selecto_session_close, value} ->
              Process.put(ref, {:closed, value})
              :closed

            value ->
              throw({ref, value})
          end
        end,
        checkout_opts(opts)
      )
    catch
      :throw, {^ref, value} ->
        finish(value)

      :error, %DBConnection.ConnectionError{} = error ->
        case Process.get(ref) do
          {:closed, value} -> finish(value)
          nil -> reraise(error, __STACKTRACE__)
        end
    else
      :closed -> finish(elem(Process.get(ref), 1))
    after
      Process.delete(ref)
    end
  end

  defp checkout_opts(opts) do
    taken = Keyword.take(opts, [:timeout, :queue_timeout, :queue_target, :queue_interval])

    case Keyword.get(opts, :selecto_cut_at) do
      nil -> taken
      cut_at -> Keyword.put(taken, :timeout, max(cut_at - now(), 0))
    end
  end

  defp close_held(%DBConnection{pool_ref: pool_ref}, message) do
    _ = DBConnection.Holder.disconnect(pool_ref, DBConnection.ConnectionError.exception(message))
    :ok
  end

  defp finish({:selecto_session_raise, kind, reason, stack}),
    do: :erlang.raise(kind, reason, stack)

  defp finish(value), do: value

  defp text(conn, statement, opts) do
    opts = [query_type: :text] ++ Keyword.take(opts, [:timeout])
    driver(conn, fn -> MyXQL.query(conn, statement, [], opts) end, @client_grace)
  end

  defp sanitize(reason), do: SelectoDBMariaDB.Adapter.sanitize_error(reason)

  @doc false
  def verify(conn, opts \\ []) do
    case state(conn, opts) do
      {:ok, _state} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc false
  # What text wholly the host's reads first (R71): only the encoding decides.
  def host_state(conn, opts \\ []) do
    case state_row(conn, opts) do
      {:ok, [time_zone, _, client, connection, results, sql_mode, autocommit, _, _, _, limit]} ->
        if Enum.all?([client, connection, results], &(&1 == "utf8mb4")),
          do: {:ok, read_state(time_zone, sql_mode, autocommit, limit)},
          else: refuse(:character_set)

      {:ok, _unreadable} ->
        refuse(:session)

      {:error, _} = error ->
        error
    end
  end

  @doc false
  # The checked session state: `%{time_zone, sql_mode, autocommit, time_limit}`, the last
  # in milliseconds, 0 for none.
  def state(conn, opts \\ []) do
    case state_row(conn, opts) do
      {:ok, [time_zone, _, _, _, _, sql_mode, autocommit | settings] = row} ->
        {limit, settings} = List.pop_at(settings, -1)

        with :ok <- check(Enum.take(row, 6)),
             :ok <- read_settings(settings) do
          {:ok, read_state(time_zone, sql_mode, autocommit, limit)}
        end

      {:ok, _unreadable} ->
        refuse(:session)

      {:error, _} = error ->
        error
    end
  end

  defp read_state(time_zone, sql_mode, autocommit, time_limit),
    do: %{
      time_zone: time_zone,
      sql_mode: sql_mode,
      autocommit: autocommit,
      time_limit: time_limit
    }

  defp state_row(conn, opts) do
    opts = [query_type: :text] ++ Keyword.take(opts, [:timeout])

    case driver(conn, fn ->
           MyXQL.query(conn, SelectoDBMariaDB.Adapter.statement(@query), [], opts)
         end) do
      {:ok, %MyXQL.Result{rows: [row]}} -> {:ok, row}
      {:ok, _result} -> {:ok, nil}
      {:error, reason} -> {:error, sanitize(reason)}
    end
  end

  @doc false
  def relations(query) do
    ~r/\b(?:from|join)\s*(?:\(\s*)*((?:`(?:[^`]|``)+`|[A-Za-z_][A-Za-z0-9_$]*)(?:\s*\.\s*(?:`(?:[^`]|``)+`|[A-Za-z_][A-Za-z0-9_$]*))?)/i
    |> Regex.scan(IO.iodata_to_binary(query), capture: :all_but_first)
    |> Enum.map(fn [relation] -> String.replace(relation, ~r/\s+/, "") end)
    |> Enum.uniq()
  end

  @doc false
  # The decision on one row of the session query; pure, for unit tests.
  def check([time_zone, system_time_zone, client, connection, results, sql_mode]) do
    cond do
      not utc?(time_zone, system_time_zone) -> refuse(:time_zone)
      not Enum.all?([client, connection, results], &(&1 == "utf8mb4")) -> refuse(:character_set)
      not strict?(sql_mode) -> refuse(:sql_mode)
      true -> :ok
    end
  end

  def check(_row), do: refuse(:session)

  @doc false
  # The settings that change what a statement Selecto built reads (R74).
  def read_settings(["DEFAULT", @no_select_limit, @div_precision]), do: :ok
  def read_settings([asof, _, _]) when asof != "DEFAULT", do: refuse(:system_versioning_asof)
  def read_settings([_, limit, _]) when limit != @no_select_limit, do: refuse(:sql_select_limit)
  def read_settings(_settings), do: refuse(:div_precision_increment)

  @doc false
  # Right after a statement Selecto built, while its warnings stand: the server
  # says a result was cut only there (R74). Past the pin on max_error_count, fewer
  # shown than counted cannot say it was not. Text wholly the host's reads what the
  # host's session gives.
  def not_cut(conn, warnings, opts \\ [])
  def not_cut(_conn, warnings, _opts) when warnings in [0, nil], do: :ok

  def not_cut(conn, warnings, opts) do
    if Selecto.Executor.selecto_read?(opts) and not host_text?(opts) do
      driver_opts = [query_type: :text] ++ Keyword.take(opts, [:timeout])

      case driver(conn, fn -> MyXQL.query(conn, "SHOW WARNINGS", [], driver_opts) end) do
        {:ok, %MyXQL.Result{rows: rows}} ->
          if warnings >= @warning_cap or length(rows) < warnings or
               Enum.any?(rows, &(Enum.at(&1, 1) in @cut_warnings)),
             do: cut_result(),
             else: :ok

        {:error, reason} ->
          {:error, sanitize(reason)}
      end
    else
      :ok
    end
  end

  defp cut_result,
    do:
      {:error,
       %Selecto.Error{
         type: :query_enforcement,
         message: "MariaDB cut this result, so it is not returned",
         details: %{code: :query_rule_not_evaluable, reason: :result_cut, adapter: :mariadb}
       }}

  defp utc?(zone, _system) when zone in @utc_zones, do: true
  defp utc?("SYSTEM", system) when system in @utc_zones, do: true
  defp utc?(_zone, _system), do: false

  defp strict?(sql_mode) when is_binary(sql_mode) do
    modes = String.split(sql_mode, ",")
    "STRICT_TRANS_TABLES" in modes or "STRICT_ALL_TABLES" in modes
  end

  defp strict?(_sql_mode), do: false

  defp refuse(setting) do
    {:error,
     Selecto.Error.connection_error("MariaDB session settings are not safe for Selecto", %{
       adapter: :mariadb,
       category: :invalid_session,
       setting: setting
     })}
  end
end
