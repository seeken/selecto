defmodule Selecto.Domain.JsonAdmission do
  @moduledoc false
  # Authored JSON admission shared by load and check. Native maps continue to
  # use their existing compatibility boundary. These are declaration checks,
  # never a live catalog or executable module lookup.
  alias Selecto.Domain.SchemaV2

  def version(document) do
    case Map.get(document, "schema_version") do
      v when v in [nil, "1"] -> 1
      v when is_number(v) and v == 1 -> 1
      v when is_number(v) and v == 2 -> 2
      _ -> nil
    end
  end

  def errors(doc) do
    version = version(doc)
    base = if is_nil(version), do: [error(:invalid_schema_version, ["schema_version"])], else: []

    base ++
      Selecto.Domain.WriteContract.field_mask_errors(object(object(doc["writes"])["fields"])) ++
      root_errors(doc) ++
      relation_errors(doc) ++
      catalog_errors(doc) ++
      if(version == 2, do: SchemaV2.validate(doc) ++ write_errors(doc), else: [])
  end

  def relations(doc) do
    [{["source"], Map.get(doc, "source")}] ++
      Enum.map(object(Map.get(doc, "schemas")), fn {name, relation} ->
        {["schemas", name], relation}
      end)
  end

  def object(value) when is_map(value), do: value
  def object(_), do: %{}

  defp root_errors(doc) do
    required = is_binary(doc["name"]) or is_number(doc["name"]) or is_boolean(doc["name"])
    shape = is_map(doc["source"]) and is_binary(doc["source"]["source_table"])

    registries =
      Enum.all?(~w(schemas joins writes actions), &(not Map.has_key?(doc, &1) or is_map(doc[&1])))

    if required and shape and registries, do: [], else: [error(:invalid_domain, [])]
  end

  defp relation_errors(doc) do
    schemas = object(doc["schemas"])

    Enum.flat_map(relations(doc), fn {path, relation} ->
      if is_map(relation) do
        columns = object(relation["columns"])

        identifiers =
          Enum.flat_map(~w(source_table primary_key tenant_field), fn key ->
            if Map.has_key?(relation, key) and
                 not (key == "tenant_field" and is_nil(relation[key])) and
                 not relation_identifier?(key, relation[key]),
               do: [error(:invalid_identifier, [])],
               else: []
          end)

        column_errors =
          Enum.flat_map(columns, fn {field, column} ->
            p = path ++ ["columns", field]

            if(identifier?(field), do: [], else: [error(:invalid_identifier, p)]) ++
              if(is_map(column) and scalar?(column["type"]) and not is_nil(column["type"]),
                do: [],
                else: [error(:invalid_domain, p)]
              )
          end)

        if(not is_map(relation["columns"]) and version(doc) != 2,
          do: [error(:invalid_domain, path ++ ["columns"])],
          else: []
        ) ++
          identifiers ++
          column_errors ++
          field_errors(relation, path) ++
          association_shape(relation, path) ++ associations(relation, schemas, columns, path)
      else
        [error(:invalid_domain, [])]
      end
    end)
  end

  defp field_errors(%{"fields" => fields}, path) when is_list(fields) do
    fields
    |> Enum.with_index()
    |> Enum.flat_map(fn {field, index} ->
      if is_binary(field) and field != "",
        do: [],
        else: [error(:invalid_domain, path ++ ["fields", index])]
    end)
  end

  defp field_errors(_, _), do: []

  defp association_shape(%{"associations" => value}, path) when not is_map(value),
    do: [error(:invalid_domain, path ++ ["associations"])]

  defp association_shape(_, _), do: []

  def constructible?(doc) do
    Enum.all?(relations(doc), fn {_, relation} ->
      is_map(relation) and is_map(Map.get(relation, "associations", %{})) and
        (not is_list(relation["fields"]) or Enum.all?(relation["fields"], &is_binary/1)) and
        is_map(relation["columns"]) and
        Enum.all?(relation["columns"], fn {_, column} ->
          is_map(column) and scalar?(column["type"]) and not is_nil(column["type"])
        end)
    end)
  end

  defp associations(relation, schemas, columns, path) do
    Enum.flat_map(object(relation["associations"]), fn {name, association} ->
      p = path ++ ["associations", name]

      if is_map(association) do
        target = Map.get(schemas, association["queryable"])

        id_errors =
          if identifier?(name) and
               Enum.all?(~w(owner_key related_key queryable), fn key ->
                 not Map.has_key?(association, key) or is_nil(association[key]) or
                   identifier?(association[key])
               end), do: [], else: [error(:invalid_identifier, p)]

        cond do
          not is_map(target) ->
            id_errors ++
              [error(:invalid_domain, p ++ ["queryable"])] ++
              association_shape_errors(association, columns, nil, p)

          true ->
            keys =
              Enum.flat_map(
                [{"owner_key", columns}, {"related_key", object(target["columns"])}],
                fn {key, set} ->
                  if Map.has_key?(set, association[key]),
                    do: [],
                    else: [error(:unknown_field, p ++ [key])]
                end
              )

            tenant = target["tenant_field"]

            scope =
              if not is_nil(tenant) and not Map.has_key?(object(target["columns"]), tenant),
                do: [error(:foreign_key_tenant_scope_undeclared, p)],
                else: []

            id_errors ++
              keys ++
              scope ++
              association_shape_errors(association, columns, object(target["columns"]), p)
        end
      else
        [error(:invalid_domain, p)]
      end
    end)
  end

  defp association_shape_errors(association, owner, target, path) do
    cardinality = Map.get(association, "cardinality") || "one"
    card_ok = is_binary(cardinality) and String.downcase(cardinality) in ["one", "many"]
    left = association["source_scope_key"]
    right = association["target_scope_key"]

    scope_ok =
      is_nil(target) or (is_nil(left) and is_nil(right)) or
        (Map.has_key?(owner, left) and Map.has_key?(target, right))

    bridge_ok =
      case Map.fetch(association, "through") do
        :error ->
          true

        {:ok, through} when is_map(through) ->
          relation_identifier?("source_table", through["table"]) and
            identifier?(through["owner_key"]) and identifier?(through["related_key"])

        # JsonV1 already reports the malformed through value at its location.
        _ ->
          true
      end

    if card_ok and scope_ok and bridge_ok, do: [], else: [error(:invalid_domain, path)]
  end

  defp write_errors(doc) do
    columns = object(object(doc["source"])["columns"])
    redact = List.wrap(doc["redact_fields"]) ++ List.wrap(object(doc["source"])["redact_fields"])

    object(object(doc["writes"])["fields"])
    |> Enum.flat_map(fn {field, spec} ->
      p = ["writes", "fields", field]
      column = object(columns[field])
      missing = if Map.has_key?(columns, field), do: [], else: [error(:write_field_not_found, p)]
      spec = object(spec)

      conflict =
        (spec["updatable"] == true and
           (spec["immutable"] == true or spec["server_managed"] == true)) or
          (spec["insertable"] == true and spec["server_managed"] == true)

      hidden =
        (column["redacted"] == true or field in redact) and
          (spec["updatable"] == true or spec["insertable"] == true)

      missing ++
        if(conflict, do: [error(:invalid_write_field_option, p)], else: []) ++
        if(hidden, do: [error(:field_not_public, p)], else: [])
    end)
  end

  defp catalog_errors(doc) do
    extensions = object(doc["extensions"])

    case Map.fetch(extensions, "catalog") do
      :error ->
        []

      {:ok, catalog} when is_map(catalog) ->
        case Map.fetch(catalog, "allowed_sources") do
          :error ->
            []

          {:ok, sources} ->
            valid =
              is_list(sources) and length(sources) == length(Enum.uniq(sources)) and
                Enum.all?(
                  sources,
                  &(is_binary(&1) and &1 != "" and not String.contains?(&1, ["*", "?"]))
                )

            if valid,
              do: [],
              else: [error(:invalid_catalog, ["extensions", "catalog", "allowed_sources"])]
        end

      _ ->
        [error(:invalid_catalog, ["extensions", "catalog"])]
    end
  end

  def warnings(doc) do
    deprecated =
      if version(doc) == 1, do: [error(:domain_schema_deprecated, ["schema_version"])], else: []

    descriptions =
      Enum.flat_map(relations(doc), fn {path, relation} ->
        Enum.flat_map(object(object(relation)["columns"]), fn {field, column} ->
          if is_map(column) and column["description"] in [nil, ""],
            do: [error(:missing_field_description, path ++ ["columns", field, "description"])],
            else: []
        end)
      end)

    uses = used_schemas(doc)

    unused =
      Enum.flat_map(object(doc["schemas"]), fn {name, _} ->
        if MapSet.member?(uses, name), do: [], else: [error(:unused_schema, ["schemas", name])]
      end)

    selected =
      (List.wrap(doc["default_selected"]) ++ List.wrap(doc["required_selected"]))
      |> Enum.filter(&is_binary/1)
      |> :gb_sets.from_list()

    joins =
      Enum.flat_map(object(doc["joins"]), fn {name, _} ->
        if selected_prefix?(selected, name <> ".") or
             selected_prefix?(selected, "join." <> name <> "."),
           do: [],
           else: [error(:unused_join, ["joins", name])]
      end)

    deprecated ++ descriptions ++ unused ++ joins
  end

  # A lower-bound lookup avoids both joins x selections scans and materializing
  # every dotted prefix of an arbitrarily long submitted selection.
  defp selected_prefix?(selected, prefix) do
    case :gb_sets.next(:gb_sets.iterator_from(prefix, selected)) do
      :none -> false
      {entry, _iterator} -> String.starts_with?(entry, prefix)
    end
  end

  defp used_schemas(doc) do
    associations =
      Enum.flat_map(relations(doc), fn {_, relation} ->
        Map.values(object(object(relation)["associations"]))
      end)

    names = Enum.map(associations, &object(&1)["queryable"])
    bridges = MapSet.new(Enum.map(associations, &object(object(&1)["through"])["table"]))

    names =
      names ++
        Enum.flat_map(object(doc["schemas"]), fn {name, relation} ->
          if MapSet.member?(bridges, object(relation)["source_table"]) and
               not is_nil(object(relation)["source_table"]), do: [name], else: []
        end)

    members =
      object(doc["query_members"]) |> Map.values() |> Enum.flat_map(&(object(&1) |> Map.values()))

    MapSet.new(names ++ Enum.map(members, &object(&1)["source"]))
  end

  defp relation_identifier?("source_table", value),
    do: is_binary(value) and Selecto.SQL.QualifiedIdentifier.validate(value) == :ok

  defp relation_identifier?(_, value), do: valid_identifiers?(value)

  defp valid_identifiers?(values) when is_list(values),
    do: values != [] and Enum.all?(values, &identifier?/1)

  defp valid_identifiers?(value), do: identifier?(value)

  defp identifier?(value),
    do: is_binary(value) and Selecto.SQL.QualifiedIdentifier.validate_part(value) == :ok

  defp scalar?(value), do: is_binary(value) or is_number(value) or is_boolean(value)
  defp error(code, path), do: %{code: code, path: path}
end
