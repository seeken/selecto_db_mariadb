defmodule CoreFixesMariadbTest do
  use ExUnit.Case, async: true
  alias SelectoDBMariaDB.Adapter, as: Adapter

  defp domain(type, extra \\ %{}) do
    %{
      name: "Clock fixes",
      source: %{
        source_table: "fix_events",
        primary_key: :id,
        fields: [:id, :at, :age],
        associations: %{},
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          at: Map.merge(%{type: type}, extra),
          age: %{
            type: :integer,
            computed: %{kind: :expression, expression: ["days_between", ["field", "at"], ["now"]]}
          }
        }
      },
      schemas: %{},
      joins: %{}
    }
  end

  defp base(conn, domain) do
    Selecto.configure!(domain, Selecto.Runtime.Context.new(Adapter, conn), adapter: Adapter)
  end

  test "period casts bind offset-free datetime text" do
    q =
      base(:compile_only, domain(:utc_datetime))
      |> Selecto.timezone("Etc/UTC")
      |> Selecto.select(["id"])
      |> Selecto.filter([Selecto.Expr.on("at", "2026-03-15")])

    {sql, _, params} = Selecto.gen_sql(q, [])
    assert sql =~ "AS DATETIME"
    assert params == ["2026-03-15 00:00:00", "2026-03-16 00:00:00"]
  end

  test "hours between dates are counted in UTC, and refused in another zone" do
    query =
      :compile_only
      |> base(domain(:date))
      |> Selecto.select([
        {:computed_value,
         ["hours_between", ["field", "at"], ["cast", ["literal", "2026-03-09", "string"], "date"]]}
      ])

    for query <- [query, Selecto.timezone(query, "UTC")] do
      {sql, _, _} = Selecto.gen_sql(query, [])
      assert sql =~ "TIMESTAMPDIFF"
    end

    refused =
      assert_raise Selecto.Builder.ScopeRefusal, fn ->
        query |> Selecto.timezone("America/Denver") |> Selecto.gen_sql([])
      end

    assert refused.error.details.unsupported_feature == :computed_value
  end
end
