defmodule Selecto.Domain.WriteScope do
  @moduledoc false

  alias Selecto.Domain.Contract.Shared.Core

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
  # The domain with `fields` taken from the list.
  @spec keep(map(), [String.t()]) :: map()
  def keep(domain, fields) do
    with writes when is_map(writes) <- Core.map_value(domain, :writes),
         section when not is_nil(section) <- Enum.find([:scopes, :scope], &has?(writes, &1)),
         scope when is_map(scope) <- Core.map_value(writes, section),
         [_ | _] = listed <- Core.map_value(scope, :may_leave),
         left = Enum.reject(listed, &(name(&1) in fields)),
         true <- left != listed do
      scope =
        if left == [],
          do: Map.drop(scope, [:may_leave, "may_leave"]),
          else: put(scope, :may_leave, left)

      put(domain, :writes, put(writes, section, scope))
    else
      _unlisted -> domain
    end
  end

  defp has?(map, key), do: not is_nil(Core.map_value(map, key))

  defp put(map, key, value),
    do: Map.put(map, if(Map.has_key?(map, key), do: key, else: Atom.to_string(key)), value)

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
