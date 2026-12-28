defmodule Selecto.DomainRegistryTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain.{Ref, Registry, RegistryError}
  alias Selecto.Domain.V3.Decode

  defmodule OrdersRegistry do
    @behaviour Registry

    @impl true
    def fetch(id, context) when id in ["orders", :orders] do
      if Map.get(context, :allowed, true) do
        {:ok, Selecto.DomainRegistryTest.domain(), %{source: :test_registry}}
      else
        {:error, :forbidden}
      end
    end

    def fetch(_id, _context), do: {:error, :not_found}
  end

  defmodule GeneratedDomain do
    use Registry, id: "generated"

    def domain, do: Selecto.DomainRegistryTest.domain("generated")
  end

  defmodule BareMapRegistry do
    @behaviour Registry
    @impl true
    def fetch(_id, _context), do: Selecto.DomainRegistryTest.domain()
  end

  defmodule InvalidDomainRegistry do
    @behaviour Registry
    @impl true
    def fetch(_id, _context), do: {:ok, %{"schema_version" => 3, "name" => "invalid"}}
  end

  defmodule AssociatedDomainRegistry do
    use Registry, id: "associated_orders"

    def domain do
      Selecto.DomainRegistryTest.domain("associated_orders")
      |> put_in(["source", "columns"], %{
        "id" => %{"type" => "integer"},
        "customer_id" => %{"type" => "integer"}
      })
      |> put_in(["source", "associations"], %{
        "customer" => %{
          "to" => "customers",
          "on" => %{"customer_id" => "id"},
          "join" => "left",
          "cardinality" => "one"
        }
      })
      |> Map.put("schemas", %{
        "customers" => %{
          "source_table" => "customers",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}}
        }
      })
      |> Map.put("default_selected", ["id", "customer.name"])
    end
  end

  test "resolves a named domain with validated provenance" do
    assert {:ok, domain, %Ref{} = ref} = Registry.resolve(OrdersRegistry, "orders")
    assert domain.name == "orders"
    assert ref.id == "orders"
    assert ref.registry == OrdersRegistry
    assert ref.version == "1.0.0"
    assert ref.fingerprint == Decode.fingerprint(domain())
    assert ref.metadata == %{source: :test_registry}
  end

  test "generated single-domain registries accept atom/string identity without creating atoms" do
    assert GeneratedDomain.domain_id() == "generated"
    assert %Ref{id: "generated", registry: GeneratedDomain} = GeneratedDomain.domain_ref()
    assert {:ok, %{name: "generated"}, _ref} = Registry.resolve(GeneratedDomain, :generated)
  end

  test "generated registry ids must be stable atoms or non-empty strings" do
    assert_raise ArgumentError, ~r/non-empty atom or string/, fn ->
      Code.compile_string("""
      defmodule InvalidGeneratedDomain do
        use Selecto.Domain.Registry, id: ""
        def domain, do: %{}
      end
      """)
    end
  end

  test "portable Domain v3 validation resolves associated domains cleanly" do
    assert {:ok, domain, _ref} =
             Registry.resolve(AssociatedDomainRegistry, "associated_orders")

    assert domain.default_selected == ["id", "customer.name"]
  end

  test "unknown and forbidden domains fail closed" do
    assert {:error, %RegistryError{reason: :not_found}} =
             Registry.resolve(OrdersRegistry, "missing")

    assert {:error, %RegistryError{reason: :forbidden}} =
             Registry.resolve(OrdersRegistry, "orders", %{allowed: false})
  end

  test "bare maps and invalid domains are rejected" do
    assert {:error, %RegistryError{reason: :invalid_registry_result}} =
             Registry.resolve(BareMapRegistry, "orders")

    assert {:error, %RegistryError{reason: :invalid_domain_contract}} =
             Registry.resolve(InvalidDomainRegistry, "orders")
  end

  test "configure_registered records provenance and never permits validation bypass" do
    selecto =
      Selecto.configure_registered!("orders", :mock_connection,
        registry: OrdersRegistry,
        mode: :strict
      )

    assert Selecto.domain(selecto).name == "orders"
    assert %Ref{id: "orders", registry: OrdersRegistry} = Selecto.domain_ref(selecto)

    assert_raise ArgumentError, ~r/require validation/, fn ->
      Selecto.configure_registered!("orders", :mock_connection,
        registry: OrdersRegistry,
        validate: false
      )
    end
  end

  test "configure_registered accepts an opaque ref and rejects registry substitution" do
    ref = Ref.new("orders", OrdersRegistry)
    assert %Selecto{} = Selecto.configure_registered!(ref, :mock_connection)

    assert_raise ArgumentError, ~r/does not match/, fn ->
      Selecto.configure_registered!(ref, :mock_connection, registry: GeneratedDomain)
    end
  end

  def domain(name \\ "orders") do
    %{
      "schema_version" => 3,
      "domain_version" => "1.0.0",
      "name" => name,
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{"id" => %{"type" => "integer"}}
      }
    }
  end
end
