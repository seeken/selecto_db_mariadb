defmodule SelectoDBMariaDB.SessionCheckTest do
  use ExUnit.Case, async: true

  alias SelectoDBMariaDB.Session

  @strict "ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION"
  @utf8 ["utf8mb4", "utf8mb4", "utf8mb4"]

  defp row(zone, system, charsets \\ @utf8, sql_mode \\ @strict),
    do: [zone, system] ++ charsets ++ [sql_mode]

  defp refused(row) do
    case Session.check(row) do
      {:error, %Selecto.Error{type: :connection_error, details: details}} ->
        assert details.category == :invalid_session
        details.setting

      :ok ->
        :ok
    end
  end

  test "UTC session zones, and SYSTEM on a UTC server, are accepted" do
    for zone <- ["UTC", "+00:00", "Etc/UTC"], do: assert(refused(row(zone, "CET")) == :ok)
    for system <- ["UTC", "+00:00", "Etc/UTC"], do: assert(refused(row("SYSTEM", system)) == :ok)
    assert refused(row("+00:00", "UTC", @utf8, "STRICT_ALL_TABLES")) == :ok
  end

  test "GMT and other zones are refused, also behind SYSTEM" do
    for zone <- ["GMT", "+01:00", "-00:30", "Europe/London", "SYSTEM", "", nil] do
      assert refused(row(zone, "GMT")) == :time_zone
    end

    for system <- ["GMT", "BST", "CET", "EST", nil] do
      assert refused(row("SYSTEM", system)) == :time_zone
    end
  end

  test "every connection character set must be utf8mb4" do
    for charsets <- [
          ["latin1", "utf8mb4", "utf8mb4"],
          ["utf8mb4", "utf8mb3", "utf8mb4"],
          ["utf8mb4", "utf8mb4", nil],
          ["utf8mb4", "utf8mb4", "binary"]
        ] do
      assert refused(row("UTC", "UTC", charsets)) == :character_set
    end
  end

  test "sql_mode must be strict" do
    for mode <- ["", "NO_ENGINE_SUBSTITUTION", "STRICT", "TRADITIONAL_LIKE", nil] do
      assert refused(row("UTC", "UTC", @utf8, mode)) == :sql_mode
    end
  end

  test "the settings that change a read must be the defaults" do
    limit = 18_446_744_073_709_551_615
    assert Session.read_settings(["DEFAULT", limit, 4]) == :ok

    assert {:error, %{details: %{setting: :system_versioning_asof}}} =
             Session.read_settings(["2024-01-01 00:00:00.000000", limit, 4])

    assert {:error, %{details: %{setting: :sql_select_limit}}} =
             Session.read_settings(["DEFAULT", 3, 4])

    assert {:error, %{details: %{setting: :div_precision_increment}}} =
             Session.read_settings(["DEFAULT", limit, 0])
  end

  test "an unexpected row shape is refused" do
    assert refused(["UTC"]) == :session
  end

  test "a deadline becomes the server's limit for the one statement" do
    alias SelectoDBMariaDB.{Adapter, Session}

    opts = Session.timed(self(), [timeout: 5_000], true)

    assert Adapter.statement("UPDATE t SET a = 1", opts) =~
             ~r/, max_statement_time=(4\.\d{3}|5\.000) FOR UPDATE/

    assert Adapter.statement("SELECT 1",
             selecto_deadline: System.monotonic_time(:millisecond) - 1
           ) =~
             ", max_statement_time=0.001 FOR SELECT"

    refute Adapter.statement("SELECT 1", timeout: 5_000) =~ "max_statement_time"

    assert Session.timed(self(), [], true)[:timeout] == 15_000
    assert Session.timed(%DBConnection{}, [], true) == []
    assert Session.timed(self(), [timeout: :infinity], true) == [timeout: :infinity]
  end

  test "the adapter declares its timeout and refuses to guess a transaction" do
    alias SelectoDBMariaDB.Adapter

    assert Adapter.supports?(:execute_timeout)
    refute Adapter.in_transaction?(self())
    refute Adapter.in_transaction?(:pool)
    refute Adapter.in_transaction?(%{adapter: Adapter, connection: self()})
  end
end
