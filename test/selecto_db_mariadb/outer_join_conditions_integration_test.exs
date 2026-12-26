Code.require_file("test/support/refused_domains.exs", Mix.Project.deps_paths()[:selecto])

defmodule SelectoDBMariaDB.OuterJoinConditionsIntegrationTest do
  # A left join keeps the conditions of a subquery in its ON: the tenants a retarget
  # admits, a bridge's tenant and its `where`. MySQL drops them in some plans; MariaDB
  # has the same cases, so that a later server that does so fails here. The expected rows
  # come from the data, not from a second query.
  use ExUnit.Case, async: false

  alias SelectoDBMariaDB.Adapter

  @moduletag :requires_db
  @moduletag :mariadb
  @moduletag timeout: 180_000

  @through %{table: "links", owner_key: :label_id, related_key: :part_id}

  for size <- [4, 40, 300], indexed <- [false, true] do
    test "#{size} rows#{if indexed, do: ", indexed"}: a left join keeps its conditions" do
      with_database(fn conn ->
        data = load!(conn, unquote(size), unquote(indexed))

        for {name, domain, tenants, shape} <- cases() do
          # A label is of every tenant and its parts are not: such a domain does not load.
          configure =
            if shape in [:direct, :linked],
              do: &SelectoTest.RefusedDomains.refused!/3,
              else: &Selecto.configure!/3

          query = configure.(domain, conn, adapter: Adapter, validate: false)

          query =
            case tenants do
              nil -> query
              [tenant] -> Selecto.with_tenant(query, tenant)
              list -> Selecto.Tenant.require_tenant_filter(query, "tenant_id", {:in, list})
            end

          query =
            if shape in [:direct, :linked], do: Selecto.retarget(query, "label"), else: query

          {:ok, {rows, _columns, _aliases}} =
            query |> Selecto.select(["id", "parts.id"]) |> Selecto.execute()

          got = rows |> Enum.map(&List.to_tuple(Enum.to_list(&1))) |> Enum.sort()
          assert got == expected(data, shape, tenants), name
        end
      end)
    end
  end

  # {name, domain, admitted tenants, what the left join pairs}
  defp cases do
    active = Map.put(@through, :where, %{"active" => 1})

    [
      {"a bridge's where", labels(active, false), nil, :active},
      {"a bridge's where, tenant", labels(active, true), [10], :active},
      {"a tenant bridge", labels(@through, true), [10], :bridge},
      {"after a retarget, tenant", orders(nil), [10], :direct},
      {"after a retarget, tenant list", orders(nil), [10, 30], :direct},
      {"after a retarget, bridge, tenant", orders(@through), [10], :linked},
      {"after a retarget, bridge, tenant list", orders(@through), [10, 30], :linked}
    ]
  end

  defp expected(data, shape, tenants) when shape in [:active, :bridge] do
    own? = &(is_nil(tenants) or &1 in tenants)

    pairs(for({label, tenant} <- data.labels, own?.(tenant), do: label), fn label ->
      for {id, tenant, _kind} <- data.parts,
          own?.(tenant),
          _link <- links(data, label, id, own?, shape),
          do: id
    end)
  end

  defp expected(data, shape, tenants) do
    own? = &(&1 in tenants)
    labels = for {_id, tenant, label} <- data.orders, own?.(tenant), uniq: true, do: label

    pairs(labels, fn label ->
      for {id, tenant, kind} <- data.parts,
          own?.(tenant),
          _pair <-
            if(shape == :direct,
              do: List.duplicate(id, if(kind == label, do: 1, else: 0)),
              else: links(data, label, id, own?, shape)
            ),
          do: id
    end)
  end

  # A pair counts as often as the join table stores it.
  defp links(data, label, part, own?, shape) do
    Enum.filter(data.links, fn {_id, l, p, tenant, active} ->
      l == label and p == part and own?.(tenant) and (shape != :active or active == 1)
    end)
  end

  defp pairs(labels, parts) do
    labels
    |> Enum.flat_map(fn label ->
      case parts.(label) do
        [] -> [{label, nil}]
        ids -> Enum.map(ids, &{label, &1})
      end
    end)
    |> Enum.sort()
  end

  defp load!(conn, size, indexed) do
    count = max(4, div(size, 4))

    data = %{
      labels: for(x <- 1..count, do: {x, 10 + 10 * rem(x, 2)}),
      parts: for(x <- 1..size, do: {x, 10 + 10 * rem(div(x * 7, 5), 2), rem(x, 5)}),
      orders: for(x <- 1..size, do: {x, 10 + 10 * rem(x, 2), rem(x, count) + 1}),
      links:
        for x <- 1..(2 * size) do
          {x, rem(x - 1, count) + 1, rem(x * 5, size) + 1, 10 + 10 * rem(div(x * 11, 7), 2),
           rem(div(x, 3), 2)}
        end
    }

    key = &if(indexed, do: ", KEY (#{Enum.join(&1, "), KEY (")})", else: "")

    for sql <- [
          "CREATE TABLE labels (id INT PRIMARY KEY, tenant_id INT)",
          "CREATE TABLE parts (id INT PRIMARY KEY, tenant_id INT, kind INT#{key.(["tenant_id", "kind"])})",
          "CREATE TABLE orders (id INT PRIMARY KEY, tenant_id INT, label_id INT#{key.(["tenant_id", "label_id"])})",
          "CREATE TABLE links (id INT PRIMARY KEY, label_id INT, part_id INT, tenant_id INT, active INT#{key.(["label_id, part_id", "part_id", "active"])})"
        ],
        do: driver!(conn, sql)

    for {table, rows} <- data do
      values = Enum.map_join(rows, ", ", &"(#{&1 |> Tuple.to_list() |> Enum.join(", ")})")
      driver!(conn, "INSERT INTO #{table} VALUES #{values}")
      driver!(conn, "ANALYZE TABLE #{table}")
    end

    data
  end

  # A label links its parts through the bridge.
  defp labels(through, tenant?) do
    %{
      name: "Labels",
      source: relation("labels", [:id, :tenant_id], tenant?, %{parts: parts(through)}),
      schemas: schemas(tenant?),
      joins: %{parts: %{type: :left, name: "parts"}}
    }
  end

  # An order of a tenant, its label (every tenant's) and that label's parts.
  defp orders(through) do
    label = %{queryable: :label, field: :label, owner_key: :label_id, related_key: :id}

    %{
      name: "Orders",
      source: relation("orders", [:id, :tenant_id, :label_id], true, %{label: label}),
      schemas:
        Map.put(schemas(true), :label, relation("labels", [:id], false, %{parts: parts(through)})),
      joins: %{
        label: %{type: :left, name: "label", joins: %{parts: %{type: :left, name: "parts"}}}
      }
    }
  end

  defp parts(nil),
    do: %{queryable: :part, field: :parts, owner_key: :id, related_key: :kind, cardinality: :many}

  defp parts(through), do: Map.merge(parts(nil), %{related_key: :id, through: through})

  defp schemas(tenant?) do
    %{
      part: relation("parts", [:id, :tenant_id, :kind], tenant?),
      link: relation("links", [:id, :label_id, :part_id, :tenant_id, :active], tenant?)
    }
  end

  defp relation(table, fields, tenant?, associations \\ %{}) do
    relation = %{
      source_table: table,
      primary_key: :id,
      fields: fields,
      redact_fields: [],
      columns: Map.new(fields, &{&1, %{type: :integer}}),
      associations: associations
    }

    if tenant?, do: Map.put(relation, :tenant_field, :tenant_id), else: relation
  end

  defp driver!(conn, sql), do: MyXQL.query!(conn, sql, [], query_type: :text)

  defp with_database(fun) do
    {:ok, admin} = Adapter.connect(connection_options())

    database =
      "#{System.get_env("SELECTO_TEST_DATABASE_PREFIX", "selecto")}_outer_" <>
        "#{System.system_time(:microsecond)}_#{System.unique_integer([:positive])}"

    driver!(admin, "CREATE DATABASE `#{database}`")

    try do
      {:ok, conn} = Adapter.connect(Keyword.put(connection_options(), :database, database))

      try do
        fun.(conn)
      after
        Adapter.disconnect(conn)
      end
    after
      MyXQL.query(admin, "DROP DATABASE IF EXISTS `#{database}`", [], query_type: :text)
      Adapter.disconnect(admin)
    end
  end

  defp connection_options do
    [
      hostname: System.get_env("SELECTO_MARIADB_HOST", "127.0.0.1"),
      port: System.get_env("SELECTO_MARIADB_PORT", "3306") |> String.to_integer(),
      username: System.get_env("SELECTO_MARIADB_USER", "root"),
      password: System.fetch_env!("SELECTO_MARIADB_PASSWORD")
    ]
  end
end
