defmodule Selecto.Write.GraphTenantLimitsTest do
  # Which limits of a graph's root its children are held to.
  use ExUnit.Case, async: true

  alias SelectoUpdato.PortableCommand

  @columns ["tenant_id", "parent_id"]

  defp carry(limits, fields, declared) do
    [tenant | scope] = declared ++ [nil]

    contract = %{
      source: %{fields: fields, tenant_field: tenant},
      scope: %{tenant: %{field: List.first(scope)}}
    }

    PortableCommand.carry_tenant_limits({@columns, limits}, contract)
  end

  test "a limit holds for the child's column of the same name, declared or not" do
    limits = [{"tenant_id", {:in, [7, 8]}}, {:not, {"tenant_id", 7}}, {"parent_id", 3}]

    assert carry(limits, [:id, :tenant_id, :parent_id], [:tenant_id]) == {:ok, limits}
    assert carry(limits, [:id, :tenant_id, :parent_id], []) == {:ok, limits}
  end

  test "a limit holds for the column that the child declares in the same role" do
    either = {:or, [{"tenant_id", 7}, {:not, {"tenant_id", {:gt, 8}}}]}
    renamed = {:or, [{"org_id", 7}, {:not, {"org_id", {:gt, 8}}}]}

    assert carry([either], [:id, :org_id], [:org_id]) == {:ok, [renamed]}
    assert carry([{"parent_id", 3}], [:id, :org_id, :up], [:org_id, :up]) == {:ok, [{"up", 3}]}

    # Where it has a column of that name besides, both hold, as under a bound tenant.
    assert carry([either], [:id, :org_id, :tenant_id], [:org_id]) == {:ok, [renamed, either]}
  end

  test "a child without the column belongs to its parent" do
    assert carry([{"tenant_id", 7}], [:id], []) == {:ok, []}
    assert carry([{"tenant_id", 7}], [:id, :parent_id], [:parent_id]) == {:ok, []}
  end

  test "a limit that reads another column too cannot be carried" do
    limit = {:or, [{"tenant_id", 7}, {"id", 1}]}

    assert carry([limit], [:id, :tenant_id], [:tenant_id]) == {:error, "tenant_id"}
    assert carry([limit], [:id, :org_id], [:org_id]) == {:error, "org_id"}
    assert carry([limit], [:id], []) == {:ok, []}
  end
end
