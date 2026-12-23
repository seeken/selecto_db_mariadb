defmodule SelectoDBMariaDB.ReferenceCheck do
  @moduledoc false

  # The checks of `metadata.reference_conditions` (Selecto.Write.ReferenceConditions).
  # MariaDB has no RETURNING for an UPDATE: its rows are locked and their primary keys read
  # before it, and after it they are read again by these keys with the checks, in the
  # write's own transaction. A row that fails rolls the whole write back. The rows that
  # the checks find are locked too, so the answer is the committed one and still holds
  # when the write commits.
  #
  # An upsert is checked by its conflict target when it has updated the row that it found
  # (SelectoDBMariaDB.Upsert). A table without a primary key, and an UPDATE that writes
  # other rows than the locked ones, are refused: nothing says which rows to read.

  alias SelectoDBMariaDB.WriteCompiler
  alias Selecto.Write.{Command, Error, ReferenceConditions, ReferenceGuards}

  @lock " LOCK IN SHARE MODE"
  @chunk 500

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
    {schema, params} =
      case command.relation |> to_string() |> String.split(".") do
        [schema, table] -> {"?", [schema, table]}
        parts -> {"DATABASE()", [List.last(parts)]}
      end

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
    {text, params} = check(command)
    columns = "(#{Enum.map_join(key, ", ", &quote_id/1)})"
    markers = "(#{Enum.map_join(key, ", ", fn _column -> "?" end)})"

    rows
    |> Enum.chunk_every(@chunk)
    |> Enum.reduce_while(:ok, fn rows, :ok ->
      by_key = "#{columns} IN (#{Enum.map_join(rows, ", ", fn _row -> markers end)})"

      case held?(connection, command, {by_key, Enum.concat(rows)}, {text, params}, execute, opts) do
        {:ok, count} when count == length(rows) -> {:cont, :ok}
        {:ok, _count} -> {:halt, ReferenceGuards.refused()}
        error -> {:halt, error}
      end
    end)
  end

  @doc "Holds the row that an upsert has updated to the checks, by its conflict target."
  def after_upsert(connection, command, where, execute, opts) do
    case command |> ReferenceConditions.update_part() |> check() do
      nil ->
        :ok

      check ->
        case held?(connection, command, {where.text, where.params}, check, execute, opts) do
          {:ok, 1} -> :ok
          {:ok, _count} -> ReferenceGuards.refused()
          error -> error
        end
    end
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
     Error.new(:query_enforcement, "MariaDB cannot read the rows of this update again",
       details: %{
         code: :query_rule_not_evaluable,
         reason: :reference_conditions,
         adapter: :mariadb
       }
     )}
  end

  defp quote_id(name), do: SelectoDBMariaDB.Adapter.quote_identifier(name)
end
