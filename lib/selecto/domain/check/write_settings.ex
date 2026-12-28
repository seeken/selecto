defmodule Selecto.Domain.Check.WriteSettings do
  @moduledoc false
  # The write settings whose meaning is not clear. A misspelt key or a count that cannot be
  # read would be no limit, so a domain with one does not load, with a tenant or without.

  alias Selecto.Domain.Check.UnknownKeys

  @most 999_999_999
  @through ~w(owner_key related_key source_scope_key table target_key_cast target_scope_key
              through_scope_key where)

  @doc false
  @spec findings([Selecto.Domain.Check.TenantPaths.domain()]) :: [map()]
  def findings(domains) do
    for %{document: document, path: path} <- domains,
        finding <- hidden(document) ++ through(document) ++ settings(document),
        do: %{finding | path: path ++ finding.path}
  end

  # Of two lists of fields that nobody may read, only one is kept.
  defp hidden(document) do
    for {spec, place} <- [{document, []} | relations(document)],
        Map.has_key?(object(spec), "hidden_fields") do
      refusal(
        :unknown_domain_key,
        place ++ ["hidden_fields"],
        "hidden_fields is no setting of a domain.",
        "Name the fields in redact_fields. Give fields that only the host may read a " <>
          "domain of their own."
      )
    end
  end

  defp through(document) do
    for {relation, place} <- relations(document),
        {name, association} <- object(object(relation)["associations"]),
        key <- Map.keys(object(object(association)["through"])),
        key not in @through do
      refusal(
        :unknown_domain_key,
        place ++ ["associations", name, "through", key],
        "The key #{inspect(key)} of a join table is not known.",
        "Correct the spelling or remove the key."
      )
    end
  end

  defp settings(document) do
    for {kind, spec, place} <- UnknownKeys.specs(document),
        kind != :column,
        finding <- unknown(kind, object(spec), place) ++ values(kind, object(spec), place),
        do: finding
  end

  defp unknown(kind, spec, place) do
    for key <- Map.keys(spec), not UnknownKeys.known_anywhere?(kind, key) do
      refusal(
        :unknown_domain_key,
        place ++ [key],
        "The key #{inspect(key)} of the write settings is not known.",
        "Correct the spelling or remove the key. Begin a key of your own with \"x-\"."
      )
    end
  end

  defp values(:operation, spec, place) do
    bulk =
      if Map.has_key?(spec, "bulk") and not is_boolean(spec["bulk"]),
        do: [count(place ++ ["bulk"], "bulk is neither true nor false.", "Write true or false.")],
        else: []

    if Map.has_key?(spec, "expected_cardinality") and not count?(spec["expected_cardinality"]) do
      [
        count(
          place ++ ["expected_cardinality"],
          "This is no count of rows.",
          "Write \"many\", [\"exactly\", 1], [\"at_most\", 1], [\"at_least\", 1] or " <>
            "[\"between\", 1, 2], with whole numbers up to #{@most}, or remove the key for one row."
        )
        | bulk
      ]
    else
      bulk
    end
  end

  # The bounds on the rows of a relationship, beside its write or in it.
  defp values(:relationship, spec, place) do
    write = object(spec["write"])
    inside = place ++ ["write"]

    refused =
      Enum.flat_map(
        [
          {spec, place, "min_items", 0},
          {spec, place, "max_items", 0},
          {spec, place, "max_rows", 1},
          {write, inside, "min_items", 0},
          {write, inside, "max_items", 0},
          {write, inside, "max_mutations", 1}
        ],
        fn {from, at, key, least} ->
          if Map.has_key?(from, key) and not bound?(from[key], least),
            do: [
              bounds(
                at ++ [key],
                "#{key} is no count of rows.",
                "Write a whole number from #{least} to #{@most}, or remove the key where there " <>
                  "is no limit."
              )
            ],
            else: []
        end
      )

    refused ++ unread(write, inside) ++ contradiction(spec, write, place)
  end

  defp values(_kind, _spec, _place), do: []

  defp unread(write, inside) do
    if Map.has_key?(write, "max_rows"),
      do: [
        bounds(
          inside ++ ["max_rows"],
          "Nothing reads max_rows in write.",
          "Write it beside write."
        )
      ],
      else: []
  end

  defp contradiction(spec, write, place) do
    least = Map.get(write, "min_items", spec["min_items"])

    {most, at} =
      if Map.has_key?(write, "max_items"),
        do: {write["max_items"], place ++ ["write"]},
        else: {spec["max_items"], place}

    if bound?(least, 0) and bound?(most, 0) and most < least,
      do: [
        bounds(at ++ ["max_items"], "max_items is less than min_items.", "Correct one of them.")
      ],
      else: []
  end

  defp count?("many"), do: true

  # A domain in Elixir has a tuple here, and JSON a list.
  defp count?(count) when is_tuple(count) and tuple_size(count) > 0 do
    [kind | rest] = Tuple.to_list(count)
    is_atom(kind) and count?([Atom.to_string(kind) | rest])
  end

  defp count?(["exactly", count]), do: bound?(count, 1)
  defp count?([kind, count]) when kind in ["at_most", "at_least"], do: bound?(count, 0)

  defp count?(["between", least, most]),
    do: bound?(least, 0) and bound?(most, 0) and least <= most

  defp count?(_value), do: false

  defp bound?(value, least), do: is_integer(value) and value >= least and value <= @most

  defp relations(document) do
    schemas =
      for {id, relation} <- object(document["schemas"]), do: {relation, ["schemas", id]}

    [{document["source"], ["source"]} | schemas]
  end

  defp count(path, advice, suggestion),
    do: refusal(:invalid_expected_cardinality, path, advice, suggestion)

  defp bounds(path, advice, suggestion),
    do: refusal(:invalid_relationship_bounds, path, advice, suggestion)

  defp refusal(code, path, advice, suggestion),
    do: %{code: code, path: path, advice: advice, suggestion: suggestion, refused?: true}

  defp object(value) when is_map(value) and not is_struct(value), do: value
  defp object(_value), do: %{}
end
