defmodule Selecto.WriteParentTenantsTest do
  use ExUnit.Case, async: true

  alias Selecto.Write.{Command, ParentTenants}

  @uuid "0B8F5C1E-7C1D-4F6A-9B1E-2D3C4B5A6978"

  test "a child names its parent's tenant, as the caller writes it or as the database does" do
    stored = @uuid |> String.replace("-", "") |> Base.decode16!()

    for {assigned, value} <- [
          {7, 7},
          {"7", 7},
          {@uuid, stored},
          {String.downcase(@uuid), @uuid},
          # A preview does not know the value.
          {7, {:generated, "root", "root", "tenant_id"}}
        ] do
      assert {:ok, %{predicate: nil}} =
               ParentTenants.bind(line(:insert, assigned), [{"org", value}])
    end
  end

  test "another tenant, one in other letters and an unknown value are refused" do
    for {assigned, value} <- [{8, 7}, {"ACME", "acme"}, {nil, 7}, {"07", 7}] do
      assert {:error, %{type: :tenant_mismatch}} =
               ParentTenants.bind(line(:insert, assigned), [{"org", value}])
    end

    computed = %{line(:update, 7) | assignments: [%{field: "org", value: {:field, "other"}}]}
    assert {:error, %{type: :tenant_mismatch}} = ParentTenants.bind(computed, [{"org", 7}])
  end

  test "no tenant in the new row or in the parent is refused" do
    none = %{line(:insert, 7) | assignments: []}
    assert {:error, %{type: :missing_tenant_scope}} = ParentTenants.bind(none, [{"org", 7}])

    for operation <- [:insert, :update, :delete] do
      assert {:error, %{type: :missing_tenant_scope}} =
               ParentTenants.bind(line(operation, 7), [{"org", nil}])
    end

    assert {:error, %{type: :missing_tenant_scope}} =
             ParentTenants.narrow({:eq, {:field, "order_id"}, {:literal, 1}}, [{"org", nil}], "l")
  end

  test "a change and a delete reach the rows of the tenant only" do
    for operation <- [:update, :delete] do
      command = %{line(operation, 7) | predicate: {:eq, {:field, "id"}, {:literal, 1}}}

      assert {:ok, %{predicate: {:and, [_id, {:eq, {:field, "org"}, {:literal, 7}}]}}} =
               ParentTenants.bind(command, [{"org", 7}])
    end
  end

  defp line(operation, tenant) do
    %Command{
      operation: operation,
      relation: "lines",
      assignments: [%{field: "org", value: {:literal, tenant}}]
    }
  end
end
