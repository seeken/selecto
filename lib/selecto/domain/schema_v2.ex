defmodule Selecto.Domain.SchemaV2 do
  @moduledoc """
  Domain schema 2 (certification specification 3.0).

  Schema 2 declares tenancy once in a top-level `tenant`, lists a relation's
  fields as the keys of its `columns` (ordered by an optional `field_order`),
  implies a capability entry that only restates its action, and computes the
  domain fingerprint: the lower-case hexadecimal SHA-256 of the RFC 8785 (JSON
  Canonicalization Scheme) serialization of the document without
  `domain_fingerprint`.

  - `jcs/1` - RFC 8785 canonical JSON text
  - `fingerprint/1` - the computed domain fingerprint
  - `validate/1` - the version 2 rules, as a list of `%{code, path}`
  - `migrate/1` - a version 1 document to version 2
  - `to_version_1/1` - the version 1 form of a valid version 2 document, which
    the rest of Selecto's domain contract reads
  - `document?/1` - whether a domain is a (string-keyed) schema 2 document
  - `to_runtime/1` - the atom-keyed runtime form `Selecto.configure/3` reads

  Documents are JSON maps with string keys. Atom keys are read as their names;
  results use string keys.
  """

  import Bitwise, only: [<<<: 2]

  @sources ["trusted_context", "prefix", "filter", "payload"]
  @tenant_keys ["field", "write_field", "satisfied_by", "pins"]
  @max_safe_integer 1 <<< 53

  # ------------------------------------------------------------------ RFC 8785

  @doc """
  Returns the RFC 8785 canonical serialization of a JSON value.

  Object keys sort by their UTF-16 code units and numbers use the ECMAScript
  number format. Integers beyond ±2^53 raise `ArgumentError`. `nil` is null;
  other atoms serialize as strings.
  """
  @spec jcs(term()) :: String.t()
  def jcs(value), do: value |> encode() |> IO.iodata_to_binary()

  defp encode(nil), do: "null"
  defp encode(true), do: "true"
  defp encode(false), do: "false"
  defp encode(value) when is_integer(value), do: integer(value)
  defp encode(value) when is_float(value), do: float(value)
  defp encode(value) when is_binary(value), do: string(value)
  defp encode(value) when is_atom(value), do: value |> Atom.to_string() |> string()

  defp encode(value) when is_list(value),
    do: ["[", value |> Enum.map(&encode/1) |> Enum.intersperse(","), "]"]

  defp encode(value) when is_map(value) and not is_struct(value) do
    members =
      value
      |> Enum.map(fn {key, member} -> {key_name(key), member} end)
      |> Enum.sort_by(fn {key, _member} -> utf16(key) end)
      |> Enum.map(fn {key, member} -> [string(key), ":", encode(member)] end)
      |> Enum.intersperse(",")

    ["{", members, "}"]
  end

  defp encode(value), do: raise(ArgumentError, "not a JSON value: #{inspect(value)}")

  defp key_name(key) when is_binary(key), do: key
  defp key_name(key) when is_atom(key) and key not in [nil, true, false], do: Atom.to_string(key)
  defp key_name(key), do: raise(ArgumentError, "not a JSON object key: #{inspect(key)}")

  defp integer(value) when abs(value) > @max_safe_integer,
    do:
      raise(
        ArgumentError,
        "integer #{value} is outside the range RFC 8785 represents exactly"
      )

  defp integer(value), do: Integer.to_string(value)

  defp float(value) when value == 0, do: "0"

  defp float(value) do
    {digits, n} = shortest(abs(value))
    sign = if value < 0, do: "-", else: ""
    k = byte_size(digits)

    cond do
      k <= n and n <= 21 ->
        sign <> digits <> String.duplicate("0", n - k)

      0 < n and n <= 21 ->
        sign <> binary_part(digits, 0, n) <> "." <> binary_part(digits, n, k - n)

      -6 < n and n <= 0 ->
        sign <> "0." <> String.duplicate("0", -n) <> digits

      true ->
        scientific_float(sign, digits, n, k)
    end
  end

  # The shortest round-trip digits and the point position n: value = 0.digits * 10^n.
  defp shortest(value) do
    text = :erlang.float_to_binary(value, [:short])

    {mantissa, exponent} =
      case String.split(text, ["e", "E"]) do
        [mantissa, exponent] -> {mantissa, String.to_integer(exponent)}
        [mantissa] -> {mantissa, 0}
      end

    {whole, fraction} =
      case String.split(mantissa, ".") do
        [whole, fraction] -> {whole, fraction}
        [whole] -> {whole, ""}
      end

    all = whole <> fraction
    trimmed = String.trim_leading(all, "0")
    point = byte_size(whole) + exponent - (byte_size(all) - byte_size(trimmed))

    digits =
      case String.trim_trailing(trimmed, "0") do
        "" -> "0"
        digits -> digits
      end

    {digits, point}
  end

  defp string(value) do
    escaped =
      for <<byte <- value>>, into: "" do
        escape_byte(byte)
      end

    "\"" <> escaped <> "\""
  end

  defp hex_byte(byte),
    do: byte |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(2, "0")

  defp utf16(key), do: :unicode.characters_to_binary(key, :utf8, {:utf16, :big})

  @doc """
  Returns the domain fingerprint: the lower-case hexadecimal SHA-256 of the
  RFC 8785 serialization of the document without `domain_fingerprint`.
  """
  @spec fingerprint(map()) :: String.t()
  def fingerprint(document) when is_map(document) do
    body = Map.drop(document, ["domain_fingerprint", :domain_fingerprint])
    :crypto.hash(:sha256, jcs(body)) |> Base.encode16(case: :lower)
  end

  # ------------------------------------------------------------------ validation

  @doc "Whether a document declares schema version 2."
  @spec version_2?(term()) :: boolean()
  def version_2?(document) when is_map(document) do
    version = Map.get(document, "schema_version", Map.get(document, :schema_version))
    is_number(version) and version == 2
  end

  def version_2?(_document), do: false

  @doc """
  Returns the version 2 rule errors of a document, each `%{code: atom, path: list}`.

  Everything the version 2 rules do not name is validated as version 1 (see
  `to_version_1/1`).
  """
  @spec validate(term()) :: [%{code: atom(), path: list()}]
  def validate(document) when is_map(document) do
    document = stringify_keys(document)

    []
    |> check_version(document)
    |> check_relations(document)
    |> check_writes_scope(document)
    |> check_tenant(document)
    |> check_fingerprint(document)
    |> Enum.reverse()
  end

  def validate(_document), do: [%{code: :invalid_domain, path: []}]

  defp err(errors, code, path), do: [%{code: code, path: path} | errors]

  defp check_version(errors, document) do
    if version_2?(document),
      do: errors,
      else: err(errors, :invalid_schema_version, ["schema_version"])
  end

  defp check_relations(errors, document) do
    document
    |> relations()
    |> Enum.reduce(errors, fn {path, relation}, errors ->
      columns = Map.get(relation, "columns")

      errors =
        if Map.has_key?(relation, "fields"),
          do: err(errors, :fields_removed, path ++ ["fields"]),
          else: errors

      errors =
        if path == ["source"] and Map.has_key?(relation, "tenant_field"),
          do: err(errors, :tenant_field_removed, path ++ ["tenant_field"]),
          else: errors

      cond do
        not is_map(columns) or map_size(columns) == 0 ->
          err(errors, :invalid_columns, path ++ ["columns"])

        Map.has_key?(relation, "field_order") and
            not names_of?(Map.get(relation, "field_order"), columns) ->
          err(errors, :invalid_field_order, path ++ ["field_order"])

        true ->
          errors
      end
    end)
  end

  # A list of strings naming every key of columns exactly once.
  defp names_of?(names, columns) when is_list(names) do
    Enum.all?(names, &is_binary/1) and length(names) == length(Enum.uniq(names)) and
      MapSet.new(names) == MapSet.new(Map.keys(columns))
  end

  defp names_of?(_names, _columns), do: false

  defp check_writes_scope(errors, document) do
    with %{} = writes <- Map.get(document, "writes"),
         %{} = scope <- Map.get(writes, "scope"),
         true <- Map.has_key?(scope, "tenant") do
      err(errors, :writes_scope_tenant_removed, ["writes", "scope", "tenant"])
    else
      _ -> errors
    end
  end

  defp check_tenant(errors, %{"tenant" => tenant} = document) when is_map(tenant) do
    columns = source_columns(document)

    errors =
      tenant
      |> Map.keys()
      |> Enum.reject(&(&1 in @tenant_keys))
      |> Enum.sort()
      |> Enum.reduce(errors, &err(&2, :unknown_tenant_key, ["tenant", &1]))

    field = Map.get(tenant, "field")

    errors =
      if is_binary(field) and Map.has_key?(columns, field),
        do: errors,
        else: err(errors, :invalid_tenant_field, ["tenant", "field"])

    errors
    |> check_write_field(tenant, field, columns)
    |> check_satisfied_by(tenant)
    |> check_pins(tenant, columns)
  end

  defp check_tenant(errors, %{"tenant" => _tenant}), do: err(errors, :invalid_tenant, ["tenant"])
  defp check_tenant(errors, _document), do: errors

  defp check_write_field(errors, %{"write_field" => write_field}, field, columns) do
    if is_binary(write_field) and Map.has_key?(columns, write_field) and write_field != field,
      do: errors,
      else: err(errors, :invalid_tenant_write_field, ["tenant", "write_field"])
  end

  defp check_write_field(errors, _tenant, _field, _columns), do: errors

  defp check_satisfied_by(errors, %{"satisfied_by" => sources}) do
    valid =
      is_list(sources) and sources != [] and
        length(sources) == length(Enum.uniq(sources)) and
        Enum.all?(sources, &(is_binary(&1) and &1 in @sources))

    if valid,
      do: errors,
      else: err(errors, :invalid_tenant_satisfied_by, ["tenant", "satisfied_by"])
  end

  defp check_satisfied_by(errors, _tenant), do: errors

  defp check_pins(errors, %{"pins" => pins}, columns) when is_list(pins) do
    pins
    |> Enum.with_index()
    |> Enum.reduce(errors, fn {pin, index}, errors ->
      if valid_pin?(pin, columns),
        do: errors,
        else: err(errors, :invalid_tenant_pin, ["tenant", "pins", index])
    end)
  end

  defp check_pins(errors, %{"pins" => _pins}, _columns),
    do: err(errors, :invalid_tenant_pins, ["tenant", "pins"])

  defp check_pins(errors, _tenant, _columns), do: errors

  defp valid_pin?([column, value], columns) when is_binary(column),
    do: Map.has_key?(columns, column) and scalar?(value)

  defp valid_pin?(_pin, _columns), do: false

  defp check_fingerprint(errors, document) do
    case {computed_fingerprint(document), Map.fetch(document, "domain_fingerprint")} do
      {nil, _declared} ->
        err(errors, :domain_fingerprint_unrepresentable, [])

      {_computed, :error} ->
        errors

      {computed, {:ok, computed}} ->
        errors

      {_computed, {:ok, _declared}} ->
        err(errors, :domain_fingerprint_mismatch, ["domain_fingerprint"])
    end
  end

  @doc """
  The fingerprint, or `nil` when the document holds a value RFC 8785 cannot
  represent (an integer beyond ±2^53).
  """
  @spec computed_fingerprint(map()) :: String.t() | nil
  def computed_fingerprint(document) when is_map(document) do
    fingerprint(document)
  rescue
    ArgumentError -> nil
  end

  defp source_columns(document) do
    with %{} = source <- Map.get(document, "source"),
         %{} = columns <- Map.get(source, "columns") do
      columns
    else
      _ -> %{}
    end
  end

  defp relations(document) do
    source =
      case Map.get(document, "source") do
        %{} = source -> [{["source"], source}]
        _ -> []
      end

    schemas =
      case Map.get(document, "schemas") do
        %{} = schemas ->
          schemas
          |> Enum.filter(fn {_name, relation} -> is_map(relation) end)
          |> Enum.sort_by(fn {name, _relation} -> name end)
          |> Enum.map(fn {name, relation} -> {["schemas", name], relation} end)

        _ ->
          []
      end

    source ++ schemas
  end

  defp scalar?(value),
    do: is_binary(value) or is_number(value) or is_boolean(value)

  # ------------------------------------------------------------------ migration

  @doc """
  Migrates a valid version 1 document to version 2.

  Returns `{:ok, %{document: v2, diagnostics: diagnostics}}`, where diagnostics
  always starts with `%{code: :domain_schema_deprecated}` and includes
  `%{code: :declared_fingerprint_dropped, value: declared}` when the input
  declared a fingerprint, or `{:refused, %{code: atom, path: list}}` for what
  the migration cannot place.
  """
  @spec migrate(term()) ::
          {:ok, %{document: map(), diagnostics: [map()]}}
          | {:refused, %{code: atom(), path: list()}}
  def migrate(v1) when is_map(v1) do
    doc = stringify_keys(v1)

    with 1 <- Map.get(doc, "schema_version", 1),
         :ok <- Selecto.Domain.WriteScope.validate_requirements(Map.get(doc, "writes")) do
      doc
      |> Map.put("schema_version", 2)
      |> migrate_fields()
      |> migrate_tenancy()
      |> migrate_finish()
    else
      {:error, message} ->
        {:refused,
         %{code: :invalid_domain, path: ~w(writes scope tenant required), message: message}}

      _ ->
        refuse(:not_version_1, ["schema_version"])
    end
  end

  def migrate(_v1), do: refuse(:not_version_1, ["schema_version"])

  defp refuse(code, path), do: {:refused, %{code: code, path: path}}

  defp migrate_fields(doc) do
    doc
    |> relations()
    |> Enum.reduce_while({:ok, doc}, fn {path, relation}, {:ok, doc} ->
      case Map.pop(relation, "fields", :absent) do
        {:absent, _relation} ->
          {:cont, {:ok, doc}}

        {fields, relation} ->
          migrate_relation_fields(relation, fields, doc, path)
      end
    end)
  end

  # An Elixir-authored domain names its fields with atoms; keys are already
  # strings (stringify_keys), so names compare as strings too.
  defp field_names(fields) when is_list(fields) do
    Enum.map(fields, fn
      name when is_atom(name) and name not in [nil, true, false] -> Atom.to_string(name)
      name -> name
    end)
  end

  defp field_names(fields), do: fields

  defp migrate_tenancy({:refused, _refusal} = refused), do: refused

  defp migrate_tenancy({:ok, doc}) do
    {tenant_field, doc} =
      case Map.get(doc, "source") do
        %{} = source ->
          {tenant_field, source} = Map.pop(source, "tenant_field")
          {tenant_field, Map.put(doc, "source", source)}

        _ ->
          {nil, doc}
      end

    {scope_tenant, doc} = pop_scope_tenant(doc)

    if is_nil(tenant_field) and is_nil(scope_tenant) do
      {:ok, doc}
    else
      migrate_tenant_scope(scope_tenant, tenant_field, doc)
    end
  end

  defp pop_scope_tenant(%{"writes" => %{"scope" => %{} = scope} = writes} = doc) do
    {scope_tenant, scope} = Map.pop(scope, "tenant")

    writes =
      if map_size(scope) == 0,
        do: Map.delete(writes, "scope"),
        else: Map.put(writes, "scope", scope)

    doc =
      if map_size(writes) == 0,
        do: Map.delete(doc, "writes"),
        else: Map.put(doc, "writes", writes)

    {scope_tenant, doc}
  end

  defp pop_scope_tenant(doc), do: {nil, doc}

  defp scope_sources(%{"satisfied_by" => sources}) when is_list(sources), do: sources
  defp scope_sources(%{"satisfied_by" => _sources}), do: nil
  defp scope_sources(%{"sources" => sources}) when is_list(sources), do: sources
  defp scope_sources(_scope_tenant), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp move_tenant_pins(%{"required_filters" => filters} = doc, tenant) when is_list(filters) do
    tenant_columns = Enum.reject([tenant["field"], tenant["write_field"]], &is_nil/1)

    {pins, kept} =
      Enum.split_with(filters, fn
        [column, value] -> column in tenant_columns and scalar?(value)
        _entry -> false
      end)

    tenant = if pins == [], do: tenant, else: Map.put(tenant, "pins", pins)

    doc =
      if kept == [],
        do: Map.delete(doc, "required_filters"),
        else: Map.put(doc, "required_filters", kept)

    Map.put(doc, "tenant", tenant)
  end

  defp move_tenant_pins(doc, tenant), do: Map.put(doc, "tenant", tenant)

  defp migrate_finish({:refused, _refusal} = refused), do: refused

  defp migrate_finish({:ok, doc}) do
    doc = drop_implied_capabilities(doc)

    case Map.pop(doc, "domain_fingerprint", :absent) do
      {:absent, doc} ->
        {:ok, %{document: doc, diagnostics: [deprecated()]}}

      {declared, doc} ->
        {:ok,
         %{
           document: doc,
           diagnostics: [deprecated(), %{code: :declared_fingerprint_dropped, value: declared}]
         }}
    end
  end

  defp deprecated, do: %{code: :domain_schema_deprecated}

  defp drop_implied_capabilities(%{"capabilities" => %{} = capabilities} = doc) do
    actions =
      case Map.get(doc, "actions") do
        %{} = actions -> actions
        _ -> %{}
      end

    capabilities =
      actions
      |> Enum.sort_by(fn {id, _action} -> id end)
      |> Enum.reduce(capabilities, fn {id, action}, capabilities ->
        with %{} <- action,
             name when is_binary(name) <- Map.get(action, "capability"),
             operation when is_binary(operation) <- action_operation(action),
             %{} = entry <- Map.get(capabilities, name),
             true <- implied_entry?(entry, id, operation) do
          Map.delete(capabilities, name)
        else
          _ -> capabilities
        end
      end)

    if map_size(capabilities) == 0,
      do: Map.delete(doc, "capabilities"),
      else: Map.put(doc, "capabilities", capabilities)
  end

  defp drop_implied_capabilities(doc), do: doc

  defp action_operation(action) do
    case Map.get(action, "execution") do
      %{} = execution -> Map.get(execution, "operation")
      _ -> nil
    end
  end

  defp implied_entry?(entry, id, operation) do
    operations = Map.get(entry, "operations")

    Enum.sort(Map.keys(entry)) == ["action", "operations"] and entry["action"] == id and
      is_list(operations) and length(operations) == length(Enum.uniq(operations)) and
      Enum.sort(operations) == Enum.sort(Enum.uniq(["action", operation]))
  end

  # ------------------------------------------------------------------ version 1

  @doc """
  Returns the version 1 form of a valid version 2 document: the inverse of
  `migrate/1`, which the rest of Selecto's domain contract reads.
  """
  @spec to_version_1(map()) :: map()
  def to_version_1(v2) when is_map(v2) do
    doc =
      v2
      |> stringify_keys()
      |> Map.delete("domain_fingerprint")
      |> Map.put("schema_version", 1)

    doc =
      doc
      |> relations()
      |> Enum.reduce(doc, fn {path, relation}, doc ->
        {order, relation} = Map.pop(relation, "field_order")

        fields =
          case {order, Map.get(relation, "columns")} do
            {order, _columns} when is_list(order) -> order
            {_order, %{} = columns} -> sorted_names(Map.keys(columns))
            _ -> []
          end

        put_in(doc, path, Map.put(relation, "fields", fields))
      end)

    doc
    |> restore_tenant()
    |> restore_capabilities()
  end

  defp restore_tenant(%{"tenant" => %{} = tenant} = doc) do
    doc = Map.delete(doc, "tenant")
    field = Map.get(tenant, "field")

    source =
      case Map.get(doc, "source") do
        %{} = source -> source
        _ -> %{}
      end

    doc = Map.put(doc, "source", Map.put(source, "tenant_field", field))

    # The one tenant declaration bounds writes too, so it always restores
    # writes.scope.tenant: the explicit public write authority of version 1.
    scope =
      %{"required" => true, "field" => Map.get(tenant, "write_field") || field}
      |> then(fn scope ->
        if Map.has_key?(tenant, "satisfied_by"),
          do: Map.put(scope, "satisfied_by", tenant["satisfied_by"]),
          else: scope
      end)

    writes =
      case Map.get(doc, "writes") do
        %{} = writes -> writes
        _ -> %{}
      end

    writes_scope =
      case Map.get(writes, "scope") do
        %{} = writes_scope -> writes_scope
        _ -> %{}
      end

    doc = Map.put(doc, "writes", Map.put(writes, "scope", Map.put(writes_scope, "tenant", scope)))

    # Pins lead, as tenant pins usually do in version 1.
    restore_tenant_pins(tenant, doc)
  end

  defp restore_tenant(doc), do: Map.delete(doc, "tenant")

  # ------------------------------------------------------------------ runtime form

  @doc """
  Whether a domain is a schema 2 document: a JSON-shaped map whose string key
  `"schema_version"` is the number 2.

  An Elixir-authored domain with the atom key `schema_version: 2` is not one:
  before specification 3.0, Elixir domains used that atom-keyed version for
  their own projection sections, and `Selecto.configure/3` keeps reading them
  as authored.
  """
  @spec document?(term()) :: boolean()
  def document?(%_{}), do: false

  def document?(domain) when is_map(domain) do
    version = Map.get(domain, "schema_version")
    is_number(version) and version == 2
  end

  def document?(_domain), do: false

  @doc """
  Returns the runtime domain `Selecto.configure/3` reads for a valid schema 2
  document: its version 1 form (`to_version_1/1`, so `tenant` becomes
  `source.tenant_field` and `writes.scope.tenant`) with the atom structural
  keys of an Elixir-authored domain, carrying the computed fingerprint as
  `domain_fingerprint`.

  Relations (`source`, `schemas`), their columns and associations, `joins` and
  `writes` take atom keys, and their field, relation and type references
  become atoms; `[column, value]` entries of `required_filters` become
  `{column, value}`. Column metadata such as `description` is kept. Other
  sections keep their authored content under an atom section key. Call
  `validate/1` first: this does not check the document.

  Field and section names become atoms, so pass only server-owned documents.
  """
  @spec to_runtime(map()) :: map()
  def to_runtime(v2) when is_map(v2) do
    fingerprint = fingerprint(v2)

    v2
    |> to_version_1()
    |> Map.new(fn {key, value} -> runtime_section(key, value) end)
    |> Map.put(:domain_fingerprint, fingerprint)
  end

  defp runtime_section("source", relation), do: {:source, runtime_relation(relation)}

  # A joined relation's redact_fields is required at runtime; none is declared
  # as an empty list, as Elixir-authored domains write it.
  defp runtime_section("schemas", schemas) when is_map(schemas),
    do:
      {:schemas,
       Map.new(schemas, fn {id, relation} ->
         relation = runtime_relation(relation)

         relation =
           if is_map(relation), do: Map.put_new(relation, :redact_fields, []), else: relation

         {atom(id), relation}
       end)}

  defp runtime_section("joins", joins), do: {:joins, runtime_joins(joins)}
  defp runtime_section("writes", writes), do: {:writes, runtime_tree(writes)}

  defp runtime_section("required_filters", filters) when is_list(filters),
    do: {:required_filters, Enum.map(filters, &runtime_filter/1)}

  defp runtime_section(key, value), do: {atom(key), value}

  @relation_atom_lists ["fields", "redact_fields"]

  defp runtime_relation(relation) when is_map(relation) do
    Map.new(relation, fn
      {"columns", columns} when is_map(columns) ->
        {:columns, Map.new(columns, fn {name, spec} -> {atom(name), runtime_tree(spec)} end)}

      {"associations", associations} when is_map(associations) ->
        {:associations,
         Map.new(associations, fn {name, spec} -> {atom(name), runtime_tree(spec)} end)}

      {"primary_key", keys} when is_list(keys) ->
        {:primary_key, Enum.map(keys, &atom/1)}

      # Read by Selecto.Domain.TableFilters as they are written.
      {"required_filters", filters} ->
        {:required_filters, filters}

      {key, value} ->
        {atom(key), runtime_value(key, value)}
    end)
  end

  defp runtime_relation(relation), do: relation

  defp runtime_joins(joins) when is_map(joins),
    do: Map.new(joins, fn {id, join} -> {atom(id), runtime_join(join)} end)

  defp runtime_joins(joins), do: joins

  defp runtime_join(join) when is_map(join) do
    Map.new(join, fn
      {"joins", joins} -> {:joins, runtime_joins(joins)}
      {key, value} -> {atom(key), runtime_value(key, value)}
    end)
  end

  defp runtime_join(join), do: join

  # Structural keys and field and relation names become atoms through
  # Selecto.Identifier, which validates each name and bounds how many new
  # atoms the VM may ever create. Converting them all keeps the runtime form
  # the same whichever modules happen to be loaded. Enumeration values go
  # through known_atom/1 instead (see runtime_value/2).
  @atom_values [
    "display_field",
    "field",
    "owner_key",
    "primary_key",
    "queryable",
    "related_key",
    "source_scope_key",
    "tag_field",
    "target_scope_key",
    "tenant_field"
  ]
  @enum_values ["cardinality", "hierarchy_type", "type"]

  defp runtime_tree(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {atom(key), runtime_value(key, value)} end)

  defp runtime_tree(value), do: value

  # An enumeration value (a join or column type, a hierarchy type, a
  # cardinality) from an untrusted document never creates an atom: a name
  # Selecto knows maps to its atom, anything else stays a string and is
  # refused where it is read (an unknown join type, for one).
  defp runtime_value(key, value) when key in @enum_values and is_binary(value),
    do: known_atom(value)

  defp runtime_value(key, value) when key in @atom_values and is_binary(value), do: atom(value)

  defp runtime_value(key, values) when key in @relation_atom_lists and is_list(values),
    do: Enum.map(values, &atom/1)

  # The tables of a nested row's domain.
  defp runtime_value("source", relation) when is_map(relation), do: runtime_relation(relation)

  defp runtime_value("schemas", schemas) when is_map(schemas),
    do: Map.new(schemas, fn {id, relation} -> {atom(id), runtime_relation(relation)} end)

  # Its own filters.
  defp runtime_value("required_filters", filters) when is_list(filters),
    do: Enum.map(filters, &runtime_filter/1)

  defp runtime_value(_key, value) when is_map(value), do: runtime_tree(value)
  defp runtime_value(_key, value), do: value

  defp runtime_filter([field, value]) when is_binary(field), do: {field, value}
  defp runtime_filter(filter), do: filter

  defp atom(value) when is_binary(value), do: Selecto.Identifier.to_atom!(value)
  defp atom(value), do: value

  defp known_atom(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> value
  end

  defp restore_capabilities(%{"actions" => %{} = actions} = doc) do
    actions
    |> Enum.sort_by(fn {id, _action} -> id end)
    |> Enum.reduce(doc, fn {id, action}, doc ->
      capabilities =
        case Map.get(doc, "capabilities") do
          %{} = capabilities -> capabilities
          _ -> nil
        end

      with %{} <- action,
           name when is_binary(name) <- Map.get(action, "capability"),
           operation when is_binary(operation) <- action_operation(action),
           false <- is_map(capabilities) and Map.has_key?(capabilities, name) do
        entry = %{"action" => id, "operations" => ["action", operation]}
        Map.put(doc, "capabilities", Map.put(capabilities || %{}, name, entry))
      else
        _ -> doc
      end
    end)
  end

  defp restore_capabilities(doc), do: doc

  # ------------------------------------------------------------------ helpers

  defp sorted_names(names), do: Enum.sort_by(names, &utf16/1)

  defp stringify_keys(%_{} = struct), do: struct

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {stringify_key(key), stringify_keys(value)} end)
  end

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(value), do: value

  defp stringify_key(key) when is_atom(key) and key not in [nil, true, false],
    do: Atom.to_string(key)

  defp stringify_key(key), do: key

  defp migrate_relation_fields(relation, fields, doc, path) do
    columns = Map.get(relation, "columns")
    fields = field_names(fields)

    if is_map(columns) and names_of?(fields, columns) do
      relation =
        if fields == sorted_names(Map.keys(columns)),
          do: relation,
          else: Map.put(relation, "field_order", fields)

      {:cont, {:ok, put_in(doc, path, relation)}}
    else
      {:halt, refuse(:domain_migration_ambiguous, path ++ ["fields"])}
    end
  end

  defp migrate_tenant_scope(scope_tenant, tenant_field, doc) do
    scope_field =
      case scope_tenant do
        %{"field" => field} -> field
        %{} -> Map.get(scope_tenant, "tenant_field")
        _ -> nil
      end

    case tenant_field || scope_field do
      nil ->
        refuse(:domain_migration_ambiguous, ["writes", "scope", "tenant"])

      field ->
        tenant =
          %{"field" => field}
          |> maybe_put("write_field", if(scope_field != field, do: scope_field))
          |> maybe_put("satisfied_by", scope_sources(scope_tenant))

        {:ok, move_tenant_pins(doc, tenant)}
    end
  end

  defp scientific_float(sign, digits, n, k) do
    e = n - 1
    fraction = if k > 1, do: "." <> binary_part(digits, 1, k - 1), else: ""
    exponent = if e >= 0, do: "+" <> Integer.to_string(e), else: Integer.to_string(e)
    sign <> binary_part(digits, 0, 1) <> fraction <> "e" <> exponent
  end

  defp escape_byte(byte) do
    case byte do
      ?" -> "\\\""
      ?\\ -> "\\\\"
      ?\b -> "\\b"
      ?\f -> "\\f"
      ?\n -> "\\n"
      byte -> escape_terminal_byte(byte)
    end
  end

  defp restore_tenant_pins(tenant, doc) do
    case Map.get(tenant, "pins") do
      [_ | _] = pins ->
        existing =
          case Map.get(doc, "required_filters") do
            filters when is_list(filters) -> filters
            _ -> []
          end

        Map.put(doc, "required_filters", pins ++ existing)

      _ ->
        doc
    end
  end

  defp escape_terminal_byte(byte) do
    case byte do
      ?\r -> "\\r"
      ?\t -> "\\t"
      byte when byte < 0x20 -> "\\u00" <> hex_byte(byte)
      byte -> <<byte>>
    end
  end
end
