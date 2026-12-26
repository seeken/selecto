defmodule SelectoTest.RefusedDomains do
  @moduledoc false
  # Engines over domains in which a shared table leads to a tenant's table. Such a domain does
  # not load. The builders keep to the tenant without that refusal too, as they read parts of a
  # domain that nobody loaded by themselves: a test of that configures the domain as a part.

  @codes [
    :shared_to_tenant,
    :foreign_key_tenant_scope_undeclared,
    :invalid_tenant_field,
    :invalid_relationship_ownership
  ]

  @doc "Asserts that the domain does not load, and gives the engine of the part."
  def refused!(domain, connection, options \\ []) do
    case Selecto.configure(domain, connection, options) do
      {:error, %Selecto.Error{code: code}} when code in @codes ->
        Selecto.configure_part!(domain, connection, options)

      other ->
        raise ExUnit.AssertionError, "expected an unsafe domain, got: #{inspect(other)}"
    end
  end

  @doc "The engine of a domain that loads, or that does not only because of such a path."
  def configure!(domain, connection, options \\ []) do
    case Selecto.configure(domain, connection, options) do
      {:ok, engine} ->
        engine

      {:error, %Selecto.Error{code: code}} when code in @codes ->
        refused!(domain, connection, options)

      {:error, error} ->
        raise error
    end
  end
end
