defmodule Selecto.PhysicalSchema.Manifest do
  @moduledoc """
  Compiles a schema manifest and its Selecto domains to a
  `Selecto.PhysicalSchema`.

  `selecto-schema/v1` extends `selecto-domain-store/v1`; both formats are
  accepted. As in the domain store, domains supply only field *types*.
  Nullability, keys, defaults and constraints come from the manifest, and nothing
  is inferred from a domain.

      {
        "format": "selecto-schema/v1",
        "store": {"id": "shop"},
        "domains": [{"id": "orders", "path": "orders.json", "root_entity": "orders"}],
        "entities": [{
          "id": "orders",
          "table": "orders",
          "ownership": "managed",
          "ownership_key": "tenant_id",
          "primary_key": "id",
          "fields": [
            {"concept": "id", "column": "id", "members": ["orders.id"],
             "nullable": false, "primary_key": true, "generated": true},
            {"concept": "status", "column": "status", "members": ["orders.status"],
             "nullable": false, "default": "draft", "length": 20}
          ],
          "constraints": {
            "unique": [{"columns": ["tenant_id", "number"]}],
            "check": [{"name": "orders_total_check", "expression": "total >= 0"}],
            "foreign_keys": [{"columns": ["customer_id"],
                              "references": {"entity": "customers"}, "on_delete": "restrict"}]
          },
          "indexes": [{"columns": ["status"], "where": "status <> 'closed'",
                       "concurrently": true}]
        }]
      }

  ## Members

  A field's `members` name what reads its column:

    * `"domain.field"` - a field of a domain's root (`source`)
    * `"domain.schema_key.field"` - a field of one of its joined `schemas`

  so an `items` table that the `items` domain roots at and `orders` joins to is
  one entity, with members such as `["items.name", "orders.item.name"]`. All
  members of a field must have one storage type. Every field that a root or a
  joined schema reads from a declared entity must be bound, except computed ones.
  An entity must be read by at least one root or joined schema. A joined table
  that the manifest does not declare is not checked.

  A relation reads the entity whose table is its `source_schema` and
  `source_table`, or whose id is its `source_table`.

  Joined members belong to `selecto-schema/v1`. A `selecto-domain-store/v1`
  manifest keeps its own rule: every entity is the root of a domain.

  `synthesize/2` writes such a manifest from the domains.

  ## Field facts

  `id`, `renamed_from`, `nullable` (default `true`), `default`, `length` (or
  `max_length`), `precision`, `scale`, `identity` (`true`, `"by_default"` or
  `"always"`), `generated`, `unique`, `check` and `references`.

  A JSON `default` is a literal; write `{"expression": "now()"}` for SQL. On a
  temporal or uuid column, where a call can never be a valid literal, a string
  such as `"now()"` is also read as SQL. `generated: true` on a whole-number
  primary key means an identity column, as in the domain store;
  `{"expression": "..."}` is a stored generated column.

  ## Tenant-scoped foreign keys

  When both tables declare an `ownership_key` (or `tenant_field`), a foreign key
  between them is compiled to a composite key that includes it, so a row cannot
  reference another tenant's row, and the parent gains the unique constraint the
  key needs. Declare the ownership key `"nullable": false`: databases skip a
  composite foreign key when any of its columns is null. `"tenant_scoped": false`
  on a reference opts out.

  ## Errors

  Errors are `{:error, %Selecto.PhysicalSchema.Error{}}` with the domain store's
  codes, plus `:duplicate_binding`, `:unknown_entity`, `:unknown_column`,
  `:unknown_domain_schema`, `:unknown_reference`, `:unsafe_expression`,
  `:invalid_ownership`, `:duplicate_index` and `:unsafe_tenant_fk_action`.
  `synthesize/2` adds `:incompatible_field_facts`.
  """

  alias Selecto.PhysicalSchema
  alias Selecto.PhysicalSchema.{DomainReader, Error, Expression, Synthesizer, Type}

  import Selecto.PhysicalSchema.Error, only: [error: 2, error: 3, map_ok: 2]

  @schema_format "selecto-schema/v1"
  @store_format "selecto-domain-store/v1"
  @reserved_table_prefixes ["_selecto_", "sqlite_"]
  @max_identifier_bytes 63
  @max_file_bytes 4 * 1024 * 1024
  @ownerships %{"managed" => :managed, "external" => :external, "host" => :host}
  @actions ~w(no_action restrict cascade set_null set_default)

  @doc """
  Compiles a decoded manifest with its domains.

  `domains` is a map of domain id to domain, or a list of `{id, domain}` pairs,
  of domains carrying an `id`, or of domains in the manifest's `domains` order.
  Domain maps may use atom or string keys.
  """
  @spec compile(map(), map() | list()) :: {:ok, PhysicalSchema.t()} | {:error, Error.t()}
  def compile(manifest, domains) when is_map(manifest) do
    manifest = stringify(manifest)

    with :ok <- validate_header(manifest),
         {:ok, domains} <- index_domains(domains, manifest),
         {:ok, entities} <- entities(manifest),
         {:ok, roots} <- domain_roots(manifest, domains, entities),
         :ok <- validate_roots(roots, entities),
         context = %{
           domains: domains,
           roots: roots,
           joined: joined_schemas(domains, entities),
           entities: entities,
           format: manifest["format"]
         },
         {:ok, tables} <- map_ok(entities, &compile_entity(&1, context)),
         :ok <- validate_unique_tables(tables),
         {:ok, tables} <- compile_foreign_keys(tables),
         :ok <- validate_unique_indexes(tables) do
      {:ok,
       PhysicalSchema.new(
         store_id: manifest["store"]["id"],
         tables: Enum.map(tables, &Map.drop(&1, [:references])),
         bindings: bindings(tables, context)
       )}
    end
  end

  def compile(_manifest, _domains), do: error(:invalid_manifest, "manifest must be an object")

  @doc """
  Writes a `selecto-schema/v1` manifest from domains alone, as a starting point
  to review and edit. `domains` takes the forms `compile/2` does; a listed domain
  without an `id` is named for its table.

  Every domain's root and every joined schema is read. All that name one table
  become one entity, with the union of their non-computed fields, so the result
  compiles with the same domains.

  Options: `:store_id` (default `"default"`), `:ownership` (`"managed"`) and
  `:schema` (`"public"`), the schema of a table whose domain names none.

    * The primary key is the one the domains declare, or `id` when none does.
    * A `tenant_field` becomes the `ownership_key`.
    * `nullable`, `default`, `max_length` (or `length`), `precision` and `scale`
      are kept from the column metadata. A root's value outranks a joined
      schema's. A default that is SQL text, as a catalog reports it, is written as
      an expression, and a sequence default as an identity.
    * A root's association to another table's primary key becomes a foreign key.
      A `has_many` puts it on the related table. An association through a join
      table, with differing key types, or from a column that joins to several
      tables is left out.

  Conflicts are errors: `:incompatible_field_types`, `:incompatible_field_facts`,
  `:invalid_primary_key`, `:tenant_column_conflict`, and `:duplicate_table` for
  one table name spelled in different case.

  Nothing else is inferred: review nullability, sizes, indexes and generated keys
  before applying the result to an empty database.
  """
  @spec synthesize(map() | list(), keyword() | map()) :: {:ok, map()} | {:error, Error.t()}
  def synthesize(domains, opts \\ []), do: Synthesizer.synthesize(domains, opts)

  @doc """
  Reads and compiles a manifest file with the domain JSON files it names.

  Domain paths are relative to the manifest and may not leave its directory.
  """
  @spec load(Path.t()) :: {:ok, PhysicalSchema.t()} | {:error, Error.t()}
  def load(path) do
    path = Path.expand(path)

    with {:ok, manifest} <- read_json(path),
         :ok <- validate_header(manifest),
         {:ok, pairs} <- map_ok(manifest["domains"], &load_domain(&1, Path.dirname(path))) do
      compile(manifest, pairs)
    end
  end

  defp load_domain(%{"id" => id, "path" => relative}, base)
       when is_binary(id) and is_binary(relative) do
    if Path.type(relative) == :relative and ".." not in Path.split(relative) do
      with {:ok, domain} <- read_json(Path.join(base, relative)), do: {:ok, {id, domain}}
    else
      error(:invalid_domain_entry, "a domain path must stay below the manifest", %{
        path: relative
      })
    end
  end

  defp load_domain(entry, _base),
    do: error(:invalid_domain_entry, "invalid domain entry", %{entry: entry})

  defp read_json(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_file_bytes <-
           File.lstat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, decoded} when is_map(decoded) <- Jason.decode(bytes) do
      {:ok, decoded}
    else
      {:error, %Jason.DecodeError{} = reason} ->
        error(:invalid_json, Exception.message(reason), %{path: path})

      {:error, reason} ->
        error(:file_unreadable, "could not read file", %{path: path, reason: reason})

      _other ->
        error(:invalid_file, "expected a regular JSON file of at most 4 MiB", %{path: path})
    end
  end

  # Header and domains

  defp validate_header(%{"format" => format, "store" => %{"id" => id}} = manifest)
       when format in [@schema_format, @store_format] and is_binary(id) and id != "" do
    if is_list(manifest["domains"]),
      do: :ok,
      else: error(:invalid_manifest, "manifest must declare a domains list")
  end

  defp validate_header(_manifest) do
    error(
      :invalid_manifest,
      "manifest must declare format #{@schema_format} or #{@store_format}, and a store.id"
    )
  end

  defp index_domains(domains, manifest) do
    declared = Enum.map(manifest["domains"], &if(is_map(&1), do: &1["id"]))

    with {:ok, pairs} <- DomainReader.index(domains, fn _domain, at -> Enum.at(declared, at) end),
         do: {:ok, Map.new(pairs)}
  end

  defp domain_roots(manifest, domains, entities) do
    with {:ok, pairs} <- map_ok(manifest["domains"], &domain_root(&1, domains, entities)) do
      ids = Enum.map(pairs, &elem(&1, 0))

      case {ids -- Enum.uniq(ids), Map.keys(domains) -- ids} do
        {[], []} ->
          {:ok, Map.new(pairs)}

        {[], undeclared} ->
          error(:unknown_domain, "a supplied domain is not declared by the manifest", %{
            domains: undeclared
          })

        {duplicates, _undeclared} ->
          error(:duplicate_domain, "domain ids must be unique", %{domains: duplicates})
      end
    end
  end

  defp domain_root(%{"id" => id} = entry, domains, entities) when is_binary(id) do
    case Map.fetch(domains, id) do
      {:ok, domain} ->
        source = source(domain)
        read = entity_id(source, entities) || DomainReader.source_table(source)
        {:ok, {id, entry["root_entity"] || read}}

      :error ->
        error(:unknown_domain, "the manifest declares a missing domain", %{domain: id})
    end
  end

  defp domain_root(entry, _domains, _entities),
    do: error(:invalid_domain_entry, "invalid domain entry", %{entry: entry})

  defp source(domain), do: DomainReader.get(domain, :source)

  # The joined schemas that read a declared entity.
  defp joined_schemas(domains, entities) do
    for {domain_id, domain} <- Enum.sort_by(domains, &elem(&1, 0)),
        {key, relation} <- DomainReader.schemas(domain),
        entity = entity_id(relation, entities),
        do: %{member: "#{domain_id}.#{key}", relation: relation, entity: entity}
  end

  # The one entity a relation (a root or a joined schema) reads. An id wins over a
  # table name, so an unqualified name never reads two entities.
  defp entity_id(relation, entities) do
    table = DomainReader.source_table(relation)
    entities = Enum.filter(entities, &is_map/1)
    by_id = Enum.find(entities, &(&1["id"] == table))

    qualified = fn name ->
      Enum.find(entities, &([schema_name(&1), &1["table"]] == name))
    end

    entity =
      case DomainReader.source_schema(relation) do
        nil ->
          by_id || qualified.(String.split(table, ".")) ||
            Enum.find(entities, &(&1["table"] == table))

        schema ->
          qualified.([schema, table]) || by_id
      end

    entity && entity["id"]
  end

  defp entities(%{"entities" => [_ | _] = entities}), do: {:ok, entities}

  defp entities(_manifest),
    do: error(:invalid_manifest, "manifest must declare at least one entity")

  defp validate_roots(roots, entities) do
    ids = for %{"id" => id} <- entities, do: id

    case Enum.find(roots, fn {_domain, entity} -> entity not in ids end) do
      nil ->
        :ok

      {domain, entity} ->
        error(:unknown_entity, "a domain is rooted at an undeclared entity", %{
          domain: domain,
          entity: entity
        })
    end
  end

  # Entities

  defp compile_entity(%{"id" => id, "table" => name, "fields" => fields} = entity, context)
       when is_binary(id) and is_binary(name) and is_list(fields) do
    readers = readers(id, context)

    with :ok <- validate_identifier(name, :table),
         :ok <- validate_identifier(schema_name(entity), :schema),
         :ok <- validate_unreserved(name),
         :ok <- validate_backed(id, readers),
         {:ok, ownership} <- ownership(entity),
         {:ok, columns} <- map_ok(fields, &compile_field(&1, id, context)),
         :ok <- validate_unique_fields(id, columns),
         {:ok, primary_key} <- primary_key(entity, columns),
         columns = Enum.map(columns, &resolve_generated(&1, primary_key)),
         :ok <- validate_generated(id, columns, context),
         columns = Enum.map(columns, &%{&1 | generated: not is_nil(&1.generated_expression)}),
         :ok <- validate_complete(id, columns, readers),
         {:ok, ownership_key} <- ownership_key(entity, columns, readers),
         {:ok, constraints} <- constraints(entity, name, columns, primary_key),
         {:ok, references} <- references(entity, columns),
         {:ok, indexes} <- indexes(entity, name, columns) do
      {:ok,
       PhysicalSchema.table(%{
         id: id,
         schema: schema_name(entity),
         table: name,
         ownership: ownership,
         ownership_key: ownership_key,
         renamed_from: entity["renamed_from"],
         columns: Enum.map(columns, &Map.drop(&1, [:primary_key?, :unique?, :check, :reference])),
         primary_key: primary_key,
         constraints: constraints,
         indexes: indexes
       })
       |> Map.put(:references, references)}
    end
  end

  defp compile_entity(entity, _context),
    do: error(:invalid_entity, "invalid entity declaration", %{entity: entity})

  defp schema_name(entity),
    do: entity["schema"] || entity["namespace"] || PhysicalSchema.default_schema()

  defp validate_unreserved(table) do
    if String.starts_with?(String.downcase(table), @reserved_table_prefixes) do
      error(:reserved_table, "table name uses a reserved prefix", %{
        table: table,
        reserved: @reserved_table_prefixes
      })
    else
      :ok
    end
  end

  # What reads an entity: the domains rooted at it and, except in a domain store,
  # the schemas joined to it. `member` prefixes the names of the fields it binds.
  defp readers(id, context) do
    roots =
      for {domain_id, ^id} <- Enum.sort(context.roots) do
        domain = Map.fetch!(context.domains, domain_id)

        %{
          member: domain_id,
          relation: source(domain),
          tenant_field: DomainReader.root_tenant_field(domain),
          root?: true
        }
      end

    joined =
      for %{entity: ^id} = schema <- context.joined, context.format == @schema_format do
        %{
          member: schema.member,
          relation: schema.relation,
          tenant_field: DomainReader.tenant_field(schema.relation),
          root?: false
        }
      end

    roots ++ joined
  end

  defp validate_backed(id, []) do
    error(:unused_entity, "every entity must be read by a domain's root or joined schema", %{
      entity: id
    })
  end

  defp validate_backed(_id, _readers), do: :ok

  defp ownership(entity) do
    declared = to_string(entity["ownership"] || "managed")

    case Map.fetch(@ownerships, declared) do
      {:ok, ownership} ->
        {:ok, ownership}

      :error ->
        error(:invalid_ownership, "ownership must be managed, external or host", %{
          entity: entity["id"],
          ownership: declared
        })
    end
  end

  # Fields

  defp compile_field(
         %{"concept" => concept, "column" => name, "members" => [_ | _] = members} = field,
         entity_id,
         context
       )
       when is_binary(concept) and is_binary(name) do
    location = %{entity: entity_id, concept: concept}

    with :ok <- validate_identifier(name, :column),
         :ok <- validate_facts(field, location),
         {:ok, type} <- member_type(members, location, context),
         {:ok, default} <- default(field["default"], type, location),
         {:ok, generated} <- generated(field["generated"], location),
         {:ok, identity} <- identity(field["identity"], type, location) do
      {:ok,
       PhysicalSchema.column(%{
         id: field["id"],
         concept: concept,
         name: name,
         members: members,
         type: type,
         nullable: Map.get(field, "nullable", true),
         default: default,
         max_length: field["length"] || field["max_length"],
         precision: field["precision"],
         scale: field["scale"],
         identity: identity,
         generated: generated != nil,
         generated_expression: if(is_binary(generated), do: generated),
         renamed_from: field["renamed_from"]
       })
       |> Map.merge(%{
         primary_key?: field["primary_key"] == true,
         unique?: field["unique"] == true,
         check: field["check"],
         reference: field["references"]
       })}
    end
  end

  defp compile_field(field, entity_id, _context),
    do: error(:invalid_entity_field, "invalid entity field", %{entity: entity_id, field: field})

  defp validate_facts(field, location) do
    flags = for key <- ~w(nullable primary_key unique), is_map_key(field, key), do: field[key]
    sizes = for key <- ~w(length max_length precision), value = field[key], do: value
    names = for key <- ~w(id renamed_from), value = field[key], do: value
    scale = field["scale"]

    cond do
      not Enum.all?(flags, &is_boolean/1) ->
        invalid_fact("nullable, primary_key and unique must be booleans", location)

      not Enum.all?(sizes, &(is_integer(&1) and &1 > 0)) ->
        invalid_fact("length and precision must be positive whole numbers", location)

      not (is_nil(scale) or (is_integer(scale) and scale >= 0)) ->
        invalid_fact("scale must be a whole number", location)

      scale && is_nil(field["precision"]) ->
        invalid_fact("scale needs a precision", location)

      not Enum.all?(names, &is_binary/1) ->
        invalid_fact("id and renamed_from must be strings", location)

      true ->
        :ok
    end
  end

  defp invalid_fact(message, location), do: error(:invalid_entity_field, message, location)

  defp member_type(members, location, context) do
    with {:ok, types} <- map_ok(members, &source_type(&1, location.entity, context)),
         {:ok, canonical} <- map_ok(types, &storage_type(&1, context.format)) do
      case Enum.uniq(canonical) do
        [type] ->
          {:ok, type}

        types ->
          error(
            :incompatible_field_types,
            "merged field members must have one type",
            Map.put(location, :types, types)
          )
      end
    end
  end

  defp source_type(member, entity_id, context) when is_binary(member) do
    with [domain_id, path] <- String.split(member, ".", parts: 2),
         {:ok, domain} <- fetch_domain(context.domains, domain_id),
         {:ok, kind, relation, field} <- member_relation(domain, domain_id, path, context),
         :ok <- validate_source(kind, relation, member, domain_id, entity_id, context) do
      field_type(relation, domain_id, field)
    else
      [_unqualified] -> invalid_member(member)
      {:error, %Error{}} = error -> error
    end
  end

  defp source_type(member, _entity_id, _context), do: invalid_member(member)

  defp invalid_member(member),
    do:
      error(:invalid_field_member, "field member must be domain.field or domain.schema.field", %{
        member: member
      })

  defp fetch_domain(domains, id) do
    case Map.fetch(domains, id) do
      {:ok, domain} -> {:ok, domain}
      :error -> error(:unknown_domain, "field member references unknown domain", %{domain: id})
    end
  end

  # A root field's own name may hold a dot, so the root is tried first.
  defp member_relation(domain, domain_id, path, context) do
    source = source(domain)

    with true <- context.format == @schema_format,
         false <- path in DomainReader.declared_fields(source),
         [key, field] <- String.split(path, ".", parts: 2) do
      case List.keyfind(DomainReader.schemas(domain), key, 0) do
        {_key, relation} ->
          {:ok, :joined, relation, field}

        nil ->
          error(:unknown_domain_schema, "field member references an unknown joined schema", %{
            domain: domain_id,
            schema: key
          })
      end
    else
      _root_field -> {:ok, :root, source, path}
    end
  end

  defp validate_source(kind, relation, member, domain_id, entity_id, context) do
    if entity_id(relation, context.entities) == entity_id and
         (kind == :joined or Map.get(context.roots, domain_id) == entity_id) do
      :ok
    else
      error(:entity_source_mismatch, "a member's source_table must name its entity", %{
        domain: domain_id,
        member: member,
        expected: entity_id,
        actual: DomainReader.source_table(relation)
      })
    end
  end

  defp field_type(relation, domain_id, field) do
    case DomainReader.type(relation, field) do
      nil ->
        error(:unknown_domain_field, "field member references unknown source field", %{
          domain: domain_id,
          field: field
        })

      type ->
        {:ok, type}
    end
  end

  defp storage_type(type, format) do
    with true <- format == @schema_format or Type.store_type?(type),
         {:ok, canonical} <- Type.canonical(type) do
      {:ok, canonical}
    else
      _ -> error(:unsupported_storage_type, "unsupported storage type", %{type: type})
    end
  end

  # Defaults, identity and generated columns

  defp default(nil, _type, _location), do: {:ok, nil}

  defp default(%{"expression" => sql}, _type, location), do: expression(sql, location)

  defp default(value, type, location)
       when is_binary(value) and type in ~w(date time naive_datetime utc_datetime uuid) do
    if value =~ ~r/\A(?:[a-z_][a-z0-9_.]*\(\)|current_\w+)\z/i,
      do: expression(value, location),
      else: {:ok, Expression.literal(value)}
  end

  defp default(value, type, _location)
       when is_binary(value) or is_number(value) or is_boolean(value) or
              (type == "json" and (is_map(value) or is_list(value))),
       do: {:ok, Expression.literal(value)}

  defp default(value, _type, location),
    do: invalid_fact("unsupported default", Map.put(location, :default, value))

  defp expression(sql, location) do
    if Expression.safe?(sql) do
      {:ok, String.trim(sql)}
    else
      error(
        :unsafe_expression,
        "an expression must be one balanced SQL expression",
        Map.put(location, :expression, sql)
      )
    end
  end

  # nil, true (an identity or a database default, resolved later), or SQL.
  defp generated(value, _location) when value in [nil, false], do: {:ok, nil}
  defp generated(true, _location), do: {:ok, true}
  defp generated(%{"expression" => sql}, location), do: expression(sql, location)
  defp generated(sql, location) when is_binary(sql), do: expression(sql, location)
  defp generated(_value, location), do: invalid_fact("invalid generated declaration", location)

  defp identity(value, _type, _location) when value in [nil, false], do: {:ok, nil}

  defp identity(value, type, location) do
    cond do
      not Type.integer?(type) ->
        invalid_fact("an identity column must be a whole number", location)

      value in [true, "by_default", :by_default] ->
        {:ok, :by_default}

      value in ["always", :always] ->
        {:ok, :always}

      true ->
        invalid_fact("identity must be true, by_default or always", location)
    end
  end

  # `generated: true` names no expression: on a whole-number key it is an
  # identity; elsewhere it is satisfied by a default. The domain store ignores it
  # on any other column, so that format does too.
  defp resolve_generated(column, primary_key) do
    cond do
      not column.generated or is_binary(column.generated_expression) ->
        column

      column.name in primary_key and Type.integer?(column.type) and is_nil(column.default) ->
        %{column | generated: false, identity: column.identity || :by_default}

      not is_nil(column.identity) or not is_nil(column.default) ->
        %{column | generated: false}

      true ->
        column
    end
  end

  defp validate_generated(id, columns, context) do
    conflicting =
      Enum.find(columns, fn column ->
        Enum.count([column.default, column.identity, column.generated_expression], & &1) > 1
      end)

    unexplained = Enum.find(columns, &(&1.generated and is_nil(&1.generated_expression)))

    cond do
      conflicting ->
        invalid_fact("a column has one of default, identity and generated", %{
          entity: id,
          concept: conflicting.concept
        })

      unexplained && context.format == @schema_format ->
        invalid_fact("generated needs an expression, a default or an identity", %{
          entity: id,
          concept: unexplained.concept
        })

      true ->
        :ok
    end
  end

  # Entity-wide rules

  defp validate_unique_fields(id, columns) do
    bindings = Enum.flat_map(columns, & &1.members)

    cond do
      duplicate = duplicate(columns, & &1.concept) ->
        error(:duplicate_concept, "entity concepts must be unique", %{
          entity: id,
          concept: duplicate.concept
        })

      duplicate = duplicate(columns, &String.downcase(&1.name)) ->
        error(:duplicate_column, "entity concepts must have unique physical columns", %{
          entity: id,
          concept: duplicate.concept,
          column: duplicate.name
        })

      duplicate = duplicate(bindings, & &1) ->
        error(:duplicate_binding, "a domain field may be bound only once", %{
          entity: id,
          member: duplicate
        })

      true ->
        :ok
    end
  end

  defp duplicate(items, key), do: List.first(items -- Enum.uniq_by(items, key))

  # One key is declared as in the store: a single flagged, non-null concept. A
  # composite key is a list of non-null concepts, in key order.
  defp primary_key(entity, columns) do
    declared = List.wrap(entity["primary_key"])
    flagged = for column <- columns, column.primary_key?, do: column.concept
    selected = Enum.map(declared, fn key -> Enum.find(columns, &(&1.concept == key)) end)

    flags_agree? =
      Enum.sort(flagged) == Enum.sort(declared) or (flagged == [] and length(declared) > 1)

    if declared != [] and declared == Enum.uniq(declared) and flags_agree? and
         Enum.all?(selected, &(&1 != nil and not &1.nullable)) do
      {:ok, Enum.map(selected, & &1.name)}
    else
      error(:invalid_primary_key, "an entity requires one non-null primary key", %{
        entity: entity["id"],
        declared: entity["primary_key"],
        fields: flagged
      })
    end
  end

  # A computed field has no column, so it needs no binding.
  defp validate_complete(id, columns, readers) do
    bound = columns |> Enum.flat_map(& &1.members) |> MapSet.new()

    missing =
      for reader <- readers,
          field <- DomainReader.fields(reader.relation),
          member = "#{reader.member}.#{field}",
          not MapSet.member?(bound, member),
          do: member

    if missing == [] do
      :ok
    else
      error(
        :unbound_domain_fields,
        "every source field must have an explicit physical binding",
        %{entity: id, fields: missing}
      )
    end
  end

  # A domain scopes by its tenant field's own name, so that field must bind the
  # column of the same name, and domains sharing a table must agree on it.
  defp ownership_key(entity, columns, readers) do
    id = entity["id"]
    declared = entity["ownership_key"] || entity["tenant_field"]
    scoped = Enum.filter(readers, & &1.tenant_field)
    aliased = Enum.find(scoped, &(not tenant_bound?(&1, columns)))

    with {:ok, key} <- declared_key(declared, columns, id) do
      keys = Enum.uniq(List.wrap(key) ++ Enum.map(scoped, & &1.tenant_field))

      cond do
        aliased ->
          error(:tenant_column_alias, "a tenant field must bind the column of the same name", %{
            entity: id,
            domain: aliased.member,
            tenant_field: aliased.tenant_field
          })

        length(keys) > 1 ->
          error(:tenant_column_conflict, "a table must have one tenant column", %{
            entity: id,
            tenant_fields: keys
          })

        true ->
          {:ok, List.first(keys)}
      end
    end
  end

  defp declared_key(nil, _columns, _id), do: {:ok, nil}
  defp declared_key(key, columns, id), do: resolve_column(key, columns, id)

  # A joined schema may scope by a tenant column without listing it as a field.
  defp tenant_bound?(%{tenant_field: field, member: member} = reader, columns) do
    unlisted? = not reader.root? and field not in DomainReader.fields(reader.relation)
    Enum.any?(columns, &(&1.name == field and (unlisted? or "#{member}.#{field}" in &1.members)))
  end

  # Constraints and indexes

  defp constraints(entity, table, columns, primary_key) do
    declared = declared_constraints(entity)
    id = entity["id"]

    field_unique =
      for column <- columns, column.unique?, [column.name] != primary_key, do: [column.name]

    field_checks =
      for %{check: check, name: name} when not is_nil(check) <- columns,
          do: %{"name" => bounded_name([table, name], "check"), "expression" => check}

    with {:ok, unique} <-
           map_ok(field_unique ++ declared.unique, &unique_constraint(&1, table, columns, id)),
         {:ok, check} <-
           map_ok(field_checks ++ declared.check, &check_constraint(&1, table, id)),
         unique = Enum.uniq_by(unique, & &1.columns),
         :ok <- validate_constraint_names(unique ++ check, id) do
      {:ok, %{unique: unique, check: check}}
    end
  end

  defp declared_constraints(entity) do
    nested = entity["constraints"] || %{}

    %{
      unique: List.wrap(nested["unique"] || entity["unique_constraints"]),
      check: List.wrap(nested["check"] || entity["check_constraints"]),
      foreign_keys: List.wrap(nested["foreign_keys"] || entity["foreign_keys"])
    }
  end

  defp unique_constraint(columns, table, all, id) when is_list(columns),
    do: unique_constraint(%{"columns" => columns}, table, all, id)

  defp unique_constraint(%{"columns" => [_ | _] = declared} = constraint, table, all, id) do
    with {:ok, columns} <- map_ok(declared, &resolve_column(&1, all, id)),
         {:ok, name} <- name(constraint, [table | columns], "key") do
      {:ok, %{name: name, columns: columns}}
    end
  end

  defp unique_constraint(constraint, _table, _all, id),
    do: error(:invalid_constraint, "invalid unique constraint", %{entity: id, value: constraint})

  defp check_constraint(%{"expression" => sql} = constraint, table, id) do
    with {:ok, sql} <- expression(sql, %{entity: id}),
         {:ok, name} <- name(constraint, [table], "check") do
      {:ok, %{name: name, expression: sql}}
    end
  end

  defp check_constraint(constraint, _table, id),
    do: error(:invalid_constraint, "invalid check constraint", %{entity: id, value: constraint})

  defp validate_constraint_names(constraints, id) do
    case duplicate(constraints, & &1.name) do
      nil ->
        :ok

      duplicate ->
        error(:duplicate_constraint, "constraint names must be unique", %{
          entity: id,
          name: duplicate.name
        })
    end
  end

  defp indexes(entity, table, columns) do
    map_ok(List.wrap(entity["indexes"]), &compile_index(&1, table, columns, entity["id"]))
  end

  defp compile_index(%{"columns" => [_ | _] = declared} = index, table, all, id) do
    method = to_string(index["method"] || "btree")
    predicate = index["where"] || index["predicate"]

    with {:ok, columns} <- map_ok(declared, &resolve_column(&1, all, id)),
         {:ok, name} <- name(index, [table | columns], "index"),
         :ok <- validate_identifier(method, :index_method),
         {:ok, predicate} <- index_predicate(predicate, id) do
      {:ok,
       PhysicalSchema.index(%{
         name: name,
         columns: columns,
         unique: index["unique"] == true,
         method: String.downcase(method),
         predicate: predicate,
         concurrently: index["concurrently"] == true
       })}
    end
  end

  defp compile_index(index, _table, _all, id),
    do: error(:invalid_index, "an index needs columns", %{entity: id, value: index})

  defp index_predicate(nil, _id), do: {:ok, nil}
  defp index_predicate(sql, id), do: expression(sql, %{entity: id})

  defp validate_unique_tables(tables) do
    duplicate =
      duplicate(tables, & &1.id) ||
        duplicate(tables, &{String.downcase(&1.schema), String.downcase(&1.table)})

    if duplicate do
      error(:duplicate_table, "entities must have unique ids and physical tables", %{
        entity: duplicate.id,
        table: duplicate.table
      })
    else
      :ok
    end
  end

  # Index names share one namespace per schema, with the constraints they back.
  defp validate_unique_indexes(tables) do
    names =
      for table <- tables, item <- table.indexes ++ table.constraints.unique do
        {table.schema, item.name}
      end

    case duplicate(names, & &1) do
      nil ->
        :ok

      {schema, name} ->
        error(:duplicate_index, "index names must be unique in a schema", %{
          schema: schema,
          name: name
        })
    end
  end

  # Foreign keys

  defp references(entity, columns) do
    fields =
      for %{reference: reference, name: name} when is_map(reference) <- columns,
          do:
            reference
            |> Map.take(~w(name on_delete on_update tenant_scoped))
            |> Map.merge(%{"columns" => [name], "references" => reference})

    keys = fields ++ declared_constraints(entity).foreign_keys

    map_ok(keys, fn
      %{"columns" => [_ | _] = declared, "references" => target} = key when is_map(target) ->
        with {:ok, columns} <- map_ok(declared, &resolve_column(&1, columns, entity["id"])),
             do: {:ok, %{key: key, columns: columns, target: target}}

      key ->
        error(:invalid_constraint, "invalid foreign key", %{entity: entity["id"], value: key})
    end)
  end

  defp compile_foreign_keys(tables) do
    with {:ok, compiled} <-
           map_ok(tables, fn table ->
             with {:ok, keys} <- map_ok(table.references, &foreign_key(&1, table, tables)),
                  :ok <- validate_constraint_names(all_constraints(table) ++ keys, table.id),
                  do: {:ok, put_in(table.constraints.foreign_keys, keys)}
           end) do
      {:ok, Enum.map(compiled, &add_referenced_keys(&1, compiled))}
    end
  end

  defp all_constraints(table), do: table.constraints.unique ++ table.constraints.check

  defp foreign_key(%{key: key, columns: columns, target: target}, table, tables) do
    with {:ok, parent} <- referenced_table(target, table, tables),
         {:ok, parent_columns} <- referenced_columns(target, parent, table.id),
         :ok <- validate_key_width(columns, parent_columns, table.id),
         {:ok, on_delete} <- action(key["on_delete"] || target["on_delete"], table.id),
         {:ok, on_update} <- action(key["on_update"] || target["on_update"], table.id),
         scoped? = tenant_scoped?(key, columns, table, parent),
         :ok <- validate_scoped_actions(scoped?, [on_delete, on_update], table.id),
         {columns, parent_columns} = scope(scoped?, columns, parent_columns, table, parent),
         {:ok, name} <- name(key, [table.table | columns], "fkey") do
      {:ok,
       PhysicalSchema.foreign_key(%{
         name: name,
         columns: columns,
         references: %{schema: parent.schema, table: parent.table, columns: parent_columns},
         on_delete: on_delete,
         on_update: on_update,
         composite_tenant_fk: scoped?
       })}
    end
  end

  defp referenced_table(target, table, tables) do
    wanted = target["entity"] || target["table"]
    schema = target["schema"] || table.schema

    parent =
      Enum.find(tables, &(&1.id == wanted)) ||
        Enum.find(tables, &(&1.table == wanted and &1.schema == schema))

    if parent do
      {:ok, parent}
    else
      error(:unknown_reference, "a foreign key references an undeclared entity", %{
        entity: table.id,
        references: wanted
      })
    end
  end

  defp referenced_columns(target, parent, id) do
    case List.wrap(target["columns"] || target["column"] || target["concept"]) do
      [] -> {:ok, parent.primary_key}
      declared -> map_ok(declared, &resolve_column(&1, parent.columns, id))
    end
  end

  defp validate_key_width(columns, parent_columns, _id)
       when length(columns) == length(parent_columns),
       do: :ok

  defp validate_key_width(columns, parent_columns, id) do
    error(:invalid_constraint, "a foreign key must match its referenced columns", %{
      entity: id,
      columns: columns,
      references: parent_columns
    })
  end

  defp tenant_scoped?(key, columns, table, parent) do
    key["tenant_scoped"] != false and not is_nil(table.ownership_key) and
      not is_nil(parent.ownership_key) and table.ownership_key not in columns
  end

  defp scope(false, columns, parent_columns, _table, _parent), do: {columns, parent_columns}

  defp scope(true, columns, parent_columns, table, parent) do
    if parent.ownership_key in parent_columns,
      do: {columns, parent_columns},
      else: {[table.ownership_key | columns], [parent.ownership_key | parent_columns]}
  end

  # Set null or default would clear the child's tenant column too.
  defp validate_scoped_actions(true, actions, id) do
    if Enum.any?(actions, &(&1 in ["set_null", "set_default"])) do
      error(
        :unsafe_tenant_fk_action,
        "a tenant-scoped foreign key cannot set its columns to null or default",
        %{entity: id}
      )
    else
      :ok
    end
  end

  defp validate_scoped_actions(false, _actions, _id), do: :ok

  defp action(value, id) do
    action =
      (value || "no_action")
      |> to_string()
      |> String.downcase()
      |> String.replace([" ", "-"], "_")

    if action in @actions,
      do: {:ok, action},
      else: error(:invalid_constraint, "unknown foreign-key action", %{entity: id, action: value})
  end

  # A composite tenant key needs a unique constraint over exactly its columns.
  defp add_referenced_keys(parent, tables) do
    existing = [parent.primary_key | Enum.map(parent.constraints.unique, & &1.columns)]

    needed =
      for table <- tables,
          %{composite_tenant_fk: true, references: target} <- table.constraints.foreign_keys,
          target.schema == parent.schema and target.table == parent.table,
          not Enum.any?(existing, &(Enum.sort(&1) == Enum.sort(target.columns))),
          uniq: true,
          do: %{
            name: bounded_name([parent.table | target.columns], "key"),
            columns: target.columns
          }

    update_in(parent.constraints.unique, &(&1 ++ needed))
  end

  # Bindings: what a domain reads from each table, at its root or through a join.
  # In a schema manifest the members name both. A domain store's members name only
  # roots, so its joins are taken to read the column of each field's own name.

  defp bindings(tables, context) do
    own =
      for table <- tables, column <- table.columns, member <- column.members do
        %{schema: table.schema, table: table.table, column: column.name, member: member}
      end

    joined =
      for schema <- context.joined,
          context.format == @store_format,
          table <- tables,
          table.id == schema.entity,
          field <- DomainReader.fields(schema.relation) do
        %{
          schema: table.schema,
          table: table.table,
          column: field,
          member: "#{schema.member}.#{field}"
        }
      end

    Enum.sort_by(own ++ joined, &{&1.schema, &1.table, &1.column, &1.member})
  end

  # Names

  defp resolve_column(reference, columns, id) do
    reference = to_string(reference)

    case Enum.find(columns, &(&1.name == reference)) ||
           Enum.find(columns, &(&1.concept == reference)) do
      nil ->
        error(:unknown_column, "a constraint or index names an undeclared column", %{
          entity: id,
          column: reference
        })

      column ->
        {:ok, column.name}
    end
  end

  defp name(%{"name" => name}, _parts, _suffix) when is_binary(name) do
    with :ok <- validate_identifier(name, :constraint), do: {:ok, name}
  end

  defp name(_declaration, parts, suffix), do: {:ok, bounded_name(parts, suffix)}

  # Databases truncate long names silently, which would look like drift.
  defp bounded_name(parts, suffix) do
    name = Enum.join(parts ++ [suffix], "_")

    if byte_size(name) <= @max_identifier_bytes do
      name
    else
      digest = :crypto.hash(:sha256, name) |> Base.encode16(case: :lower) |> binary_part(0, 8)
      tail = "_" <> digest <> "_" <> suffix
      binary_part(name, 0, @max_identifier_bytes - byte_size(tail)) <> tail
    end
  end

  defp validate_identifier(identifier, kind) do
    if is_binary(identifier) and identifier =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/ and
         byte_size(identifier) <= @max_identifier_bytes do
      :ok
    else
      error(:invalid_identifier, "invalid #{kind} identifier", %{identifier: identifier})
    end
  end

  # Helpers

  defp stringify(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value
end
