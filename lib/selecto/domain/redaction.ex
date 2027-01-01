defmodule Selecto.Domain.Redaction do
  @moduledoc false

  # Reads what a domain withholds, its `redact_fields` first. A listed name is matched to the
  # fields and columns a relation declares by its text, so an atom and a string
  # name the same field, and a name nothing declares is an error: it would
  # withhold nothing while its author believes it does.
  #
  # A relation's own `redact_fields` withhold on every path that reaches it. The
  # domain's own name fields of the root source, which are merged into it, or the
  # path of a joined field (`"buyer.email"`), which withholds that path only: a
  # reader that knows the path asks `at/3`, and a domain rooted at a joined
  # relation carries the entries below it (`below/2`).
  #
  # A `hidden`, `internal` or `redacted` mark in the domain's own `columns` is such an
  # entry too: `names/1` has both.
  #
  # `hidden_fields` belongs to the source or a schema. The interfaces built on
  # the domain leave its fields out there; a host's own query still reads them.
  # Nothing reads a list beside the source, so a domain that has one is refused.

  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.ContractExport

  @doc """
  The domain with every name listed for a relation merged into it and spelled
  as declared. The paths of joined fields stay in the domain's own list.
  """
  @spec normalize(term()) :: {:ok, term()} | {:error, [tuple()]}
  def normalize(domain) when is_map(domain) do
    {additions, errors} = root_additions(domain)

    {source, source_errors} =
      normalize_relation(Core.map_value(domain, :source), :source, additions)

    {schemas, schema_errors} = normalize_schemas(Core.map_value(domain, :schemas))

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

  @doc """
  Whether `path`, the keys from the domain down, is a list that withholds fields:
  the domain's `redact_fields`, or the `redact_fields` or `hidden_fields` of the
  source or of a schema.
  """
  @spec list?([term()]) :: boolean()
  def list?(path) do
    case Enum.map(path, &if(name?(&1), do: to_string(&1), else: &1)) do
      ["redact_fields"] -> true
      ["source", key] -> key in ["redact_fields", "hidden_fields"]
      ["schemas", _name, key] -> key in ["redact_fields", "hidden_fields"]
      _path -> false
    end
  end

  @doc """
  What the domain's own part withholds, as its author wrote it: the names in
  `redact_fields`, and those with a `hidden`, `internal` or `redacted` mark in `columns`.
  """
  @spec names(term()) :: [term()]
  def names(domain) when is_map(domain),
    do: union(Core.map_value(domain, :redact_fields), marked(domain))

  def names(_domain), do: []

  defp marked(domain) do
    case Core.map_value(domain, :columns) do
      columns when is_map(columns) ->
        for {name, column} <- columns,
            is_map(column),
            ContractExport.withheld_mark?(column),
            do: name

      _columns ->
        []
    end
  end

  @doc "The names of both lists, each once."
  @spec union(term(), term()) :: [term()]
  def union(base, added), do: Enum.uniq(List.wrap(base) ++ List.wrap(added))

  @doc "The errors of the names that the domain withholds."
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
    own =
      for name <- ContractExport.redacted_fields(Core.map_value(domain, :source)),
          name?(name),
          do: to_string(name)

    MapSet.union(listed_root_fields(domain), MapSet.new(own))
  end

  def root_fields(_domain), do: MapSet.new([], & &1)

  @doc "The names that the domain's own list gives without a path, as text."
  @spec listed_root_fields(map()) :: MapSet.t(String.t())
  def listed_root_fields(domain),
    do: for(name <- names(domain), name?(name), into: MapSet.new(), do: to_string(name))

  @doc """
  The names the domain's own list withholds on `path`, a list of associations
  from the root source, as text. The names the relation itself withholds are not
  among them.
  """
  @spec names_at(term(), [atom() | String.t()]) :: [String.t()]
  def names_at(domain, path) do
    case path_entries(domain) do
      [] ->
        []

      entries ->
        path = expand(domain, path)
        for %{path: ^path, field: field} <- entries, uniq: true, do: field
    end
  end

  @doc "The relation at `path`, withholding what the domain withholds there too."
  @spec at(term(), [atom() | String.t()], term()) :: term()
  def at(domain, path, relation) when is_map(relation) do
    case names_at(domain, path) do
      [] ->
        relation

      names ->
        listed = List.wrap(Core.map_value(relation, :redact_fields))

        fields =
          Enum.flat_map(names, fn name ->
            case declared(relation, name) do
              {:ok, field} -> [field]
              :error -> []
            end
          end)

        replace(relation, :redact_fields, Enum.uniq(listed ++ fields))
    end
  end

  def at(_domain, _path, relation), do: relation

  @doc "The relation that a path of association names reaches; `[]` is the source."
  @spec relation(term(), [atom() | String.t()]) :: {:ok, term()} | :error
  def relation(domain, path) do
    with {:ok, _hops, relation} <- walk(domain, Core.map_value(domain, :source), path),
         do: {:ok, relation}
  end

  @doc "Whether the domain's own list withholds `field`, a full path."
  @spec withheld?(term(), String.t()) :: boolean()
  def withheld?(domain, field) when is_binary(field) do
    {path, [name]} = field |> String.split(".") |> Enum.split(-1)
    path != [] and name in names_at(domain, path)
  end

  @doc """
  The `redact_fields` for the domain rooted at `path`: what this one withholds
  there and below, as seen from that relation.
  """
  @spec below(term(), [atom() | String.t()]) :: [String.t()]
  def below(domain, path) do
    case path_entries(domain) do
      [] ->
        []

      entries ->
        path = expand(domain, path)
        size = length(path)

        for %{path: entry, field: field} <- entries, Enum.take(entry, size) == path do
          Enum.join(Enum.drop(entry, size) ++ [field], ".")
        end
    end
  end

  @doc """
  Every name under which an interface may list a field withheld on a path: the
  path itself and, where that is no path of its own, the schema id
  (`"orders.title"`) in its place.
  """
  @spec listed_names(term()) :: MapSet.t(String.t())
  def listed_names(domain) do
    case path_entries(domain) do
      [] ->
        MapSet.new()

      entries ->
        associations = domain |> Core.map_value(:source) |> Core.map_value(:associations)

        for %{path: path, hops: hops, field: field} <- entries,
            schema = hops |> List.last() |> elem(1) |> to_string(),
            written = Enum.map(hops, &elem(&1, 0)),
            prefix <- [
              Enum.join(path, "."),
              Enum.join(written, ".")
              | Enum.reject([schema], &entry(associations, &1))
            ],
            into: MapSet.new(),
            do: "#{prefix}.#{field}"
    end
  end

  @doc """
  The entries that name a joined field: its `path` from the root (an Ecto
  `through` list written out), its `field`, and the associations walked, each
  with the key of the schema it reaches.
  """
  @spec path_entries(term()) :: [map()]
  def path_entries(domain) when is_map(domain) do
    for name <- names(domain),
        name?(name),
        text = to_string(name),
        String.contains?(text, "."),
        {:ok, {path, hops}, field} <- [target(domain, name)] do
      %{path: expand(domain, path), hops: hops, field: to_string(field)}
    end
  end

  def path_entries(_domain), do: []

  # The associations of `path`, a `through` list as the ones it goes through: the
  # same rows under another name.
  defp expand(domain, path), do: expand(domain, Core.map_value(domain, :source), path)

  defp expand(_domain, _relation, []), do: []

  defp expand(domain, relation, [name | rest]) do
    name = to_string(name)
    association = entry(Core.map_value(relation, :associations), name)

    schema =
      case schema(domain, Core.map_value(association, :queryable) || name) do
        {:ok, _key, schema} -> schema
        :error -> nil
      end

    names =
      case Core.map_value(association, :through) do
        [_ | _] = through -> Enum.map(through, &to_string/1)
        _direct -> [name]
      end

    names ++ expand(domain, schema, rest)
  end

  defp misplaced_hidden_fields(domain) do
    if is_map_key(domain, :hidden_fields) or is_map_key(domain, "hidden_fields"),
      do: [{:hidden_fields_misplaced, :domain}],
      else: []
  end

  # The domain's own entries for the root source, and the errors of all.
  defp root_additions(domain) do
    domain
    |> names()
    |> Enum.reduce({[], []}, fn name, {additions, errors} ->
      case target(domain, name) do
        {:ok, :source, field} -> {additions ++ [field], errors}
        {:ok, _path, _field} -> {additions, errors}
        {:error, error} -> {additions, errors ++ [error]}
      end
    end)
  end

  # The field an entry names: `:source` or the path to its relation, and the
  # field as that relation spells it.
  defp target(domain, name) do
    source = Core.map_value(domain, :source)

    with true <- name?(name),
         :error <- declared(source, name),
         {path, [field]} when path != [] <-
           name |> to_string() |> String.split(".") |> Enum.split(-1),
         {:ok, hops, schema} <- walk(domain, source, path),
         {:ok, field} <- declared(schema, field) do
      {:ok, {path, hops}, field}
    else
      {:ok, field} -> {:ok, :source, field}
      _unknown -> {:error, unknown(domain, name)}
    end
  end

  # A schema's id is no path: a reader who writes it means the relation.
  defp unknown(domain, name) do
    with true <- name?(name),
         [id, field] <- name |> to_string() |> String.split("."),
         {:ok, _key, schema} <- schema(domain, id),
         {:ok, _field} <- declared(schema, field) do
      {:redact_field_schema, {id, field}}
    else
      _unknown -> {:redact_field_unknown, {:domain, name}}
    end
  end

  # The relation a path of association names leads to, and the key of each
  # schema on the way.
  defp walk(domain, relation, path, hops \\ [])
  defp walk(_domain, relation, [], hops), do: {:ok, Enum.reverse(hops), relation}

  defp walk(domain, relation, [name | rest], hops) do
    with association when is_map(association) <-
           entry(Core.map_value(relation, :associations), name),
         {:ok, key, schema} <- schema(domain, Core.map_value(association, :queryable) || name) do
      walk(domain, schema, rest, [{name, key} | hops])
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

  defp normalize_schemas(schemas) when is_map(schemas) do
    Enum.reduce(schemas, {schemas, []}, fn {key, schema}, {acc, errors} ->
      {schema, new} = normalize_relation(schema, key, [])
      {Map.put(acc, key, schema), errors ++ new}
    end)
  end

  defp normalize_schemas(schemas), do: {schemas, []}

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
