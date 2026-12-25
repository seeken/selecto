defmodule Selecto.Domain.WriteScope do
  @moduledoc false

  alias Selecto.Domain.Contract.Shared.Core

  @doc false
  @spec tenant_required(term()) :: :ok | {:error, String.t()}
  def tenant_required(tenant) when is_map(tenant) do
    if Map.get(tenant, :required, true) == true and Map.get(tenant, "required", true) == true,
      do: :ok,
      else: {:error, "Set writes.scope.tenant.required to true or leave it out."}
  end

  def tenant_required(_tenant), do: :ok

  @doc false
  def validate_requirements(writes) do
    Enum.reduce_while([:scope, :scopes], :ok, fn key, :ok ->
      case writes |> Core.map_value(key) |> Core.map_value(:tenant) |> tenant_required() do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc false
  # The fields of `writes.scope.may_leave`, by name. A required condition that reads
  # no other field chooses the rows of an update, and does not bind them afterwards.
  @spec may_leave(term(), term()) :: {:ok, [String.t()]} | {:error, String.t()}
  def may_leave(scope, source) do
    case Core.fetch_map_value(scope, :may_leave) do
      :__missing__ -> {:ok, []}
      fields -> check(fields, scope, source)
    end
  end

  @doc false
  # The same for a domain whose contract is not at hand. A list that isn't valid
  # frees no field.
  @spec may_leave(term()) :: [String.t()]
  def may_leave(domain) do
    writes = Core.map_value(domain, :writes)
    scope = Core.map_value(writes, :scopes) || Core.map_value(writes, :scope)

    case may_leave(scope, Core.map_value(domain, :source)) do
      {:ok, fields} -> fields
      {:error, _message} -> []
    end
  end

  @doc false
  # `writes.scope.shared`: all tenants share the table, so a write that a tenant is
  # bound to may change it without a tenant condition. A domain that names a tenant
  # of its rows, or requires one, cannot say so.
  @spec shared(term()) :: {:ok, boolean()} | {:error, String.t()}
  def shared(domain) do
    writes = Core.map_value(domain, :writes)
    scopes = Enum.map([:scopes, :scope], &Core.map_value(writes, &1))

    marks =
      for scope <- scopes,
          (mark = Core.fetch_map_value(scope, :shared)) != :__missing__,
          do: mark

    cond do
      marks == [] ->
        {:ok, false}

      Enum.any?(marks, &(&1 != true)) ->
        {:error, "writes.scope.shared can only be true"}

      tenant_declared?(domain, scopes) ->
        {:error,
         "writes.scope.shared cannot stand beside source.tenant_field, writes.scope.tenant " <>
           "or tenant_required"}

      true ->
        {:ok, true}
    end
  end

  defp tenant_declared?(domain, scopes) do
    not is_nil(domain |> Core.map_value(:source) |> Core.map_value(:tenant_field)) or
      Enum.any?(scopes, &(not is_nil(Core.map_value(&1, :tenant)))) or
      Selecto.Tenant.domain_requirement(domain) == {:ok, true}
  end

  defp check([_ | _] = fields, scope, source) do
    names = if List.improper?(fields), do: [nil], else: Enum.map(fields, &name/1)
    declared = source |> Core.relation_fields() |> Enum.map(&to_string/1)
    tenant = Core.map_value(scope, :tenant)

    tenants =
      Enum.map(
        [
          Core.map_value(source, :tenant_field),
          Core.map_value(tenant, :field),
          Core.map_value(tenant, :tenant_field)
        ],
        &name/1
      )

    cond do
      nil in names or names != Enum.uniq(names) or names -- declared != [] ->
        {:error, "writes.scope.may_leave must be a list of distinct fields of the source"}

      Enum.any?(names, &(&1 in tenants)) ->
        {:error, "writes.scope.may_leave cannot name a tenant field"}

      true ->
        {:ok, names}
    end
  end

  defp check(_fields, _scope, _source),
    do: {:error, "writes.scope.may_leave must be a non-empty list of fields of the source"}

  defp name(field) when is_binary(field), do: field

  defp name(field) when is_atom(field) and field not in [nil, true, false],
    do: Atom.to_string(field)

  defp name(_field), do: nil
end
