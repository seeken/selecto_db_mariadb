defmodule SelectoDBMariaDB.ReferenceCheck do
  @moduledoc false

  # The checks of `metadata.reference_conditions` (Selecto.Write.ReferenceConditions).
  # MariaDB has no RETURNING for an UPDATE: its rows are locked and their primary keys read
  # before it, and after it they are read again by these keys with the checks, in the
  # write's own transaction. A row that fails rolls the whole write back. The rows that
  # the checks find are locked too, so the answer is the committed one and still holds
  # when the write commits.
  #
  # A new row is read again by its primary key: the assigned values, or the statement's
  # own AUTO_INCREMENT value. A key that the database makes in another way does not say
  # which row it is, and a BEFORE INSERT trigger may have changed it. An upsert
  # (SelectoDBMariaDB.Upsert) is checked by its conflict target when it has updated the row
  # that it found, and as an insert when it has inserted one. A table without a primary
  # key, and an UPDATE that writes other rows than the locked ones, are refused: nothing
  # says which rows to read.

  alias SelectoDBMariaDB.WriteCompiler
  alias Selecto.Write.{Command, Error, ReferenceConditions, ReferenceGuards}

  @lock " LOCK IN SHARE MODE"
  @chunk 500

  @kinds [
    insert: :stored,
    insert: :parent,
    insert: :child,
    insert: :tenant,
    insert: :hidden,
    update: :stored,
    update: :parent,
    update: :child,
    update: :tenant,
    update: :hidden,
    upsert: :stored,
    upsert: :parent,
    upsert: :child,
    upsert: :tenant,
    upsert: :hidden,
    upsert: :conflict
  ]

  @doc "The checks that this module makes. The core refuses a write that needs another one."
  def kinds, do: @kinds

  @doc "The primary key and its values of the rows that an update will write, or nil."
  def before(connection, %Command{operation: :update} = command, execute, opts) do
    if ReferenceConditions.columns(command) == [],
      do: {:ok, nil},
      else: locked(connection, command, execute, opts)
  end

  def before(_connection, _command, _execute, _opts), do: {:ok, nil}

  defp locked(connection, command, execute, opts) do
    predicate_opts =
      WriteCompiler.predicate_opts(command, context: Keyword.get(opts, :context, %{}))

    with {:ok, [_ | _] = key} <- primary_key(connection, command, execute, opts),
         {:ok, predicate} <- WriteCompiler.compile_predicate(command.predicate, predicate_opts),
         {:ok, %{rows: rows}} <-
           execute.(
             connection,
             "SELECT #{Enum.map_join(key, ", ", &quote_id/1)} " <>
               "FROM #{WriteCompiler.quote_relation(command.relation)} " <>
               "WHERE #{predicate.text} FOR UPDATE",
             WriteCompiler.bind_params(predicate.params),
             opts
           ),
         {:ok, rows} <- written_keys(key, rows, command) do
      {:ok, {key, rows}}
    else
      {:ok, []} -> not_evaluable()
      error -> error
    end
  end

  defp primary_key(connection, command, execute, opts) do
    {schema, params} = catalog(command)

    with {:ok, %{rows: rows}} <-
           execute.(
             connection,
             "SELECT COLUMN_NAME FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = " <>
               schema <> " AND TABLE_NAME = ? AND INDEX_NAME = 'PRIMARY' ORDER BY SEQ_IN_INDEX",
             params,
             opts
           ),
         do: {:ok, List.flatten(rows)}
  end

  defp catalog(command) do
    case command.relation |> to_string() |> String.split(".") do
      [schema, table] -> {"?", [schema, table]}
      parts -> {"DATABASE()", [List.last(parts)]}
    end
  end

  # The primary key with the type of each column and whether it is AUTO_INCREMENT.
  defp key_columns(connection, command, execute, opts) do
    {schema, params} = catalog(command)

    with {:ok, %{rows: rows}} <-
           execute.(
             connection,
             "SELECT COLUMN_NAME, DATA_TYPE, EXTRA FROM information_schema.COLUMNS " <>
               "WHERE TABLE_SCHEMA = " <> schema <> " AND TABLE_NAME = ? AND COLUMN_KEY = 'PRI'",
             params,
             opts
           ),
         do: {:ok, rows}
  end

  # Such a trigger can store the row under another key than the assigned one.
  defp key_triggers(connection, command, execute, opts) do
    {schema, params} = catalog(command)

    with {:ok, %{rows: [[count]]}} <-
           execute.(
             connection,
             "SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE EVENT_OBJECT_SCHEMA = " <>
               schema <>
               " AND EVENT_OBJECT_TABLE = ? AND EVENT_MANIPULATION = 'INSERT' " <>
               "AND ACTION_TIMING = 'BEFORE'",
             params,
             opts
           ),
         do: {:ok, count}
  end

  @integers ~w(tinyint smallint mediumint int integer bigint)
  @strings ~w(char varchar binary varbinary uuid)

  defp new_key(key, command, result, opts) do
    values =
      Enum.map(key, fn [column, type, extra] ->
        generated? = extra |> to_string() |> String.downcase() =~ "auto_increment"

        command.assignments
        |> Enum.find(&same_name?(&1.field, column))
        |> assigned(opts)
        |> key_value(type |> to_string() |> String.downcase(), generated?, result)
      end)

    if Enum.all?(values, &match?({:ok, _value}, &1)) do
      same = Enum.map_join(key, " AND ", fn [column | _rest] -> quote_id(column) <> " = ?" end)
      {:ok, {same, Enum.map(values, &elem(&1, 1))}}
    else
      not_evaluable()
    end
  end

  defp assigned(%{value: {kind, _} = value}, opts) when kind in [:literal, :context] do
    case WriteCompiler.compile_value(value, opts) do
      {:ok, %{params: params}} when length(params) == 1 -> hd(WriteCompiler.bind_params(params))
      _unknown -> {:unknown, kind}
    end
  end

  defp assigned(%{value: value}, _opts), do: value
  defp assigned(nil, _opts), do: nil

  # The values that name the stored row as they are: a comparison in the column's own
  # type. The server makes a new value of any zero for an AUTO_INCREMENT column.
  defp key_value(nil, _type, true, %{metadata: %{last_insert_id: id}})
       when is_integer(id) and id > 0,
       do: {:ok, id}

  defp key_value(value, type, generated?, _result) when type in @integers do
    case integer(value) do
      {:ok, number} when number > 0 or not generated? -> {:ok, number}
      _other -> :error
    end
  end

  defp key_value(value, type, false, _result)
       when type in @strings and is_integer(value),
       do: {:ok, Integer.to_string(value)}

  defp key_value(value, type, false, _result) when type in @strings and is_binary(value),
    do: {:ok, value}

  defp key_value(%Date{} = value, "date", false, _result), do: {:ok, value}
  defp key_value(%NaiveDateTime{} = value, "datetime", false, _result), do: {:ok, value}
  defp key_value(_value, _type, _generated?, _result), do: :error

  defp integer(value) when is_integer(value), do: {:ok, value}

  defp integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> {:ok, number}
      _other -> :error
    end
  end

  defp integer(_value), do: :error

  # An update of a key column leaves the row under its new value.
  defp written_keys(key, rows, command) do
    assigned =
      for column <- key,
          assignment = Enum.find(command.assignments, &same_name?(&1.field, column)),
          into: %{},
          do: {column, assignment.value}

    if Enum.all?(assigned, fn {_column, value} ->
         match?({:literal, value} when not is_tuple(value) and not is_map(value), value)
       end) do
      {:ok,
       for row <- rows do
         Enum.zip_with(key, row, fn column, stored ->
           case assigned do
             %{^column => {:literal, value}} -> value
             _kept -> stored
           end
         end)
       end}
    else
      not_evaluable()
    end
  end

  defp same_name?(field, column),
    do: String.downcase(to_string(field)) == String.downcase(column)

  @doc "Holds the rows that the update wrote to the checks."
  def after_update(_connection, _command, nil, _affected, _execute, _opts), do: :ok
  def after_update(_connection, _command, _locked, 0, _execute, _opts), do: :ok

  def after_update(_connection, _command, {_key, rows}, affected, _execute, _opts)
      when affected != length(rows),
      do: not_evaluable()

  def after_update(connection, command, {key, rows}, _affected, execute, opts) do
    check = check(command)
    columns = "(#{Enum.map_join(key, ", ", &quote_id/1)})"
    markers = "(#{Enum.map_join(key, ", ", fn _column -> "?" end)})"

    rows
    |> Enum.chunk_every(@chunk)
    |> Enum.reduce_while(:ok, fn rows, :ok ->
      by_key = "#{columns} IN (#{Enum.map_join(rows, ", ", fn _row -> markers end)})"

      case held?(connection, command, {by_key, Enum.concat(rows)}, check, execute, opts) do
        {:ok, count} when count == length(rows) -> {:cont, :ok}
        {:ok, _count} -> {:halt, ReferenceGuards.refused()}
        error -> {:halt, error}
      end
    end)
  end

  @doc "Holds the row that an insert, or an upsert, has inserted to the checks."
  def after_insert(connection, %Command{operation: operation} = command, result, execute, opts)
      when operation in [:insert, :upsert] do
    case check(command) do
      nil ->
        :ok

      check ->
        with {:ok, [_ | _] = key} <- key_columns(connection, command, execute, opts),
             {:ok, row} <- new_key(key, command, result, opts),
             {:ok, 0} <- key_triggers(connection, command, execute, opts),
             {:ok, 1} <- held?(connection, command, row, {"TRUE", []}, execute, opts),
             {:ok, held} <- held?(connection, command, row, check, execute, opts) do
          if held == 1, do: :ok, else: ReferenceGuards.refused()
        else
          {:error, _reason} = error -> error
          _unknown -> not_evaluable()
        end
    end
  end

  def after_insert(_connection, _command, _result, _execute, _opts), do: :ok

  @doc "Holds the row that an upsert has updated to the checks, by its conflict target."
  def after_upsert(connection, command, where, execute, opts) do
    # The row as it is stored now is held to the checks of a new row as well, as in a
    # database that makes them in RETURNING.
    [ReferenceConditions.update_part(command), command]
    |> Enum.map(&check/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce_while(:ok, fn check, :ok ->
      case held?(connection, command, {where.text, where.params}, check, execute, opts) do
        {:ok, 1} -> {:cont, :ok}
        {:ok, _count} -> {:halt, ReferenceGuards.refused()}
        error -> {:halt, error}
      end
    end)
  end

  defp check(command) do
    with {text, params} <-
           ReferenceConditions.row(
             command,
             SelectoDBMariaDB.Adapter,
             &WriteCompiler.guard_tenant/3,
             lock: @lock
           ),
         do: {text, WriteCompiler.bind_params(params)}
  end

  defp held?(connection, command, {rows, row_params}, {check, params}, execute, opts) do
    with {:ok, %{rows: [[count]]}} <-
           execute.(
             connection,
             "SELECT COUNT(*) FROM #{WriteCompiler.quote_relation(command.relation)} " <>
               "WHERE #{rows} AND #{check}#{@lock}",
             row_params ++ params,
             opts
           ),
         do: {:ok, count}
  end

  defp not_evaluable do
    {:error,
     Error.new(:query_enforcement, "MariaDB cannot read the rows of this write again",
       details: %{
         code: :query_rule_not_evaluable,
         reason: :reference_conditions,
         adapter: :mariadb
       }
     )}
  end

  defp quote_id(name), do: SelectoDBMariaDB.Adapter.quote_identifier(name)
end
