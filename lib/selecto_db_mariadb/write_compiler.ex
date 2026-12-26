defmodule SelectoDBMariaDB.WriteCompiler do
  @moduledoc false
  @adapter SelectoDBMariaDB.Adapter

  alias Selecto.SQL.TypedParam
  alias Selecto.Write.{Batch, Command, Error, Preview, ReferenceGuards}

  @spec preview(Command.t() | Batch.t(), keyword()) ::
          {:ok, Preview.t()} | {:error, Error.t()}
  def preview(%Batch{commands: commands}, opts) do
    with {:ok, statements} <- map_commands(commands, &compile_tagged(&1, opts)) do
      statements = Enum.map(statements, &preview_statement/1)

      {:ok, %Preview{statements: statements, metadata: %{dialect: :mariadb, atomic?: true}}}
    end
  end

  def preview(%Command{} = command, opts) do
    with {:ok, statement} <- compile_tagged(command, opts) do
      {:ok, %Preview{statements: [preview_statement(statement)], metadata: %{dialect: :mariadb}}}
    end
  end

  @spec compile(Command.t(), keyword()) ::
          {:ok, %{text: String.t(), params: [term()]}} | {:error, Error.t()}
  def compile(%Command{} = command, opts) do
    with {:ok, statement} <- compile_tagged(command, opts) do
      {:ok, %{statement | params: bind_params(statement.params)}}
    end
  end

  defp compile_tagged(%Command{operation: :insert} = command, opts),
    do: compile_insert(command, opts)

  defp compile_tagged(%Command{operation: :upsert} = command, opts),
    do: compile_upsert(command, opts)

  defp compile_tagged(%Command{operation: :update} = command, opts),
    do: compile_update(command, opts)

  defp compile_tagged(%Command{operation: :delete} = command, opts),
    do: compile_delete(command, opts)

  # An exact tenant compare binds its value twice (once for the indexable
  # collation compare, once for the byte compare). The second bind is tagged
  # while compiling: the statement executes every bind, and a preview reports
  # the logical parameters, each value once, with the executable binds in
  # `bind_params`.
  @exact_bind :"$selecto_exact_bind"

  defp exact_bind(value), do: {@exact_bind, value}
  defp exact_binds(params), do: Enum.map(params, &exact_bind/1)

  @doc false
  # The values bound to the statement's placeholders, in order.
  def bind_params(params), do: Enum.map(params, &untag/1)

  defp untag({@exact_bind, value}), do: value
  defp untag(value), do: value

  defp logical_params(params), do: Enum.reject(params, &match?({@exact_bind, _}, &1))

  defp preview_statement(statement) do
    binds = bind_params(statement.params)
    logical = logical_params(statement.params)

    if binds == logical,
      do: %{statement | params: binds},
      else: statement |> Map.put(:params, logical) |> Map.put(:bind_params, binds)
  end

  @doc false
  # The statement that asks the guards of an insert alone. It waits for another
  # transaction's uncommitted row of the key. For the key of a written row
  # (ReferenceGuards.for_key/3), or where the insert failed before they were read.
  def compile_key_check(%Command{} = command, opts) do
    opts = with_field_types(opts, command.metadata)

    with {:ok, assignments} <- compile_assignments(command.assignments, opts),
         {:ok, guards} <-
           compile_foreign_key_guards(command.metadata, assignments) do
      {:ok,
       %{
         text: "SELECT CASE WHEN #{guards.text} THEN 1 ELSE 0 END",
         params: bind_params(guards.params)
       }}
    end
  end

  @doc false
  # Whether an update finds a row, for one whose guards let it write none.
  def compile_match(%Command{} = command, opts) do
    opts = with_field_types(opts, command.metadata)

    with {:ok, predicate} <- compile_predicate(command.predicate, opts, 0) do
      {:ok,
       %{
         text:
           "SELECT EXISTS (SELECT 1 FROM #{quote_relation(command.relation)} WHERE #{predicate.text})",
         params: bind_params(predicate.params)
       }}
    end
  end

  defp compile_insert(command, opts) do
    opts = with_field_types(opts, command.metadata)

    with {:ok, assignments} <- compile_assignments(command.assignments, opts),
         :ok <- require_assignments(assignments, :insert),
         {:ok, returning} <- compile_returning(command.returning),
         {:ok, guards} <- compile_foreign_key_guards(command.metadata, assignments) do
      {columns, values, params} = assignment_parts(assignments)

      values_clause =
        if guards.text,
          do: "SELECT #{Enum.join(values, ", ")} WHERE #{guards.text}",
          else: "VALUES (#{Enum.join(values, ", ")})"

      {:ok,
       %{
         text:
           "INSERT INTO #{quote_relation(command.relation)} (#{Enum.join(columns, ", ")}) " <>
             values_clause <> returning,
         params: params ++ guards.params
       }}
    end
  end

  defp compile_upsert(command, opts) do
    opts = with_field_types(opts, command.metadata)

    with :ok <- refuse_scoped_upsert(command, opts),
         {:ok, assignments} <- compile_assignments(command.assignments, opts),
         :ok <- require_assignments(assignments, :upsert),
         :ok <- validate_conflict_target(command.metadata),
         {:ok, update_assignments} <-
           compile_upsert_update_fields(command.metadata, assignments),
         {:ok, returning} <- compile_returning(command.returning),
         {:ok, guards} <- compile_foreign_key_guards(command.metadata, assignments) do
      {columns, values, params} = assignment_parts(assignments)

      values_clause =
        if guards.text,
          do: "SELECT #{Enum.join(values, ", ")} WHERE #{guards.text}",
          else: "VALUES (#{Enum.join(values, ", ")})"

      # No ON DUPLICATE KEY UPDATE: it fires on the primary key and every
      # unique index, not only the declared target, so it can update another
      # row. The compiled upsert is its INSERT branch; upsert_plan/2 adds the
      # target probe and update that the adapter runs around it.
      _ = update_assignments

      {:ok,
       %{
         text:
           "INSERT INTO #{quote_relation(command.relation)} (#{Enum.join(columns, ", ")}) " <>
             values_clause <> returning,
         params: params ++ guards.params
       }}
    end
  end

  @doc false
  # The statements of an emulated upsert (SelectoDBMariaDB.Upsert): the
  # INSERT branch, the predicate selecting the declared target's row (tenant
  # and site columns exact), and the UPDATE of the domain's update fields by
  # that predicate (nil when there are none). Params are placeholder binds.
  def upsert_plan(%Command{operation: :upsert} = command, opts) do
    opts = with_field_types(opts, command.metadata)

    with {:ok, insert} <- compile_upsert(command, opts),
         {:ok, target} <- conflict_values(command),
         predicate = target_predicate(target),
         {:ok, where} <- compile_predicate(predicate, opts, 0),
         {:ok, update} <- upsert_update(command, predicate, opts) do
      {:ok,
       %{
         target: Enum.map(target, &elem(&1, 0)),
         null_target?: Enum.any?(target, fn {_field, value} -> is_nil(value) end),
         insert: %{insert | params: bind_params(insert.params)},
         where: %{where | params: bind_params(where.params)},
         update: update
       }}
    end
  end

  defp conflict_values(%Command{assignments: assignments, metadata: metadata}) do
    metadata
    |> Map.fetch!(:conflict_target)
    |> Enum.reduce_while({:ok, []}, fn field, {:ok, values} ->
      case Enum.find(assignments, &(to_string(field_name(&1.field)) == to_string(field))) do
        %{value: {:literal, value}} when not is_tuple(value) ->
          {:cont, {:ok, values ++ [{to_string(field), value}]}}

        %{value: value} when not is_tuple(value) ->
          {:cont, {:ok, values ++ [{to_string(field), value}]}}

        _ ->
          {:halt,
           {:error,
            Error.new(
              :write_capability_missing,
              "upsert conflict target values must be assigned literals",
              details: %{code: :unsupported_upsert_conflict_target, field: to_string(field)}
            )}}
      end
    end)
  end

  defp target_predicate([{field, value}]), do: {:eq, {:field, field}, {:literal, value}}

  defp target_predicate(target),
    do:
      {:and, Enum.map(target, fn {field, value} -> {:eq, {:field, field}, {:literal, value}} end)}

  defp upsert_update(%Command{metadata: metadata} = command, predicate, opts) do
    fields = metadata |> Map.get(:upsert_update_fields, []) |> Enum.map(&to_string/1)

    case Enum.filter(command.assignments, &(to_string(field_name(&1.field)) in fields)) do
      [] ->
        {:ok, nil}

      assignments ->
        assigned = MapSet.new(assignments, &to_string(field_name(&1.field)))

        guards =
          metadata
          |> Map.get(:foreign_key_guards, [])
          |> Enum.filter(&MapSet.member?(assigned, to_string(Map.get(&1, :field))))

        update_metadata =
          metadata
          |> Map.drop([:conflict_target, :declared_conflict_targets, :upsert_update_fields])
          |> Map.put(:foreign_key_guards, guards)

        update = %{
          command
          | operation: :update,
            assignments: assignments,
            predicate: kept_tenants(command, predicate),
            metadata: update_metadata
        }

        with {:ok, statement} <- compile_update(update, opts) do
          {:ok, %{statement | params: bind_params(statement.params)}}
        end
    end
  end

  # The row that an upsert finds keeps its tenant.
  defp kept_tenants(%Command{metadata: metadata, assignments: assignments}, predicate) do
    case Map.get(metadata, :stored_tenants, []) do
      [] ->
        predicate

      fields ->
        kept =
          for field <- fields do
            assigned =
              Enum.find(assignments, &(to_string(field_name(&1.field)) == to_string(field)))

            if assigned.value == {:literal, nil},
              do: {:is_null, {:field, field}},
              else: {:eq, {:field, field}, assigned.value}
          end

        {:and, [predicate | kept]}
    end
  end

  defp compile_update(%Command{predicate: nil}, _opts),
    do: {:error, Error.new(:missing_predicate, "update requires a portable predicate")}

  defp compile_update(command, opts) do
    opts = with_field_types(opts, command.metadata)

    with {:ok, assignments} <- compile_assignments(command.assignments, opts),
         :ok <- require_assignments(assignments, :update),
         {:ok, predicate} <-
           compile_predicate(command.predicate, opts, assignment_parameter_count(assignments)),
         {:ok, guards} <- compile_foreign_key_guards(command.metadata, assignments),
         {:ok, returning} <- compile_returning(command.returning) do
      {columns, values, assignment_params} = assignment_parts(assignments)
      set = Enum.zip_with(columns, values, &"#{&1} = #{&2}") |> Enum.join(", ")

      guard_text =
        case guards.text do
          nil -> ""
          text -> " AND " <> renumber(text, length(predicate.params))
        end

      {:ok,
       %{
         text:
           "UPDATE #{quote_relation(command.relation)} SET #{set} WHERE #{predicate.text}" <>
             guard_text <> returning,
         params: assignment_params ++ predicate.params ++ guards.params
       }}
    end
  end

  defp compile_delete(%Command{predicate: nil}, _opts),
    do: {:error, Error.new(:missing_predicate, "delete requires a portable predicate")}

  defp compile_delete(command, opts) do
    opts = with_field_types(opts, command.metadata)

    with {:ok, predicate} <- compile_predicate(command.predicate, opts, 0),
         {:ok, returning} <- compile_returning(command.returning) do
      {:ok,
       %{
         text:
           "DELETE FROM #{quote_relation(command.relation)} WHERE #{predicate.text}" <> returning,
         params: predicate.params
       }}
    end
  end

  @doc false
  # The caller's own conditions (`metadata.caller_predicates`) keep the column's
  # collation, as in a read, beside the host's on the same column.
  def compile_predicate(predicate, opts \\ [], offset \\ 0) do
    opts =
      if predicate in Keyword.get(opts, :caller_predicates, []),
        do: Keyword.put(opts, :exact_fields, []),
        else: opts

    compile_condition(predicate, opts, offset)
  end

  defp compile_condition({:and, predicates}, opts, offset) when is_list(predicates),
    do: compile_predicate_list(predicates, " AND ", opts, offset)

  defp compile_condition({:or, predicates}, opts, offset) when is_list(predicates),
    do: compile_predicate_list(predicates, " OR ", group_opts(opts), offset)

  defp compile_condition({:not, predicate}, opts, offset) do
    # A negated IN is the read's NOT IN: its operands take the inequality
    # class, as the read renders them.
    opts =
      if match?({:in, {:field, _}, _}, predicate),
        do: Keyword.put(opts, :in_class, :inequality),
        else: opts

    with {:ok, compiled} <- compile_predicate(predicate, group_opts(opts), offset) do
      {:ok, %{text: "NOT (#{compiled.text})", params: compiled.params}}
    end
  end

  defp compile_condition({:in, {:field, field}, values}, opts, offset)
       when is_list(values) and values != [] do
    # A TIMESTAMP column compares by epoch (item 62a), one equality per value.
    if timestamp_field?(field, opts),
      do: compile_predicate({:or, Enum.map(values, &{:eq, {:field, field}, &1})}, opts, offset),
      else: compile_in(field, values, opts, offset)
  end

  # A comparison on a column stored as TIMESTAMP compares the column's UNIX
  # epoch with the value's, computed here as UTC: zone-independent, so a
  # row trigger or stored function that switches time_zone mid-statement
  # (and back) cannot widen it (item 62a). The session check requires UTC
  # before every statement, so the result is the same as before.
  defp compile_condition({operator, {:field, field}, value}, opts, offset)
       when operator in [:eq, :neq, :gt, :gte, :lt, :lte] do
    if timestamp_field?(field, opts),
      do: compile_epoch_comparison(operator, field, value, opts, offset),
      else: compile_comparison(operator, field, value, opts, offset)
  end

  defp compile_condition({:is_null, {:field, field}}, opts, _offset),
    do: {:ok, %{text: "#{quote_field(field, opts)} IS NULL", params: []}}

  defp compile_condition({:not_null, {:field, field}}, opts, _offset),
    do: {:ok, %{text: "#{quote_field(field, opts)} IS NOT NULL", params: []}}

  defp compile_condition(predicate, _opts, _offset) do
    {:error,
     Error.new(:invalid_predicate, "unsupported portable MariaDB predicate",
       details: %{predicate: predicate}
     )}
  end

  defp compile_in(field, values, opts, offset) do
    values
    |> Enum.reduce_while({:ok, [], [], offset}, fn value, {:ok, texts, params, next} ->
      case compile_value(value, opts, next) do
        {:ok, compiled} ->
          {:cont,
           {:ok, [compiled | texts], params ++ compiled.params, next + length(compiled.params)}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, compiled_values, params, _next} ->
        compiled_values = Enum.reverse(compiled_values)
        texts = Enum.map(compiled_values, & &1.text)
        column = quote_field(field, opts)

        if mode = exact_field?(field, opts) do
          casts = Enum.map_join(texts, ", ", &utf8mb4_bytes(&1, mode))

          {:ok,
           %{
             text:
               "(#{column} IN (#{Enum.join(texts, ", ")}) AND " <>
                 "#{server_binary(column, mode)}#{utf8mb4_bytes(column, mode)} IN (#{casts})#{server_close(mode)})",
             params: params ++ exact_binds(params)
           }}
        else
          compiled_values
          |> Enum.reduce_while({:ok, []}, fn compiled, {:ok, operands} ->
            case Selecto.Builder.TypedOperator.write_operand(
                   @adapter,
                   Keyword.get(opts, :in_class, :equality),
                   compiled.params,
                   compiled.text
                 ) do
              {:ok, operand} -> {:cont, {:ok, [operand | operands]}}
              {:error, _} = error -> {:halt, error}
            end
          end)
          |> case do
            {:ok, operands} ->
              {:ok,
               %{
                 text: "#{column} IN (#{operands |> Enum.reverse() |> Enum.join(", ")})",
                 params: params
               }}

            error ->
              error
          end
        end

      error ->
        error
    end
  end

  defp timestamp_field?(field, opts) do
    name = field |> field_name() |> to_string() |> String.downcase()
    name in Keyword.get(opts, :timestamp_fields, [])
  end

  # (CASE WHEN col = 0 THEN col <op> v ELSE UNIX_TIMESTAMP(col) <op> epoch END):
  # exact on its own, so it stays exact under NOT; a zero date keeps the
  # server's native comparison (R5).
  defp compile_epoch_comparison(operator, field, value, opts, offset) do
    operator_text = %{eq: "=", neq: "!=", gt: ">", gte: ">=", lt: "<", lte: "<="}[operator]
    column = quote_field(field, opts)

    with {:ok, native} <- compile_value(value, opts, offset) do
      case epoch_value(value, opts) do
        {:ok, :now} ->
          {:ok,
           %{
             text:
               "(CASE WHEN #{column} = 0 THEN #{column} #{operator_text} #{native.text} " <>
                 "ELSE UNIX_TIMESTAMP(#{column}) #{operator_text} UNIX_TIMESTAMP() END)",
             params: native.params
           }}

        {:ok, epoch} ->
          with {:ok, compiled} <- parameter(epoch, offset + length(native.params)) do
            {:ok,
             %{
               text:
                 "(CASE WHEN #{column} = 0 THEN #{column} #{operator_text} #{native.text} " <>
                   "ELSE UNIX_TIMESTAMP(#{column}) #{operator_text} #{compiled.text} END)",
               params: native.params ++ compiled.params
             }}
          end

        :error ->
          {:error,
           Error.new(
             :query_enforcement,
             "a comparison on a TIMESTAMP column needs a date or time value",
             details: %{code: :query_rule_not_evaluable, reason: :timestamp_value}
           )}
      end
    end
  end

  defp epoch_value({:literal, {:system, :now}}, _opts), do: {:ok, :now}
  defp epoch_value({:literal, nil}, _opts), do: :error

  defp epoch_value({:literal, value}, _opts),
    do: Selecto.Builder.ExactCompare.epoch(value)

  defp epoch_value({:context, key}, opts) do
    case fetch_context(Keyword.get(opts, :context, %{}), key) do
      {:ok, value} -> Selecto.Builder.ExactCompare.epoch(value)
      :error -> :error
    end
  end

  defp epoch_value(_value, _opts), do: :error

  defp compile_comparison(operator, field, value, opts, offset) do
    with {:ok, compiled} <- compile_value(value, opts, offset) do
      operator_text = %{eq: "=", neq: "!=", gt: ">", gte: ">=", lt: "<", lte: "<="}[operator]
      column = quote_field(field, opts)

      mode =
        operator in [:eq, :neq] and
          Selecto.Builder.ExactCompare.strongest([
            exact_field?(field, opts),
            exact_value_field?(value, opts)
          ])

      if mode do
        exact =
          "(#{column} = #{compiled.text} AND " <>
            "#{server_binary(column, mode, compiled.text)}#{utf8mb4_bytes(column, mode)} = " <>
            "#{utf8mb4_bytes(compiled.text, mode)}#{server_close(mode)})"

        {:ok,
         %{
           text: if(operator == :eq, do: exact, else: "NOT " <> exact),
           params: compiled.params ++ exact_binds(compiled.params)
         }}
      else
        # The operand renders as the same read filter renders it, so the
        # write touches the rows the read returns.
        with {:ok, operand} <-
               Selecto.Builder.TypedOperator.write_operand(
                 @adapter,
                 Selecto.Builder.TypedOperator.write_class(operator),
                 compiled.params,
                 compiled.text
               ) do
          {:ok, %{text: "#{column} #{operator_text} #{operand}", params: compiled.params}}
        end
      end
    end
  end

  @doc false
  def compile_value(value, opts \\ [], offset \\ 0)

  # The adapter writes only in a session that is in UTC.
  def compile_value({:literal, {:system, clock}}, _opts, _offset)
      when clock in [:now, :utc_now],
      do: {:ok, %{text: "CURRENT_TIMESTAMP", params: []}}

  def compile_value({:literal, value}, _opts, offset), do: parameter(value, offset)

  def compile_value({:context, key}, opts, offset) do
    case fetch_context(Keyword.get(opts, :context, %{}), key) do
      {:ok, value} ->
        parameter(value, offset)

      :error ->
        {:error,
         Error.new(:missing_context, "required write context value is missing",
           details: %{key: key}
         )}
    end
  end

  def compile_value({:field, field}, opts, _offset),
    do: {:ok, %{text: quote_field(field, opts), params: []}}

  def compile_value({kind, _}, _opts, _offset) when kind in [:unsafe_sql, :unsafe_fragment],
    do: {:error, Error.new(:invalid_command, "raw SQL is not allowed in portable writes")}

  def compile_value(value, _opts, offset), do: parameter(value, offset)

  defp compile_assignments(assignments, opts) do
    assignments
    |> Enum.reduce_while({:ok, [], 0}, fn %{field: field, value: value},
                                          {:ok, compiled, offset} ->
      case compile_value(value, opts, offset) do
        {:ok, value} ->
          assignment = %{
            field: field,
            column: quote_identifier(field),
            text: cast_assignment(value.text, field, opts),
            params: value.params
          }

          {:cont, {:ok, [assignment | compiled], offset + length(value.params)}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, assignments, _offset} -> {:ok, Enum.reverse(assignments)}
      error -> error
    end
  end

  # Holds the rows that a write refers to until it is committed: another transaction could
  # else move or delete one that the write has just found.
  @parent_lock " LOCK IN SHARE MODE"

  # A guard proves the referenced row exists. A guard that names
  # `tenant_field` must also carry `tenant_value`; the referenced row must then
  # belong to that tenant. Its columns are qualified by a subquery alias so a
  # column missing from the referenced relation fails instead of resolving to
  # the outer write target.
  defp compile_foreign_key_guards(metadata, assignments) do
    metadata
    |> ReferenceGuards.before()
    |> Enum.reduce_while({:ok, [], [], assignment_parameter_count(assignments)}, fn guard,
                                                                                    {:ok, texts,
                                                                                     params,
                                                                                     offset} ->
      with %{field: field, relation: relation, target_field: target_field} <- guard,
           %{params: [value]} <-
             Enum.find(assignments, &(to_string(&1.field) == to_string(field))),
           true <- valid_ref?(relation) and valid_ref?(target_field),
           {:ok, tenant} <- foreign_key_guard_tenant(guard),
           {:ok, presence} <- guard_presence(guard, tenant) do
        {text, guard_params} =
          foreign_key_guard_text(presence, relation, target_field, value, tenant)

        {:cont, {:ok, [text | texts], params ++ guard_params, offset + length(guard_params)}}
      else
        _ ->
          {:halt,
           {:error,
            Error.new(
              :invalid_foreign_key_guard,
              "foreign-key guard must reference an assigned scalar value",
              details: %{guard: guard}
            )}}
      end
    end)
    |> case do
      {:ok, [], [], _offset} ->
        {:ok, %{text: nil, params: []}}

      {:ok, texts, params, _offset} ->
        {:ok, %{text: texts |> Enum.reverse() |> Enum.join(" AND "), params: params}}

      error ->
        error
    end
  end

  defp foreign_key_guard_tenant(guard) do
    case {Map.fetch(guard, :tenant_field), Map.get(guard, :tenant_value)} do
      {:error, _value} ->
        {:ok, nil}

      {{:ok, tenant_field}, tenant_value} when not is_nil(tenant_value) ->
        if valid_ref?(tenant_field),
          do:
            {:ok, {tenant_field, tenant_value, guard_mode(Map.get(guard, :tenant_exact, true))}},
          else: :error

      _invalid ->
        :error
    end
  end

  defp foreign_key_guard_text(:required, relation, target_field, value, nil) do
    {"EXISTS (SELECT 1 FROM #{quote_relation(relation)} WHERE " <>
       "#{quote_identifier(target_field)} = ?#{@parent_lock})", [value]}
  end

  # The parent's tenant column compares by its stored bytes unless the domain
  # types it as a value that compares exactly already (`tenant_exact: false`),
  # so a tenant 't1' guard never admits a parent of 'T1' or 't1 '. A UUID
  # tenant (`tenant_exact: :bytes`) compares its stored bytes unconverted.
  defp foreign_key_guard_text(
         presence,
         relation,
         target_field,
         value,
         {tenant_field, tenant, mode}
       ) do
    alias_name = quote_identifier("selecto_fk_parent")
    tenant_column = "#{alias_name}.#{quote_identifier(tenant_field)}"

    {tenant_text, tenant_params} = tenant_scope(tenant_column, tenant, mode)

    {guard_exists(
       presence,
       "SELECT 1 FROM #{quote_relation(relation)} AS #{alias_name}",
       "#{alias_name}.#{quote_identifier(target_field)} = ?",
       tenant_text
     ), [value | tenant_params]}
  end

  @doc false
  # The tenant column of a referenced row, held to the tenants of a guard.
  def guard_tenant(%{tenant_value: tenant} = guard, column, _offset),
    do: tenant_scope(column, tenant, guard_mode(Map.get(guard, :tenant_exact, true)))

  defp tenant_scope(column, tenant, mode) do
    scope =
      if mode,
        do:
          "(#{column} = ? AND #{server_binary(column, mode)}" <>
            "#{utf8mb4_bytes(column, mode)} = CAST(? AS BINARY)#{server_close(mode)})",
        else: "#{column} = ?"

    tenants = List.wrap(tenant)

    {tenants |> Enum.map(fn _tenant -> scope end) |> any_of(),
     if(mode, do: Enum.flat_map(tenants, &[&1, exact_bind(&1)]), else: tenants)}
  end

  defp guard_presence(guard, tenant) do
    case Map.get(guard, :presence, :required) do
      :required -> {:ok, :required}
      :optional when not is_nil(tenant) -> {:ok, :optional}
      _invalid -> :error
    end
  end

  # A guard with `presence: :optional` takes a missing row, but none of the key
  # that is not the tenant's.
  defp guard_exists(:required, from, key, scope),
    do: "EXISTS (#{from} WHERE #{key} AND #{scope}#{@parent_lock})"

  defp guard_exists(:optional, from, key, scope),
    do: "NOT EXISTS (#{from} WHERE #{key} AND NOT COALESCE(#{scope}, FALSE)#{@parent_lock})"

  defp any_of([text]), do: text
  defp any_of(texts), do: "(#{Enum.join(texts, " OR ")})"

  # The caller's conditions stand beside the host's. An equal one inside :or or
  # :not is a part of a condition of the host.
  defp group_opts(opts), do: Keyword.delete(opts, :caller_predicates)

  defp compile_predicate_list([], _separator, _opts, _offset),
    do: {:error, Error.new(:invalid_predicate, "boolean predicate groups must not be empty")}

  defp compile_predicate_list(predicates, separator, opts, offset) do
    predicates
    |> Enum.reduce_while({:ok, [], [], offset}, fn predicate, {:ok, texts, params, next} ->
      case compile_predicate(predicate, opts, next) do
        {:ok, compiled} ->
          {:cont,
           {:ok, [compiled.text | texts], params ++ compiled.params,
            next + length(compiled.params)}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, texts, params, _next} ->
        {:ok,
         %{text: "(" <> (texts |> Enum.reverse() |> Enum.join(separator)) <> ")", params: params}}

      error ->
        error
    end
  end

  defp compile_returning(:none), do: {:ok, ""}

  defp compile_returning(value),
    do:
      {:error,
       Error.new(
         :write_capability_missing,
         "MariaDB adapter cannot preserve portable returning semantics",
         details: %{returning: value}
       )}

  defp validate_conflict_target(metadata) do
    target = Map.get(metadata, :conflict_target)
    declared = Map.get(metadata, :declared_conflict_targets)

    cond do
      not (is_list(target) and target != [] and Enum.all?(target, &valid_ref?/1)) ->
        {:error, Error.new(:invalid_command, "upsert requires a valid conflict target")}

      not single_matching_conflict_target?(target, declared) ->
        {:error,
         Error.new(
           :write_capability_missing,
           "MariaDB cannot target one unique constraint when several may conflict",
           details: %{
             required: :single_declared_conflict_target,
             conflict_target: target,
             declared_conflict_targets: declared
           }
         )}

      true ->
        :ok
    end
  end

  # ON DUPLICATE KEY UPDATE fires on the primary key and on every unique index,
  # not only on the declared conflict target, so it can update a row that lies
  # outside a tenant or other write scope. Like the Go MySQL-family adapters,
  # refuse an upsert whenever any write scope applies.
  defp refuse_scoped_upsert(command, opts) do
    case upsert_scope(command, Keyword.get(opts, :context, %{})) do
      nil ->
        :ok

      scope ->
        {:error,
         Error.new(
           :unsupported_scope_predicate,
           "MySQL-family adapters cannot apply write scope predicates to upserts",
           details: %{scope: scope, upsert_strategy: :on_duplicate_key}
         )}
    end
  end

  defp upsert_scope(%Command{predicate: predicate}, _context) when not is_nil(predicate),
    do: :predicate

  defp upsert_scope(%Command{metadata: metadata}, context) do
    cond do
      Map.has_key?(metadata, :query_enforcement) -> :query_enforcement
      trusted_tenant?(context) -> :tenant
      true -> nil
    end
  end

  defp trusted_tenant?(context) when is_map(context) do
    Enum.any?([:tenant_id, "tenant_id", :tenant, "tenant"], &(Map.get(context, &1) != nil)) or
      List.wrap(Map.get(context, :required_filters) || Map.get(context, "required_filters")) !=
        []
  end

  defp trusted_tenant?(_context), do: false

  defp single_matching_conflict_target?(target, [declared]) when is_list(declared) do
    normalize_fields(target) == normalize_fields(declared)
  end

  defp single_matching_conflict_target?(_target, _declared), do: false

  defp normalize_fields(fields), do: Enum.map(fields, &to_string/1)

  defp compile_upsert_update_fields(metadata, assignments) do
    case Map.fetch(metadata, :upsert_update_fields) do
      {:ok, fields} when is_list(fields) ->
        normalized = Enum.map(fields, &to_string/1)
        assigned = MapSet.new(assignments, &to_string(&1.field))

        cond do
          not Enum.all?(fields, &valid_ref?/1) ->
            invalid_upsert_fields(fields, :invalid_field)

          length(normalized) != MapSet.size(MapSet.new(normalized)) ->
            invalid_upsert_fields(fields, :duplicate_field)

          Enum.any?(normalized, &(not MapSet.member?(assigned, &1))) ->
            invalid_upsert_fields(fields, :field_not_assigned)

          true ->
            requested = MapSet.new(normalized)
            {:ok, Enum.filter(assignments, &MapSet.member?(requested, to_string(&1.field)))}
        end

      _ ->
        {:error,
         Error.new(:invalid_command, "upsert requires a domain-governed update field list")}
    end
  end

  defp invalid_upsert_fields(fields, reason),
    do:
      {:error,
       Error.new(:invalid_command, "invalid domain-governed upsert update field list",
         details: %{fields: fields, reason: reason}
       )}

  defp require_assignments([], operation),
    do: {:error, Error.new(:invalid_command, "#{operation} requires at least one assignment")}

  defp require_assignments(_assignments, _operation), do: :ok

  defp assignment_parts(assignments),
    do:
      {Enum.map(assignments, & &1.column), Enum.map(assignments, & &1.text),
       Enum.flat_map(assignments, & &1.params)}

  defp assignment_parameter_count(assignments),
    do: assignments |> Enum.flat_map(& &1.params) |> length()

  # Tenant and site columns (`metadata.tenant_fields`) compare by their stored
  # bytes, never under the column's collation: under MariaDB's default
  # case-insensitive collations (and PAD SPACE ones) tenant 't1' would
  # otherwise update or delete rows of 'T1' and 't1 '. A column the domain
  # types as a value that compares exactly already (integer, decimal) keeps
  # the plain form; a UUID column compares its stored bytes unconverted
  # (BINARY(16) or CHAR(36) storage alike).
  defp with_field_types(opts, metadata) when is_map(metadata) do
    types = Map.get(metadata, :field_types, %{})

    exact =
      metadata
      |> Map.get(:tenant_fields, [])
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> Enum.map(&{&1, Selecto.Builder.ExactCompare.type_mode(field_type(types, &1))})
      |> Enum.filter(fn {_field, mode} -> mode end)
      |> Map.new()

    timestamps =
      metadata
      |> Map.get(:storage_timestamp_fields, [])
      |> List.wrap()
      |> Enum.map(&(&1 |> to_string() |> String.downcase()))

    opts
    |> Keyword.put(:exact_fields, exact)
    |> Keyword.put(:caller_predicates, Map.get(metadata, :caller_predicates, []))
    |> Keyword.put(:timestamp_fields, timestamps)
  end

  defp with_field_types(opts, _metadata), do: opts

  @doc false
  # The predicate options a compiled command uses, for re-reads of its row.
  def predicate_opts(%Command{metadata: metadata}, opts), do: with_field_types(opts, metadata)

  defp field_type(types, field) when is_map(types) do
    Enum.find_value(types, fn {key, type} -> if to_string(key) == field, do: type end)
  end

  defp field_type(_types, _field), do: nil

  # The exact mode of a field: true (convert to utf8mb4), :bytes (stored
  # bytes as they are) or false.
  defp exact_field?(field, opts),
    do:
      Map.get(Map.new(Keyword.get(opts, :exact_fields, %{})), to_string(field_name(field)), false)

  defp guard_mode(mode) when mode in [false, :bytes, "bytes"],
    do: if(mode == false, do: false, else: :bytes)

  defp guard_mode(mode) when mode in [:server, "server"], do: :server

  defp guard_mode(_mode), do: true

  # The utf8mb4 bytes of a bound value (`?`, already utf8mb4) or of a column,
  # converted first: CAST(col AS BINARY) alone would compare a utf16, ucs2,
  # utf32 or latin1 column's own charset bytes and never match. In `:bytes`
  # mode (UUID columns) the stored bytes are taken unconverted.
  # An undeclared or uuid column (`:server`): a 'binary' collation (numeric,
  # temporal, binary types) and the type UUID, which has one spelling and is a number to
  # COERCIBILITY (5), compare plainly, text by its utf8mb4 bytes.
  # A column pair is plain only when both sides are.
  defp server_binary(column, mode, other \\ "?")
  defp server_binary(column, :server, "?"), do: "(#{plain_column(column)} OR "

  defp server_binary(column, :server, other),
    do: "((#{plain_column(column)}) AND (#{plain_column(other)}) OR "

  defp server_binary(_column, _mode, _other), do: ""
  defp server_close(:server), do: ")"
  defp server_close(_mode), do: ""

  defp plain_column(column) do
    binary = "COLLATION(#{column}) = 'binary'"

    # A bound value stands as often as its parameter is given.
    if String.contains?(column, "?"),
      do: binary,
      else: binary <> " OR COERCIBILITY(#{column}) = 5"
  end

  defp utf8mb4_bytes("?", _mode), do: "CAST(? AS BINARY)"
  defp utf8mb4_bytes(column, :bytes), do: "CAST(#{column} AS BINARY)"
  defp utf8mb4_bytes(column, _mode), do: "CAST(CONVERT(#{column} USING utf8mb4) AS BINARY)"

  defp exact_value_field?({:field, field}, opts), do: exact_field?(field, opts)
  defp exact_value_field?(_value, _opts), do: false

  defp field_name({:field, field}), do: field
  defp field_name(field), do: field
  defp cast_assignment(text, _field, _opts), do: text

  defp parameter(%TypedParam{value: value} = typed, offset) do
    with {:ok, compiled} <- parameter(value, offset) do
      {:ok, %{compiled | text: typed |> TypedParam.sql(compiled.text) |> IO.iodata_to_binary()}}
    end
  end

  defp parameter(value, _offset), do: {:ok, %{text: "?", params: [value]}}

  defp renumber(text, _delta), do: text

  defp map_commands(commands, fun) do
    Enum.reduce_while(commands, {:ok, []}, fn command, {:ok, statements} ->
      case fun.(command) do
        {:ok, statement} -> {:cont, {:ok, statements ++ [statement]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @doc false
  def quote_relation(relation),
    do: relation |> to_string() |> String.split(".") |> Enum.map_join(".", &quote_identifier/1)

  defp quote_identifier(identifier),
    do: identifier |> to_string() |> String.replace("`", "``") |> then(&"`#{&1}`")

  defp quote_field(field, opts) do
    case Keyword.get(opts, :predicate_relation_alias) do
      nil -> quote_identifier(field)
      alias_name -> quote_identifier(alias_name) <> "." <> quote_identifier(field)
    end
  end

  defp valid_ref?(value) when is_atom(value), do: not is_nil(value)
  defp valid_ref?(value) when is_binary(value), do: String.trim(value) != ""
  defp valid_ref?(_value), do: false

  defp fetch_context(context, key) when is_map(context) do
    cond do
      Map.has_key?(context, key) ->
        {:ok, Map.fetch!(context, key)}

      is_atom(key) and Map.has_key?(context, Atom.to_string(key)) ->
        {:ok, Map.fetch!(context, Atom.to_string(key))}

      true ->
        case Enum.find(context, fn {context_key, _value} ->
               is_atom(context_key) and Atom.to_string(context_key) == to_string(key)
             end) do
          {_key, value} -> {:ok, value}
          nil -> :error
        end
    end
  end

  defp fetch_context(_context, _key), do: :error
end
