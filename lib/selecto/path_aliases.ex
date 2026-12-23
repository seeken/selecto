defmodule Selecto.PathAliases do
  @moduledoc """
  Short names that a domain declares for association paths.

  A joined field is named by the whole path of associations that leads to it.
  A domain may give a longer path a name of its own:

      %{
        name: "Tickets",
        source: %{...},
        schemas: %{...},
        path_aliases: %{"manager" => "assignee.manager"}
      }

  A query may then say `"manager.name"` where it would say
  `"assignee.manager.name"`, and `"manager.department.name"` for a path that goes
  on from there. An alias is another spelling and nothing else: a name becomes
  the full path before any rule of the domain is applied to it, so an alias keeps
  the redaction, tenant scope and capabilities of its path, and results carry the
  full path. `Selecto.full_path/2` gives the full path of a name.

  The names of a retargeted query are those of its target, so it takes no alias of
  the root. A nested query takes the aliases of its own domain.

  ## What refuses a domain

  An alias must have one meaning. A domain is refused with `:invalid_domain`, and
  one of these reasons, when an alias

    * is not a single name without a dot, or does not name a path
      (`:invalid_path_alias`);
    * stands for anything but a declared association path of two or more steps
      (`:path_alias_not_found`);
    * is also a field, an association, a query member, a synonym, the end of
      another path, or the id of a schema that its path does not read
      (`:path_alias_ambiguous`);
    * is used by the domain itself, which names its fields by the full path
      (`:path_alias_in_declaration`).
  """

  alias Selecto.Domain.SchemaV2
  alias Selecto.Domain.Shared.Map, as: Maps
  alias Selecto.Domain.Synonyms

  @type aliases :: %{optional(String.t()) => String.t()}

  @name ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  # Sections whose names are not those of the root, or that hold no names.
  @skipped ~w(schemas joins associations path_aliases source extensions domain_data
    imports events co_domains domain_dependencies)

  # These may name a relation by its schema id.
  @schema_sections ~w(choice_sources source_relationships)

  # Text for people, values, SQL names, and documents with names of their own.
  @plain_keys ~w(label title description help placeholder message empty_label submit_label
    synonyms default value values options choices enum rows url_template size
    source_table table domain)

  @name_lists ~w(default_selected required_selected required_group_by redact_fields)
  @filter_keys ~w(filter filters required_filters)

  @comparisons ~w(eq ne neq gt gte lt lte in not_in on between like ilike starts_with
    text_contains ends_with starts_with_ci text_contains_ci ends_with_ci array_contains
    array_contained array_overlap array_eq json_contains)
  @operators @comparisons ++
               ~w(literal param and or not exists related_exists is_null not_null)

  # Terms of a filter that start with a tag and not with a field.
  @tags [:field, :ref, :case, :case_when]

  @doc "The aliases of a domain or a query, each with the path it stands for."
  @spec aliases(Selecto.Types.t() | map()) :: aliases()
  def aliases(%Selecto{domain: domain}), do: aliases(domain)

  def aliases(domain) when is_map(domain) do
    case Maps.map_value(domain, :path_aliases) do
      declared when is_map(declared) and map_size(declared) > 0 ->
        for {name, path} <- declared, name?(name) and name?(path), into: %{} do
          {to_string(name), to_string(path)}
        end

      _none ->
        %{}
    end
  end

  def aliases(_domain), do: %{}

  @doc "The full path of a field name. A name that starts with no alias is returned as it is."
  @spec full_path(Selecto.Types.t() | map(), String.t() | atom()) :: String.t()
  def full_path(source, name) when is_binary(name) or is_atom(name),
    do: source |> aliases() |> expand(to_string(name))

  @doc false
  # Only the first step of a name can be an alias, and an alias alone is no field.
  @spec expand(aliases(), String.t()) :: String.t()
  def expand(aliases, name) do
    with {at, 1} when at > 0 <- :binary.match(name, "."),
         {:ok, path} <- Map.fetch(aliases, binary_part(name, 0, at)) do
      path <> binary_part(name, at, byte_size(name) - at)
    else
      _no_alias -> name
    end
  end

  @doc false
  # An association may be named by an alias alone too.
  @spec expand_association(aliases(), String.t()) :: String.t()
  def expand_association(aliases, name), do: Map.get(aliases, name) || expand(aliases, name)

  @doc """
  The domain with its aliases as text, checked. A domain that breaks a rule of
  this module raises `Selecto.DomainValidator.ValidationError`.
  """
  @spec normalize!(map()) :: map()
  def normalize!(domain) do
    if declared?(domain) do
      case errors(domain) do
        [] ->
          Map.put(Map.delete(domain, "path_aliases"), :path_aliases, aliases(domain))

        errors ->
          raise Selecto.DomainValidator.ValidationError,
            message: Selecto.DomainValidator.format_errors(errors),
            errors: errors
      end
    else
      domain
    end
  end

  @doc false
  @spec errors(term()) :: [map()]
  def errors(domain) do
    if declared?(domain) do
      domain = if SchemaV2.version_2?(domain), do: SchemaV2.to_version_1(domain), else: domain

      case Maps.map_value(domain, :path_aliases) do
        declared when is_map(declared) and not is_struct(declared) ->
          alias_errors(domain, declared) ++ declaration_errors(domain, declared)

        _other ->
          [error(:invalid_path_alias, "path_aliases must be a map", [:path_aliases])]
      end
    else
      []
    end
  end

  defp declared?(domain),
    do:
      is_map(domain) and
        (is_map_key(domain, :path_aliases) or is_map_key(domain, "path_aliases"))

  defp alias_errors(_domain, declared) when map_size(declared) == 0, do: []

  defp alias_errors(domain, declared) do
    graph = graph(domain)
    taken = taken(domain, graph)
    synonyms = synonyms(domain)
    names = Enum.frequencies_by(Map.keys(declared), &text/1)

    declared
    |> Enum.sort_by(fn {name, _path} -> text(name) end)
    |> Enum.flat_map(fn {key, path} ->
      name = text(key)

      with :ok <- check_form(name, path, names),
           steps = String.split(to_string(path), "."),
           {:ok, schema} <- check_path(name, path, steps, graph),
           :ok <- check_names(name, taken, synonyms),
           :ok <- check_schema(name, schema, graph),
           :ok <- check_end(name, path, steps, graph) do
        []
      else
        {reason, message} -> [error(reason, message, [:path_aliases, key])]
      end
    end)
  end

  defp check_form(name, path, names) do
    cond do
      not Regex.match?(@name, name) ->
        {:invalid_path_alias, "path alias #{name} must be one name without a dot"}

      not (is_binary(path) or is_number(path) or
               (is_atom(path) and path not in [nil, true, false])) ->
        {:invalid_path_alias, "path alias #{name} must stand for an association path"}

      names[name] > 1 ->
        {:invalid_path_alias, "path alias #{name} is declared twice"}

      true ->
        :ok
    end
  end

  defp check_path(name, path, steps, graph) do
    reached =
      Enum.reduce_while(steps, {:ok, nil}, fn step, {:ok, relation} ->
        case graph[relation][step] do
          nil -> {:halt, :error}
          schema -> {:cont, {:ok, schema}}
        end
      end)

    case {steps, reached} do
      {[_, _ | _], {:ok, schema}} ->
        {:ok, schema}

      _other ->
        {:path_alias_not_found,
         "path alias #{name} stands for #{path}, which is not a declared association " <>
           "path of two or more steps"}
    end
  end

  defp check_names(name, taken, synonyms) do
    cond do
      what = taken[name] -> ambiguous(name, what)
      Synonyms.match_key(name) in synonyms -> ambiguous(name, "a synonym")
      true -> :ok
    end
  end

  defp check_schema(name, schema, graph) do
    readers = for {_relation, edges} <- graph, {_step, ^name} <- edges, do: name

    cond do
      not is_map_key(graph, name) ->
        :ok

      schema != name ->
        ambiguous(name, "the id of a schema that its path does not read")

      match?([_, _ | _], readers) ->
        ambiguous(name, "the id of a schema that several associations read")

      true ->
        :ok
    end
  end

  defp check_end(name, path, steps, graph) do
    if elsewhere?(graph, steps, name, [{nil, 0}], %{}),
      do: ambiguous(name, "the end of another path than #{path}"),
      else: :ok
  end

  # Whether a path other than `steps` ends in an association `name`. The paths
  # that go on from `steps` are reached through the alias, so they do not count.
  # Relations may refer to each other in a circle, so the search is over
  # relations, each with how much of `steps` leads to it.
  defp elsewhere?(_graph, _steps, _name, [], _seen), do: false

  defp elsewhere?(graph, steps, name, [{relation, along} = at | open], seen) do
    if is_map_key(seen, at) do
      elsewhere?(graph, steps, name, open, seen)
    else
      next =
        for {step, schema} <- Map.get(graph, relation, %{}),
            taken <- [if(along && Enum.at(steps, along) == step, do: along + 1)],
            taken != length(steps),
            do: {step, schema, taken}

      Enum.any?(next, &(elem(&1, 0) == name)) or
        elsewhere?(
          graph,
          steps,
          name,
          Enum.map(next, fn {_step, schema, taken} -> {schema, taken} end) ++ open,
          Map.put(seen, at, true)
        )
    end
  end

  defp ambiguous(name, what),
    do: {:path_alias_ambiguous, "path alias #{name} is also #{what}"}

  # The associations of each relation, by schema id and the root's under nil:
  # the name of each with the id of the schema it reads.
  defp graph(domain) do
    schemas = domain |> Maps.map_value(:schemas) |> entries()
    ids = MapSet.new(schemas, &elem(&1, 0))

    Map.new([{nil, Maps.map_value(domain, :source)} | schemas], fn {id, relation} ->
      edges =
        for {name, spec} <- relation |> section(:associations) |> entries(),
            schema = text(section(spec, :queryable) || name),
            MapSet.member?(ids, schema),
            into: %{},
            do: {name, schema}

      {id, edges}
    end)
  end

  # What the root and the domain already call something, and what they call so.
  defp taken(domain, graph) do
    source = Maps.map_value(domain, :source)

    members =
      for {_family, members} <- domain |> section(:query_members) |> entries(),
          {name, _member} <- entries(members),
          do: {name, "a query member"}

    joins = for {name, _join} <- domain |> section(:joins) |> entries(), do: {name, "a join"}

    columns =
      for relation <- [domain, source],
          key <- [:columns, :custom_columns],
          {name, _column} <- relation |> section(key) |> entries(),
          do: {name, "a field"}

    fields =
      for name <- List.wrap(section(source, :fields)), name?(name), do: {text(name), "a field"}

    associations = for {name, _schema} <- graph[nil], do: {name, "an association"}

    Map.new(members ++ joins ++ associations ++ columns ++ fields)
  end

  # Synonyms are compared without regard to ASCII case.
  defp synonyms(domain) do
    relations = [
      Maps.map_value(domain, :source)
      | domain |> section(:schemas) |> entries() |> Enum.map(&elem(&1, 1))
    ]

    declared =
      for relation <- relations,
          key <- [:columns, :associations],
          {_name, spec} <- relation |> section(key) |> entries(),
          do: section(spec, :synonyms)

    for list <- [section(domain, :synonyms) | declared],
        is_list(list),
        text <- list,
        is_binary(text),
        into: MapSet.new(),
        do: Synonyms.match_key(text)
  end

  # The domain names its own fields by the full path. An alias in one of its
  # declarations refuses the domain, so that no entry can be passed over.
  defp declaration_errors(domain, declared) do
    root = domain |> section(:source) |> section(:associations) |> entries() |> Map.new()

    aliases =
      for {name, path} <- declared,
          is_binary(path) or (is_atom(path) and path not in [nil, true, false]),
          Regex.match?(@name, text(name)),
          # A name that starts with an association of the root is that association's.
          not is_map_key(root, text(name)),
          into: %{},
          do: {text(name), text(path)}

    if aliases == %{} do
      []
    else
      schemas = domain |> section(:schemas) |> entries() |> Map.new()
      schema_named? = Enum.any?(aliases, fn {name, _path} -> is_map_key(schemas, name) end)
      skipped = if schema_named?, do: @skipped ++ @schema_sections, else: @skipped
      source = Maps.map_value(domain, :source)

      sections =
        for {key, value} <- domain,
            text(key) not in skipped,
            text(key) not in @plain_keys,
            do: {value, [key]}

      source_sections =
        for key <- [:columns, :custom_columns, :redact_fields],
            do: {section(source, key), [key, :source]}

      authorization = domain |> section(:extensions) |> section(:authorization)

      (sections ++ source_sections ++ [{authorization, [:authorization, :extensions]}])
      |> Enum.flat_map(fn {value, path} -> declarations(value, path, aliases) end)
      |> Enum.map(fn {name, path} ->
        error(
          :path_alias_in_declaration,
          "#{name} uses a path alias; a domain uses the full path " <>
            expand_association(aliases, name),
          Enum.reverse(path)
        )
      end)
    end
  end

  # The names below `value` that start with an alias, each with where it is (the
  # innermost step first).
  defp declarations(value, _path, _aliases) when is_struct(value), do: []

  defp declarations(value, path, aliases) when is_map(value) do
    aggregate? =
      Maps.map_value(value, :kind) in [:association_aggregate, "association_aggregate"]

    Enum.flat_map(value, fn {key, below} ->
      used = declarations(key, [key | path], aliases)

      # The filter of an aggregate names fields of its association.
      if text(key) in @plain_keys or (aggregate? and text(key) == "where"),
        do: used,
        else: used ++ declarations(below, [key | path], aliases)
    end)
  end

  defp declarations(value, path, aliases) when is_tuple(value) and tuple_size(value) > 0 do
    [head | rest] = items = Tuple.to_list(value)

    cond do
      operator?(head) ->
        operation(items, path, aliases)

      # `label: "..."` in a keyword list.
      is_atom(head) and text(head) in @plain_keys ->
        []

      is_atom(head) and text(head) in @filter_keys ->
        each(rest, [head | path], aliases)

      # A field and the value it is compared with, or its direction.
      is_binary(head) or (name?(head) and head not in @tags and in_filter?(path)) ->
        declarations(head, [0 | path], aliases) ++ operands(items, 1, path, aliases)

      # The same with an expression in the place of the field.
      is_tuple(head) and in_filter?(path) ->
        expression(head, [0 | path], aliases) ++ operands(items, 1, path, aliases)

      true ->
        each(items, path, aliases)
    end
  end

  defp declarations([_ | _] = value, path, aliases) do
    cond do
      List.improper?(value) ->
        []

      text(hd(path)) not in @name_lists and operator?(hd(value)) ->
        operation(value, path, aliases)

      match?([_field, _value], value) and required_filter?(path) ->
        declarations(hd(value), [0 | path], aliases) ++ operands(value, 1, path, aliases)

      true ->
        each(value, path, aliases)
    end
  end

  defp declarations(value, path, aliases) when is_binary(value) or is_atom(value) do
    name = text(value)

    if expand(aliases, name) != name and
         Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+\z/, name),
       do: [{name, path}],
       else: []
  end

  defp declarations(_value, _path, _aliases), do: []

  defp expression(value, path, aliases) when is_tuple(value) or is_list(value) do
    items = if is_tuple(value), do: Tuple.to_list(value), else: value

    if items == [] or List.improper?(items) or hd(items) in [:literal, :param] do
      []
    else
      items
      |> Enum.with_index()
      |> Enum.flat_map(fn {item, index} -> expression(item, [index | path], aliases) end)
    end
  end

  defp expression(value, path, aliases) when is_binary(value) or is_atom(value),
    do: declarations(value, path, aliases)

  defp expression(_value, _path, _aliases), do: []

  defp operator?(head), do: name?(head) and String.downcase(text(head)) in @operators

  # What a comparison compares with is a value, unless it is itself an expression.
  defp operation([head | rest] = items, path, aliases) do
    operator = String.downcase(text(head))

    cond do
      operator in ["literal", "param"] ->
        []

      operator in @comparisons ->
        each(Enum.take(items, 2), path, aliases) ++ operands(items, 2, path, aliases)

      operator in ["exists", "related_exists"] and rest != [] and name?(hd(rest)) and
          is_map_key(aliases, text(hd(rest))) ->
        [{text(hd(rest)), [1 | path]}]

      # The condition names fields of the association.
      operator in ["exists", "related_exists"] ->
        each(Enum.take(items, 2), path, aliases)

      true ->
        each(items, path, aliases)
    end
  end

  defp in_filter?(path), do: Enum.any?(path, &(text(&1) in @filter_keys))

  # `[field, value]`, as JSON writes a required filter.
  defp required_filter?([index, section]),
    do: is_integer(index) and text(section) == "required_filters"

  defp required_filter?(_path), do: false

  defp operands(items, from, path, aliases) do
    items
    |> Enum.with_index()
    |> Enum.drop(from)
    |> Enum.flat_map(fn
      {[tag, name], index} when tag in ["field", :field] ->
        declarations(name, [1, index | path], aliases)

      {{tag, name}, index} when tag in [:field, :ref] ->
        declarations(name, [1, index | path], aliases)

      _value ->
        []
    end)
  end

  defp each(items, path, aliases) do
    items
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, index} -> declarations(item, [index | path], aliases) end)
  end

  defp section(map, key) when is_map(map) and not is_struct(map), do: Maps.map_value(map, key)
  defp section(_map, _key), do: nil

  defp entries(map) when is_map(map) and not is_struct(map),
    do: Enum.map(map, fn {name, value} -> {text(name), value} end)

  defp entries(_map), do: []

  defp name?(name), do: is_binary(name) or (is_atom(name) and name not in [nil, true, false])

  defp text(name) when is_binary(name), do: name
  defp text(name) when is_atom(name) or is_number(name), do: to_string(name)
  defp text(name), do: inspect(name)

  defp error(reason, message, path),
    do: %{code: :invalid_domain, reason: reason, path: path, message: message}
end
