defmodule Selecto.Domain.Synonyms do
  @moduledoc """
  Declared domain vocabulary and public term resolution. Match keys fold only
  ASCII A-Z; authored strings keep their spacing, Unicode and order.
  """

  alias Selecto.Domain.Shared.Map, as: Maps

  @doc "ASCII-only match key, without Unicode folding or normalization."
  def match_key(text) when is_binary(text) do
    for <<point::utf8 <- text>>, into: "" do
      <<if(point in ?A..?Z, do: point + 32, else: point)::utf8>>
    end
  end

  @doc "Whether a declaration is a list of 1-20 distinct, one-line synonyms."
  def valid?(list) when is_list(list) and length(list) in 1..20 do
    Enum.all?(list, &valid_text?/1) and
      length(Enum.uniq_by(list, &match_key/1)) == length(list)
  end

  def valid?(_), do: false

  defp valid_text?(text) when is_binary(text) do
    String.valid?(text) and length(String.codepoints(text)) in 1..100 and
      not Regex.match?(~r/[\x{0}-\x{1F}\x{7F}]/u, text) and
      not String.starts_with?(text, " ") and not String.ends_with?(text, " ") and
      not String.contains?(text, "  ")
  end

  defp valid_text?(_), do: false

  @doc "Declared domain synonyms, in authored order (without redaction)."
  def synonyms(domain), do: declared(form(domain))

  @doc "Declared root association synonyms, in authored order."
  def association_synonyms(domain, name) do
    domain |> form() |> value(:source) |> Maps.relation_association(name) |> declared()
  end

  @doc "Declared root or one-hop field synonyms, without redaction."
  def field_synonyms(domain, path) when is_atom(path) or is_binary(path) do
    domain = form(domain)

    case String.split(to_string(path), ".") do
      [name] -> column_synonyms(value(domain, :source), name)
      [association, name] -> column_synonyms(related(domain, association), name)
      _ -> []
    end
  end

  def field_synonyms(_, _), do: []

  @doc "All matching public fields and source associations, sorted by kind then name."
  def resolve_term(domain, term) when is_binary(term) do
    domain = form(domain)
    key = match_key(term)
    source = value(domain, :source)

    associations =
      for {name, spec} <- entries(value(source, :associations)),
          matches?(name, declared(spec), key),
          do: %{kind: "association", name: Maps.field_id(name)}

    fields =
      for {path, name, relation, column} <- field_paths(domain),
          public?(domain, path, name, relation, column),
          matches?(path, declared(column), key),
          do: %{kind: "field", path: path}

    Enum.sort_by(associations, & &1.name) ++ Enum.sort_by(fields, & &1.path)
  end

  def resolve_term(_, _), do: []

  @doc false
  def errors(domain) do
    domain = form(domain)
    source = value(domain, :source)

    relations = [
      {[:source], source}
      | Enum.map(entries(value(domain, :schemas)), fn {id, rel} -> {[:schemas, id], rel} end)
    ]

    declarations =
      for {path, relation} <- relations,
          {name, column} <- entries(value(relation, :columns)),
          present?(column),
          do: {path ++ [:columns, name, :synonyms], value(column, :synonyms)}

    {associations, nested_errors} =
      Enum.reduce(relations, {[], []}, fn {path, relation}, {declared, errors} ->
        Enum.reduce(entries(value(relation, :associations)), {declared, errors}, fn {name, spec},
                                                                                    {declared,
                                                                                     errors} ->
          location = path ++ [:associations, name, :synonyms]

          cond do
            not present?(spec) -> {declared, errors}
            path == [:source] -> {[{location, value(spec, :synonyms)} | declared], errors}
            true -> {declared, [error(location, :association_not_root) | errors]}
          end
        end)
      end)

    declarations = declarations ++ associations

    # Only a declared field or association synonym can collide with a name.
    names = if declarations == [], do: MapSet.new(), else: name_keys(domain)

    {_seen, errors} =
      Enum.reduce(
        declarations,
        {names, nested_errors},
        fn {path, list}, {seen, errors} ->
          if valid?(list) do
            Enum.reduce(list, {seen, errors}, fn text, {seen, errors} ->
              key = match_key(text)

              errors =
                if MapSet.member?(seen, key),
                  do: [error(path, :duplicate_match_key) | errors],
                  else: errors

              {MapSet.put(seen, key), errors}
            end)
          else
            {seen, [error(path, :invalid_list) | errors]}
          end
        end
      )

    cond do
      not present?(domain) ->
        errors

      not valid?(value(domain, :synonyms)) ->
        [error([:synonyms], :invalid_list) | errors]

      Enum.any?(
        declared(domain),
        &(match_key(&1) == match_key(Maps.field_id(value(domain, :name))))
      ) ->
        [error([:synonyms], :domain_name_collision) | errors]

      true ->
        errors
    end
  end

  defp form(%{authored_domain: domain}), do: form(domain)

  defp form(domain) when is_map(domain), do: domain

  defp form(_), do: %{}

  # The match key of every field path, hidden ones included, and root association.
  defp name_keys(domain) do
    fields = for {path, _, _, _} <- field_paths(domain), do: match_key(path)

    associations =
      for {name, _} <- entries(domain |> value(:source) |> value(:associations)),
          do: match_key(Maps.field_id(name))

    MapSet.new(fields ++ associations)
  end

  defp field_paths(domain) do
    source = value(domain, :source)

    root =
      for {name, column} <- Maps.relation_field_entries(source),
          do: {Maps.field_id(name), Maps.field_id(name), source, column}

    associated =
      for {association, _} <- entries(value(source, :associations)),
          relation = related(domain, association),
          {name, column} <- Maps.relation_field_entries(relation),
          do:
            {Maps.field_id(association) <> "." <> Maps.field_id(name), Maps.field_id(name),
             relation, column}

    root ++ associated
  end

  defp related(domain, association) do
    spec = domain |> value(:source) |> Maps.relation_association(association)

    case value(spec, :to) do
      inline when is_map(inline) ->
        inline

      "source" ->
        value(domain, :source)

      target when is_binary(target) ->
        entry(value(domain, :schemas), target)

      _ ->
        entry(value(domain, :schemas), value(spec, :queryable))
    end
  end

  defp public?(domain, path, name, relation, column) do
    source = value(domain, :source)

    root_redactions =
      strings(Selecto.Domain.Redaction.names(domain)) ++
        strings(Selecto.Domain.redacted_fields(source)) ++
        strings(value(source, :hidden_fields)) ++
        strings(value(domain, :hidden_paths))

    not Selecto.Domain.flag?(value(column, :internal)) and
      not Selecto.Domain.flag?(value(column, :hidden)) and
      not Selecto.Domain.flag?(value(column, :write_only)) and
      path not in root_redactions and
      name not in strings(Selecto.Domain.redacted_fields(relation))
  end

  defp matches?(name, synonyms, key),
    do: Enum.any?([Maps.field_id(name) | synonyms], &(match_key(&1) == key))

  defp column_synonyms(relation, name),
    do: relation |> value(:columns) |> entry(name) |> declared()

  defp declared(map) do
    case value(map, :synonyms) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp present?(map) when is_map(map),
    do: Map.has_key?(map, :synonyms) or Map.has_key?(map, "synonyms")

  defp present?(_), do: false
  defp value(map, key), do: Maps.map_value(map, key)

  defp entry(map, key) when is_map(map) and not is_nil(key) do
    case Maps.fetch_key(map, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  defp entry(_, _), do: nil

  defp entries(map) when is_map(map),
    do: Enum.sort_by(map, fn {name, _} -> Maps.field_id(name) end)

  defp entries(_), do: []
  defp strings(list) when is_list(list), do: Enum.map(list, &Maps.field_id/1)
  defp strings(_), do: []

  defp error(path, reason),
    do: %{
      code: :invalid_domain,
      reason: reason,
      path: path,
      message: "invalid synonyms: #{reason}"
    }
end
