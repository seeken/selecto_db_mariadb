defmodule SelectoDBMariaDB.Adapter.PublicErrorRedesignTest do
  use ExUnit.Case, async: false

  alias SelectoDBMariaDB.Adapter, as: Adapter

  test "normalization exposes code independently of its error family" do
    refusal = %Selecto.Error{
      type: :validation_error,
      message: "trusted tenant scope is required",
      details: %{code: :missing_tenant_scope}
    }

    assert %Selecto.Error{code: :missing_tenant_scope, type: :validation_error} =
             normalized = Adapter.normalize_error(refusal)

    assert normalized.details == refusal.details
    assert Adapter.normalize_error(normalized) == normalized
  end

  test "external unknown codes remain strings without interning atoms" do
    # Warm normalization before counting atoms created by unrelated module loading.
    Adapter.normalize_error(%Selecto.Error{type: :validation_error, details: %{}})

    codes =
      for index <- 1..100,
          do: "external_adapter_code_#{index}_#{System.unique_integer([:positive])}"

    Adapter.normalize_error(%Selecto.Error{
      type: :validation_error,
      details: %{code: "warm_external_code"}
    })

    for code <- codes do
      assert_raise ArgumentError, fn -> :erlang.binary_to_existing_atom(code, :utf8) end
    end

    before_count = :erlang.system_info(:atom_count)

    for code <- codes do
      error = %Selecto.Error{type: :validation_error, message: "refused", details: %{code: code}}
      assert %Selecto.Error{code: ^code} = Adapter.normalize_error(error)
    end

    after_count = :erlang.system_info(:atom_count)

    for code <- codes do
      assert_raise ArgumentError, fn -> :erlang.binary_to_existing_atom(code, :utf8) end
    end

    assert after_count == before_count
  end

  @tag :requires_db
  @tag :mariadb
  test "explicit rollback reason survives an already failed adapter scope" do
    {:ok, connection} =
      Adapter.connect(
        hostname: System.get_env("SELECTO_MARIADB_HOST", "localhost"),
        port: String.to_integer(System.get_env("SELECTO_MARIADB_PORT", "3306")),
        username: System.get_env("SELECTO_MARIADB_USERNAME", "root"),
        password: System.get_env("SELECTO_MARIADB_PASSWORD", ""),
        database: System.get_env("SELECTO_MARIADB_DATABASE", "selecto_test"),
        pool_size: 1
      )

    Process.unlink(connection)
    on_exit(fn -> if Process.alive?(connection), do: GenServer.stop(connection) end)
    reason = {:selecto_callback_failure, make_ref(), :throw, {:host, self()}, []}

    assert {:error, ^reason} =
             Adapter.transaction(
               connection,
               fn tx ->
                 SelectoDBMariaDB.Session.fail_transaction(tx)
                 Adapter.rollback(tx, reason)
               end,
               []
             )

    assert {:ok, %MyXQL.Result{rows: [[1]]}} = MyXQL.query(connection, "SELECT 1", [])
  end
end
