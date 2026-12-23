defmodule Selecto.Domain.Redaction do
  @moduledoc false

  # Reads the `redact_fields` of a domain. A listed name is matched to the
  # fields and columns a relation declares by its text, so an atom and a string
  # name the same field, and a name nothing declares is an error: it would
  # withhold nothing while its author believes it does.
  #
  # The domain's own `redact_fields` names fields of the root source, or
  # `"association.field"` for a field of a joined schema. It is merged into the
  # relation it names, which is where every reader looks.
  #
  # `hidden_fields` belongs to the source or a schema. The interfaces built on
  # the domain leave its fields out there; a host's own query still reads them.
  # Nothing reads a list beside the source, so a domain that has one is refused.

  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.ContractExport

  @doc "The domain with every listed name merged into its relation and spelled as declared."
  @spec normalize(term()) :: {:ok, term()} | {:error, [tuple()]}
  def normalize(domain) when is_map(domain) do
    {additions, errors} = domain_additions(domain)

    {source, source_errors} =
      normalize_relation(
        Core.map_value(domain, :source),
        :source,
        Map.get(additions, :source, [])
      )

    {schemas, schema_errors} = normalize_schemas(Core.map_value(domain, :schemas), additions)

    case errors ++ misplaced_hidden_fields(domain) ++ source_errors ++ schema_errors do
      [] -> {:ok, domain |> replace(:source, source) |> replace(:schemas, schemas)}
      errors -> {:error, errors}
    end
  end

  def normalize(domain), do: {:ok, domain}

  @spec normalize!(term()) :: term()
  def normalize!(domain) do
    case normalize(domain) do
      {:ok, domain} ->
        domain

      {:error, errors} ->
        raise Selecto.DomainValidator.ValidationError,
          message: Selecto.DomainValidator.format_errors(errors),
          errors: errors
    end
  end

  @doc "The errors of the domain's `redact_fields` entries."
  @spec errors(term()) :: [tuple()]
  def errors(domain) do
    case normalize(domain) do
      {:ok, _domain} -> []
      {:error, errors} -> errors
    end
  end

  @doc """
  The names the root source withholds, as text: its own and those the domain
  lists for it. A name nothing declares is kept, which withholds nothing more.
  """
  @spec root_fields(term()) :: MapSet.t(String.t())
  def root_fields(domain) when is_map(domain) do
    listed =
      for name <- listed(domain), name?(name), text = to_string(name), do: text

    own =
      for name <- ContractExport.redacted_fields(Core.map_value(domain, :source)),
          name?(name),
          do: to_string(name)

    MapSet.new(listed ++ own)
  end

  def root_fields(_domain), do: MapSet.new()

  defp misplaced_hidden_fields(domain) do
    if is_map_key(domain, :hidden_fields) or is_map_key(domain, "hidden_fields"),
      do: [{:hidden_fields_misplaced, :domain}],
      else: []
  end

  # The domain's own entries by the relation they name.
  defp domain_additions(domain) do
    domain
    |> listed()
    |> Enum.reduce({%{}, []}, fn name, {additions, errors} ->
      case target(domain, name) do
        {:ok, relation, field} ->
          {Map.update(additions, relation, [field], &(&1 ++ [field])), errors}

        :error ->
          {additions, errors ++ [{:redact_field_unknown, {:domain, name}}]}
      end
    end)
  end

  defp target(domain, name) do
    source = Core.map_value(domain, :source)

    with true <- name?(name),
         :error <- declared(source, name),
         {path, [field]} when path != [] <-
           name |> to_string() |> String.split(".") |> Enum.split(-1),
         {:ok, key, schema} <- schema_at(domain, source, path),
         {:ok, field} <- declared(schema, field) do
      {:ok, {:schema, key}, field}
    else
      {:ok, field} -> {:ok, :source, field}
      _unknown -> :error
    end
  end

  # The schema a path of association names leads to; one name may also be the
  # schema's own key.
  defp schema_at(domain, source, path) do
    case walk(domain, source, path) do
      {:ok, _key, _schema} = found -> found
      :error when length(path) == 1 -> schema(domain, hd(path))
      :error -> :error
    end
  end

  defp walk(domain, relation, [name | rest]) do
    with association when is_map(association) <-
           entry(Core.map_value(relation, :associations), name),
         {:ok, key, schema} <- schema(domain, Core.map_value(association, :queryable) || name) do
      if rest == [], do: {:ok, key, schema}, else: walk(domain, schema, rest)
    else
      _missing -> :error
    end
  end

  defp schema(domain, name) do
    schemas = Core.map_value(domain, :schemas)

    with true <- is_map(schemas) and name?(name),
         {key, schema} when is_map(schema) <-
           Enum.find(schemas, fn {key, _schema} -> to_string(key) == to_string(name) end) do
      {:ok, key, schema}
    else
      _missing -> :error
    end
  end

  defp entry(map, name) when is_map(map),
    do: Enum.find_value(map, fn {key, value} -> if to_string(key) == name, do: value end)

  defp entry(_map, _name), do: nil

  defp normalize_schemas(schemas, additions) when is_map(schemas) do
    Enum.reduce(schemas, {schemas, []}, fn {key, schema}, {acc, errors} ->
      {schema, new} =
        normalize_relation(schema, key, Map.get(additions, {:schema, key}, []))

      {Map.put(acc, key, schema), errors ++ new}
    end)
  end

  defp normalize_schemas(schemas, _additions), do: {schemas, []}

  defp normalize_relation(relation, id, additions)
       when is_map(relation) and not is_struct(relation) do
    authored = List.wrap(Core.map_value(relation, :redact_fields))

    {names, errors} =
      Enum.reduce(authored, {[], []}, fn name, {names, errors} ->
        case declared(relation, name) do
          {:ok, field} -> {names ++ [field], errors}
          :error -> {names, errors ++ [{:redact_field_unknown, {id, name}}]}
        end
      end)

    names = Enum.uniq(names ++ additions)
    {if(names == authored, do: relation, else: replace(relation, :redact_fields, names)), errors}
  end

  defp normalize_relation(relation, _id, _additions), do: {relation, []}

  defp declared(relation, name) when is_map(relation) do
    if name?(name) do
      columns = Core.map_value(relation, :columns)
      columns = if is_map(columns), do: Map.keys(columns), else: []
      fields = List.wrap(Core.map_value(relation, :fields))
      text = to_string(name)

      case Enum.find(fields ++ columns, &(name?(&1) and to_string(&1) == text)) do
        nil -> :error
        field -> {:ok, field}
      end
    else
      :error
    end
  end

  defp declared(_relation, _name), do: :error

  defp listed(domain), do: List.wrap(Core.map_value(domain, :redact_fields))

  defp name?(name), do: is_binary(name) or (is_atom(name) and name not in [nil, true, false])

  # Keeps the spelling of a key that is already there.
  defp replace(map, _key, nil), do: map

  defp replace(map, key, value) do
    text = Atom.to_string(key)

    if is_map_key(map, text) and not is_map_key(map, key),
      do: Map.put(map, text, value),
      else: Map.put(map, key, value)
  end
end
