defmodule Selecto.TenantPrefixTest do
  use ExUnit.Case, async: true

  defmodule Unsupported do
    def supports?(_), do: false
    def prepare_read(_, _), do: raise("must refuse before adapter preparation")
  end

  defp query do
    %Selecto{
      adapter: Unsupported,
      connection: :unused,
      domain: %{
        source: %{
          source_table: "prefix_rows",
          fields: [:id],
          columns: %{id: %{type: :integer}},
          primary_key: :id,
          associations: %{}
        },
        schemas: %{},
        joins: %{}
      },
      set: %{selected: ["id"], filtered: [], required_filters: [], group_by: [], order_by: []},
      config: %{source: %{source_table: "prefix_rows"}, columns: %{}, joins: %{}}
    }
  end

  test "adapters without prefix capability refuse before adapter preparation" do
    q = Selecto.with_tenant(query(), %{prefix: "tenant_a"})
    assert {:error, %{code: :unsupported_feature}} = Selecto.Executor.prepare_read(q)
  end

  test "identifier grammar is exactly the Perl ASCII grammar" do
    for prefix <- ["a", "_a", "Tenant_A42"] do
      assert :ok = Selecto.Tenant.Prefix.identifier(prefix)
    end

    for prefix <- ["", "a.b", "a-b", "1a", "a\n", "å", "a\"b", :tenant_a, 1] do
      assert {:error, %{code: :invalid_identifier}} = Selecto.Tenant.Prefix.identifier(prefix)
    end
  end

  test "explicit prefix cannot clear or substitute attached identity" do
    q = Selecto.with_tenant(query(), %{prefix: "tenant_a"})
    assert {:error, %{code: :invalid_identifier}} = Selecto.execute(q, prefix: nil)
    assert {:error, %{code: :tenant_prefix_mismatch}} = Selecto.execute(q, prefix: "tenant_b")

    assert {:error, %{code: :invalid_tenant_context}} =
             Selecto.execute(query(), prefix: "tenant_a")
  end

  test "providers refuse routing metadata before invoking host callbacks" do
    q = Selecto.with_tenant(query(), %{prefix: "tenant_a"})

    assert {:error, %{code: :unsupported_feature}} =
             Selecto.Configuration.Provider.invoke(q, :execute, [[]])
  end

  test "host context metadata is not routing authority" do
    assert :ok = Selecto.Tenant.Prefix.write_inputs(context: %{actor_id: 1, prefix: "SKU-"})
    assert :ok = Selecto.Tenant.Prefix.write_inputs(context: %{"prefix" => "SKU-"})
  end

  test "write context normalization cannot silently discard a prefix" do
    for prefix <- ["tenant_a", false, ""] do
      context = SelectoUpdato.Tenant.normalize_context(%{prefix: prefix})
      assert context.prefix == prefix

      assert {:error, %Selecto.Error{type: :unsupported_feature}} =
               Selecto.Tenant.Prefix.write_inputs(tenant: context)
    end

    assert {:error, %{code: :unsupported_feature}} =
             Selecto.Tenant.Prefix.write_inputs(context: %{"tenant" => %{"prefix" => "tenant_a"}})
  end
end
