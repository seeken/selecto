defmodule Selecto.PhysicalSchema.Synthesizer do
  @moduledoc false

  # Builds a `selecto-schema/v1` manifest from domains alone. See
  # `Selecto.PhysicalSchema.Manifest.synthesize/2` for the rules.
  #
  # Each place a domain reads a table is a "reference": its root, or one of its
  # joined schemas. References to one table are merged into one entity.

  alias Selecto.PhysicalSchema
  alias Selecto.PhysicalSchema.{DomainReader, Manifest, Type}

  import Selecto.PhysicalSchema.Error, only: [error: 2, error: 3, map_ok: 2]

  def synthesize(domains, opts) do
    opts = Map.new(opts)
    schema = to_string(opts[:schema] || PhysicalSchema.default_schema())
    ownership = to_string(opts[:ownership] || "managed")
    pg_version = opts[:pg_version]

    with {:ok, pairs} <- DomainReader.index(domains, &fallback_id/2),
         :ok <- validate_present(pairs),
         {:ok, groups} <- pairs |> references(schema) |> group_by_table(),
         {:ok, tables} <- map_ok(groups, &table(&1, schema, ownership, pg_version)),
         manifest = %{
           "format" => "selecto-schema/v1",
           "store" => %{"id" => to_string(opts[:store_id] || "default")},
           "domains" => Enum.map(pairs, &domain_entry(&1, tables, schema)),
           "entities" => entities(tables, foreign_keys(pairs, tables, schema))
         },
         # What is returned always compiles: anything the manifest refuses, such
         # as a table name that is not an identifier, is refused here.
         {:ok, _schema} <- Manifest.compile(manifest, pairs) do
      {:ok, manifest}
    end
  end

  # A listed domain without an id is named for its table. A dot would split the
  # domain from the field in a member.
  defp fallback_id(domain, _index) when is_map(domain) do
    case DomainReader.get(domain, :source) do
      source when is_map(source) ->
        table = DomainReader.source_table(source)
        table && String.replace(table, ".", "_")

      _other ->
        nil
    end
  end

  defp fallback_id(_domain, _index), do: nil

  defp validate_present([]), do: error(:invalid_domain, "at least one domain is required")
  defp validate_present(_pairs), do: :ok

  defp domain_entry({id, domain}, tables, schema) do
    root = find_table(tables, physical_name(DomainReader.get(domain, :source), schema))
    %{"id" => id, "root_entity" => root.entity["id"]}
  end

  # References

  defp references(pairs, schema) do
    roots =
      for {id, domain} <- pairs do
        source = DomainReader.get(domain, :source)
        tenant = DomainReader.root_tenant_field(domain)
        reference(id, source, tenant, true, schema)
      end

    stars =
      for {id, domain} <- pairs, {key, relation} <- DomainReader.schemas(domain) do
        reference("#{id}.#{key}", relation, DomainReader.tenant_field(relation), false, schema)
      end

    roots ++ stars
  end

  defp reference(prefix, relation, tenant_field, root?, schema) do
    %{
      prefix: prefix,
      relation: relation,
      fields: DomainReader.fields(relation),
      tenant_field: tenant_field,
      root?: root?,
      name: physical_name(relation, schema)
    }
  end

  # A table's schema is declared beside it, or written into a qualified name.
  defp physical_name(relation, default) do
    table = DomainReader.source_table(relation)

    case {DomainReader.source_schema(relation), String.split(table, ".")} do
      {nil, [schema, table]} -> {schema, table}
      {nil, _unqualified} -> {default, table}
      {schema, _parts} -> {schema, table}
    end
  end

  defp group_by_table(references) do
    references
    |> Enum.group_by(fn %{name: {schema, table}} ->
      {String.downcase(schema), String.downcase(table)}
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> map_ok(fn {_key, group} ->
      case group |> Enum.map(& &1.name) |> Enum.uniq() do
        [name] ->
          {:ok, {name, group}}

        names ->
          error(:duplicate_table, "domains spell one table's name with different case", %{
            tables: names |> Enum.map(&"#{elem(&1, 0)}.#{elem(&1, 1)}") |> Enum.sort(),
            members: group |> Enum.map(& &1.prefix) |> Enum.sort()
          })
      end
    end)
  end

  # Entities

  defp table({{schema, table} = name, references}, default_schema, ownership, pg_version) do
    id = if schema == default_schema, do: table, else: "#{schema}.#{table}"
    fields = references |> Enum.flat_map(& &1.fields) |> Enum.uniq()

    with {:ok, primary_key} <- primary_key(references, fields, id),
         {:ok, tenant_field} <- tenant_field(references, id),
         required = List.wrap(tenant_field) ++ primary_key,
         {:ok, typed} <-
           map_ok(fields, &field(&1, references, primary_key, required, id, pg_version)) do
      entity = %{
        "id" => id,
        "schema" => schema,
        "table" => table,
        "ownership" => ownership,
        "primary_key" => if(match?([_], primary_key), do: hd(primary_key), else: primary_key),
        "fields" => Enum.map(typed, &elem(&1, 0))
      }

      entity = if tenant_field, do: Map.put(entity, "ownership_key", tenant_field), else: entity
      types = Map.new(typed, fn {field, type} -> {field["column"], type} end)
      {:ok, %{name: name, entity: entity, types: types}}
    end
  end

  # A joined schema often declares no key. When nothing declares one, the table's
  # `id` is taken.
  defp primary_key(references, fields, id) do
    declared =
      references
      |> Enum.map(fn %{relation: relation} ->
        relation |> DomainReader.get(:primary_key) |> List.wrap() |> Enum.map(&to_string/1)
      end)
      |> Enum.reject(&(&1 == []))
      |> Enum.uniq()

    candidates = if declared == [] and "id" in fields, do: [["id"]], else: declared

    case candidates do
      [key] ->
        if key -- fields == [],
          do: {:ok, key},
          else:
            error(:invalid_primary_key, "the primary key is not a field of the table", %{
              entity: id,
              declared: key
            })

      [] ->
        error(:invalid_primary_key, "no domain declares the table's primary key", %{entity: id})

      conflicting ->
        error(:invalid_primary_key, "domains declare different primary keys for one table", %{
          entity: id,
          declared: conflicting
        })
    end
  end

  defp tenant_field(references, id) do
    case references |> Enum.map(& &1.tenant_field) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        {:ok, nil}

      [field] ->
        {:ok, field}

      fields ->
        error(:tenant_column_conflict, "a table must have one tenant column", %{
          entity: id,
          tenant_fields: fields
        })
    end
  end

  # Fields

  defp field(name, references, primary_key, required, id, pg_version) do
    references = Enum.filter(references, &(name in &1.fields))
    location = %{entity: id, concept: name}

    with {:ok, type} <- type(name, references, location),
         {:ok, facts} <- facts(name, references, type, location) do
      field =
        Map.merge(facts, %{
          "concept" => name,
          "column" => name,
          "members" => references |> Enum.map(&"#{&1.prefix}.#{name}") |> Enum.sort()
        })

      field = if name in required, do: Map.put(field, "nullable", false), else: field
      field = if name in primary_key, do: Map.put(field, "primary_key", true), else: field

      # PG 18+: default single-column UUID primary keys to uuidv7() for sequential B-tree inserts.
      field =
        if is_integer(pg_version) and pg_version >= 18 and type == "uuid" and
             primary_key == [name] and not Map.has_key?(field, "default") do
          Map.put(field, "default", %{"expression" => "uuidv7()"})
        else
          field
        end

      {:ok, {field, type}}
    end
  end

  defp type(name, references, location) do
    with {:ok, types} <- map_ok(references, &member_type(&1, name)) do
      case types |> Enum.map(&elem(&1, 1)) |> Enum.uniq() do
        [type] ->
          {:ok, type}

        conflicting ->
          error(
            :incompatible_field_types,
            "merged field members must have one type",
            Map.merge(location, %{types: conflicting, members: Map.new(types)})
          )
      end
    end
  end

  defp member_type(%{prefix: prefix, relation: relation}, name) do
    member = "#{prefix}.#{name}"

    case DomainReader.type(relation, name) do
      nil ->
        error(:unknown_domain_field, "a field has no column type", %{member: member})

      type ->
        case Type.canonical(type) do
          {:ok, canonical} ->
            {:ok, {member, canonical}}

          :error ->
            error(:unsupported_storage_type, "unsupported storage type", %{
              member: member,
              type: type
            })
        end
    end
  end

  # Physical metadata. Catalogs report a length or precision for types where it
  # says nothing, so only those that matter for the type are kept.
  defp facts(name, references, type, location) do
    sizes =
      cond do
        type in ["string", "text"] -> [{"length", [:max_length, :length]}]
        type == "decimal" -> [{"precision", [:precision]}, {"scale", [:scale]}]
        true -> []
      end

    keys = [{"nullable", [:nullable]}, {"default", [:default]} | sizes]

    with {:ok, facts} <- map_ok(keys, &fact(&1, name, references, location)) do
      facts = for {key, value} <- facts, not is_nil(value), into: %{}, do: {key, value}
      {default, facts} = Map.pop(facts, "default")
      {:ok, Map.merge(facts, default_facts(default, type))}
    end
  end

  # A root describes its own table, so it outranks a join to it. Equals must agree.
  defp fact({key, names}, field, references, location) do
    {roots, stars} = Enum.split_with(references, & &1.root?)

    values =
      case declared_values(roots, field, names) do
        [] -> declared_values(stars, field, names)
        values -> values
      end

    case values do
      [] ->
        {:ok, {key, nil}}

      [value] ->
        {:ok, {key, value}}

      conflicting ->
        error(
          :incompatible_field_facts,
          "domains declare different #{key} values for one column",
          Map.put(location, :values, conflicting)
        )
    end
  end

  defp declared_values(references, field, names) do
    references
    |> Enum.map(fn %{relation: relation} ->
      column = DomainReader.column(relation, field)
      Enum.find_value(names, &present(DomainReader.get(column, &1)))
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
  end

  # Wrapped, because `false` is a declared value.
  defp present(nil), do: nil
  defp present(value), do: {value}

  # Generated domains carry the catalog's SQL text as a default; authored ones
  # carry a plain value. A manifest string is a literal, so SQL is marked as such.
  defp default_facts(nil, _type), do: %{}

  defp default_facts(default, type) when is_binary(default) do
    cond do
      default =~ ~r/\Anull(?:::.+)?\z/i -> %{}
      serial?(default) and Type.integer?(type) -> %{"identity" => true, "nullable" => false}
      sql?(default) -> %{"default" => %{"expression" => default}}
      true -> %{"default" => default}
    end
  end

  defp default_facts(default, _type) when is_atom(default) and not is_boolean(default),
    do: %{"default" => Atom.to_string(default)}

  defp default_facts(default, _type), do: %{"default" => default}

  defp serial?(default), do: default =~ ~r/\Anextval\(/i

  defp sql?(default) do
    Enum.any?(
      [
        # 'draft' or 'draft'::character varying
        ~r/\A'(?:[^']|'')*'(?:::.+)?\z/s,
        # now(), timezone('utc'::text, now()), CURRENT_DATE
        ~r/\A(?:[a-z_][\w.]*\(.*\)|current_\w+)(?:::.+)?\z/is,
        # 0::numeric, (-1)::integer
        ~r/\A\(?-?[\d.]+\)?::.+\z/,
        # (now() AT TIME ZONE 'utc'::text)
        ~r/\A\(.*(?:::|\(\)).*\)\z/s
      ],
      &(default =~ &1)
    )
  end

  # Foreign keys

  defp entities(tables, foreign_keys) do
    Enum.map(tables, fn %{entity: entity} ->
      case for %{child: child} = key <- foreign_keys, child == entity["id"], do: key do
        [] ->
          entity

        keys ->
          Map.put(entity, "constraints", %{
            "foreign_keys" =>
              Enum.map(keys, fn key ->
                %{
                  "columns" => [key.column],
                  "references" => %{"entity" => key.parent, "columns" => [key.parent_column]}
                }
              end)
          })
      end
    end)
  end

  # A column that joins to several tables (a polymorphic key) references none of
  # them: a row could not satisfy every key.
  defp foreign_keys(pairs, tables, schema) do
    keys =
      for {_id, domain} <- pairs,
          source = DomainReader.get(domain, :source),
          owner = find_table(tables, physical_name(source, schema)),
          association <- DomainReader.associations(source),
          key = foreign_key(association, owner, domain, tables, schema),
          uniq: true,
          do: key

    keys
    |> Enum.group_by(&{&1.child, &1.column})
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn
      {_column, [key]} -> [key]
      {_column, _ambiguous} -> []
    end)
  end

  # The side whose key is its table's primary key is the parent, so `has_many`
  # puts the foreign key on the related table. An association between two primary
  # keys, or through another table, is not a foreign key.
  defp foreign_key(association, owner, domain, tables, schema) do
    owner_key = DomainReader.name(DomainReader.get(association, :owner_key))
    related_key = DomainReader.name(DomainReader.get(association, :related_key))
    related = related_table(association, domain, tables, schema)

    through? =
      not is_nil(DomainReader.get(association, :through)) or
        not is_nil(DomainReader.get(association, :join_through))

    if is_nil(owner_key) or is_nil(related_key) or is_nil(related) or through? do
      nil
    else
      case {primary_key?(owner, owner_key), primary_key?(related, related_key)} do
        {false, true} -> key(owner, owner_key, related, related_key)
        {true, false} -> key(related, related_key, owner, owner_key)
        _neither_or_both -> nil
      end
    end
  end

  defp key(child, column, parent, parent_column) do
    if joinable?(child.types[column], parent.types[parent_column]) do
      %{
        child: child.entity["id"],
        column: column,
        parent: parent.entity["id"],
        parent_column: parent_column
      }
    end
  end

  defp joinable?(nil, _parent), do: false
  defp joinable?(type, type), do: true
  defp joinable?(child, parent), do: Type.integer?(child) and Type.integer?(parent)

  defp primary_key?(table, column), do: table.entity["primary_key"] == column

  # `queryable` names a joined schema, or else a table.
  defp related_table(association, domain, tables, schema) do
    queryable = DomainReader.name(DomainReader.get(association, :queryable))

    case List.keyfind(DomainReader.schemas(domain), queryable, 0) do
      {_key, relation} -> find_table(tables, physical_name(relation, schema))
      nil -> queryable && find_table(tables, {schema, queryable})
    end
  end

  defp find_table(tables, name), do: Enum.find(tables, &(&1.name == name))
end
