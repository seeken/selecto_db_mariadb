defmodule SelectoDBMariaDB.ElapsedZoneIntegrationTest do
  @moduledoc """
  Elapsed time from or to a date or a time without a zone depends on the zone of the
  query. MariaDB is not asked about zones, so it is refused in any other than UTC.
  """
  use ExUnit.Case, async: false

  alias SelectoDBMariaDB.Adapter, as: Adapter

  @moduletag :requires_db
  @moduletag :mariadb
  @denver "America/Denver"

  # 8 March 2026 had 23 hours in Denver. Each pair is that day: as dates, as times
  # without a zone, and as the instants at which it started and ended.
  setup do
    {:ok, connection} =
      MyXQL.start_link(
        hostname: System.fetch_env!("SELECTO_MARIADB_HOST"),
        port: System.fetch_env!("SELECTO_MARIADB_PORT") |> String.to_integer(),
        username: System.get_env("SELECTO_MARIADB_USER", "root"),
        password: System.fetch_env!("SELECTO_MARIADB_PASSWORD"),
        database: System.get_env("SELECTO_MARIADB_DATABASE", "selecto_test"),
        pool_size: 1
      )

    for statement <- [
          "CREATE TEMPORARY TABLE elapsed_zones (id INT PRIMARY KEY, tenant_id INT, day_1 DATE, " <>
            "day_2 DATE, wall_1 DATETIME(6), wall_2 DATETIME(6), moment_1 DATETIME(6), " <>
            "moment_2 DATETIME(6))",
          "INSERT INTO elapsed_zones VALUES (1, 7, '2026-03-08', '2026-03-09', " <>
            "'2026-03-08 00:00:00', '2026-03-09 00:00:00', '2026-03-08 07:00:00', " <>
            "'2026-03-09 06:00:00'), (2, 8, '2026-01-01', '2026-02-01', '2026-01-01 00:00:00', " <>
            "'2026-02-01 00:00:00', '2026-01-01 00:00:00', '2026-02-01 00:00:00')"
        ],
        do: MyXQL.query!(connection, statement, [], query_type: :text)

    types = %{day: :date, wall: :naive_datetime, moment: :utc_datetime}

    columns =
      for {name, type} <- types,
          n <- 1..2,
          into: %{id: %{type: :integer}, tenant_id: %{type: :integer}},
          do: {:"#{name}_#{n}", %{type: type}}

    domain = %{
      name: "Elapsed zones",
      source: %{
        source_table: "elapsed_zones",
        primary_key: :id,
        tenant_field: :tenant_id,
        fields: Map.keys(columns),
        redact_fields: [],
        columns: columns,
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }

    query =
      domain
      |> Selecto.configure!(Selecto.Runtime.Context.new(Adapter, connection), adapter: Adapter)
      |> Selecto.with_tenant(%{tenant_id: 7, tenant_field: "tenant_id"})

    %{query: query}
  end

  for zone <- [nil, "UTC", "Etc/UTC"] do
    test "is counted in #{zone || "a query without a zone"}", %{query: query} do
      zone = unquote(zone)
      assert hours(query, zone, field("day_1"), field("day_2")) == 24.0
      assert hours(query, zone, field("wall_1"), field("wall_2")) == 24.0
      assert hours(query, zone, field("wall_1"), field("moment_2")) == 30.0
      assert hours(query, zone, field("moment_1"), field("moment_2")) == 23.0
    end
  end

  test "is refused in another zone, except between two instants", %{query: query} do
    for operation <- ["hours_between", "fractional_days_between"],
        {from, to} <- [
          {field("day_1"), field("day_2")},
          {field("wall_1"), field("wall_2")},
          {field("day_1"), field("moment_2")},
          {field("wall_1"), field("moment_2")},
          {field("moment_1"), field("wall_2")},
          {["temporal_coalesce", field("wall_1"), field("moment_1")], field("moment_2")},
          {["coalesce", field("wall_1"), field("wall_2")], field("moment_2")}
        ] do
      assert {:error, %Selecto.Error{} = error} = elapsed(query, @denver, operation, from, to),
             inspect({operation, from, to})

      assert error.details.unsupported_feature == :computed_value
    end

    assert hours(query, @denver, field("moment_1"), field("moment_2")) == 23.0
  end

  defp field(name), do: ["field", name]

  defp hours(query, zone, from, to) do
    assert {:ok, {[[hours]], _, _}} = elapsed(query, zone, "hours_between", from, to)
    hours |> to_string() |> Float.parse() |> elem(0)
  end

  defp elapsed(query, zone, operation, from, to) do
    query = if zone, do: Selecto.timezone(query, zone), else: query

    query
    |> Selecto.select([{:computed_value, [operation, from, to]}])
    |> Selecto.execute()
  end
end
