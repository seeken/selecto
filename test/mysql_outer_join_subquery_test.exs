defmodule Selecto.MySQLOuterJoinSubqueryTest do
  @moduledoc """
  MySQL can drop the conditions of a subquery in the ON of a left join, so its SQL has
  none there that could become a semijoin. The rows are tested in `selecto_db_mysql`.
  """
  use ExUnit.Case, async: true

  for {module, name} <- [MySQL: :mysql, MariaDB: :mariadb] do
    defmodule Module.concat(__MODULE__, module) do
      def name, do: unquote(name)
      def connect(connection), do: {:ok, connection}
      def execute(_connection, _query, _params, _opts), do: {:error, :not_run}
      def placeholder(_index), do: "?"
      def quote_identifier(identifier), do: "`#{identifier}`"
      def supports?(_feature), do: false
    end
  end

  defp relation(table, fields, extra) do
    Map.merge(
      %{
        source_table: table,
        primary_key: :id,
        fields: fields,
        redact_fields: [],
        columns: Map.new(fields, &{&1, %{type: :integer}}),
        associations: %{}
      },
      extra
    )
  end

  defp sql(adapter, part_link, join_type \\ :left) do
    tenant = %{tenant_field: :tenant_id}
    label = %{queryable: :label, field: :label, owner_key: :label_id, related_key: :id}
    parts = Map.merge(%{queryable: :part, field: :parts, owner_key: :id}, part_link)

    domain = %{
      name: "Orders",
      source:
        relation(
          "orders",
          [:id, :tenant_id, :label_id],
          Map.put(tenant, :associations, %{label: label})
        ),
      schemas: %{
        label: relation("labels", [:id], %{associations: %{parts: parts}}),
        part: relation("parts", [:id, :tenant_id, :label_id], tenant),
        link: relation("links", [:id, :tenant_id, :label_id, :part_id], tenant)
      },
      joins: %{
        label: %{type: :left, name: "label", joins: %{parts: %{type: join_type, name: "parts"}}}
      }
    }

    {sql, params} =
      domain
      |> SelectoTest.RefusedDomains.refused!(:mock_connection, adapter: adapter, validate: false)
      |> Selecto.Tenant.require_tenant_filter("tenant_id", {:in, [1, 2]})
      |> Selecto.retarget("label")
      |> Selecto.select(["id", "parts.id"])
      |> Selecto.to_sql()

    {sql |> String.replace(~r/\s+/, " ") |> String.replace(~r/[`"]/, ""), List.flatten(params)}
  end

  @others [__MODULE__.MariaDB, SelectoDBPostgreSQL.Adapter]
  @direct %{related_key: :label_id}
  @bridge %{
    related_key: :id,
    through: %{table: "links", owner_key: :label_id, related_key: :part_id}
  }

  test "a list of tenants in ON is no semijoin" do
    {mysql, params} = sql(__MODULE__.MySQL, @direct)

    assert mysql =~
             "left join parts parts on parts.label_id = selecto_root.id and " <>
               "parts.tenant_id IN (SELECT /*+ NO_SEMIJOIN() */ * FROM ( select"

    for adapter <- @others do
      {sql, ^params} = sql(adapter, @direct)
      assert sql =~ "and parts.tenant_id IN ( select"
      refute sql =~ "NO_SEMIJOIN"
    end
  end

  test "a left join through a bridge filters its target in a lateral derived table" do
    {mysql, params} = sql(__MODULE__.MySQL, @bridge)

    assert mysql =~
             "left join lateral (select parts.* from (links parts_bridge inner join parts parts " <>
               "on parts_bridge.part_id = parts.id) where parts_bridge.label_id = selecto_root.id"

    assert mysql =~ "AS selecto_kept)) parts on true"
    assert length(Regex.scan(~r/NO_SEMIJOIN/, mysql)) == 2

    for adapter <- @others do
      {sql, ^params} = sql(adapter, @bridge)
      assert sql =~ "left join (links parts_bridge inner join parts parts on"
      refute sql =~ "lateral"
    end
  end

  test "an inner join keeps its subqueries as they are" do
    for link <- [@direct, @bridge] do
      {mysql, _params} = sql(__MODULE__.MySQL, link, :inner)
      assert mysql =~ "inner join parts parts on"
      refute mysql =~ "NO_SEMIJOIN"
    end
  end
end
