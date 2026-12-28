defmodule Selecto.Domain do
  @moduledoc """
  Normalization, validation, projection, composition, and inspection for the
  versioned Selecto domain contract.

  `Selecto.configure/3` consumes and separately validates the authored runtime
  map; it does not replace that map with this module's normalized envelope.
  Callers use this module when they need the complete schema-v1 contract or a
  stable, read-only consumer projection.
  """

  use Selecto.Domain.Constants

  alias Selecto.Analytics.Unit
  alias Selecto.Domain.Check.TenantPaths
  alias Selecto.Domain.Compose
  alias Selecto.Domain.CompositionContract
  alias Selecto.Domain.ConsumerProjectionRelease
  alias Selecto.Domain.Contract
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.Diagnostics
  alias Selecto.Domain.EditorNormalization
  alias Selecto.Domain.Inspector
  alias Selecto.Domain.JsonRuntime
  alias Selecto.Domain.NestedCapabilityMatrix
  alias Selecto.Domain.Projector
  alias Selecto.Domain.SchemaV2
  alias Selecto.Domain.Sections
  alias Selecto.Domain.Shared.Map, as: MapHelpers
  alias Selecto.Domain.Shorthand
  alias Selecto.Domain.V3
  alias Selecto.Domain.Values

  @current_schema_version 1
  @map_sections [
    :source,
    :schemas,
    :joins,
    :filters,
    :functions,
    :query_members,
    :query_library,
    :ratio_measures,
    :path_aliases,
    :rules,
    :operations,
    :experiences,
    :published_views,
    :detail_actions,
    :editors,
    :components,
    :imports,
    :columns,
    :custom_columns,
    :json_schemas,
    :subfilters,
    :window_functions,
    :pagination,
    :retarget,
    :writes,
    :actions,
    :events,
    :capabilities,
    :source_relationships,
    :choice_sources,
    :co_domains
  ]
  @list_sections [
    :default_selected,
    :required_selected,
    :required_filters,
    :required_order_by,
    :required_group_by,
    :domain_dependencies,
    :redact_fields
  ]

  @doc """
  Normalizes an authored domain map into a compatibility-safe contract.

  The normalizer currently:

  - infers `schema_version` as `1` when it is missing
  - preserves optional `domain_version` metadata as an opaque authored-domain
    version label
  - preserves optional `domain_fingerprint` metadata as an opaque authored-domain
    content identity label
  - expands supported field-level choice-source shorthand into canonical
    `source_relationships`, `choice_sources`, and field reference bindings
  - expands `source.columns.*.write` and `source.associations.*.write`
    authoring shorthand into canonical `writes.fields` and
    `writes.relationships` registries
  - reports duplicate colocated/canonical write declarations as fail-closed
    authoring errors rather than choosing precedence
  - classifies authored top-level sections as canonical, projection, proposed,
    or unknown
  - exposes current query, write, action, capability, relationship, choice,
    dependency, operation, experience, and import registries without rewriting existing
    runtime behavior

  Returns `{:ok, normalized, diagnostics}` for maps and `{:error, diagnostics}`
  for non-map inputs.
  """
  @spec normalize(term()) :: {:ok, map(), Diagnostics.t()} | {:error, Diagnostics.t()}
  def normalize(domain) when is_map(domain) do
    # Schema 2 goes through validate/1: Elixir domains used schema_version 2
    # for their own projection sections before specification 3.0, so
    # normalize/1 keeps reading them as before.
    if not SchemaV2.version_2?(domain) and top_level_tenant?(domain),
      do: {:error, top_level_tenant_diagnostics()},
      else: normalize_version_1(domain)
  end

  def normalize(_domain) do
    diagnostics =
      Diagnostics.new(
        errors: [
          %{
            code: :invalid_domain,
            message: "Selecto domains must be maps"
          }
        ]
      )

    {:error, diagnostics}
  end

  defp version_1_form(domain) do
    domain
    |> SchemaV2.to_version_1()
    |> Map.put("domain_fingerprint", SchemaV2.fingerprint(domain))
  end

  # A top-level tenant is schema 2's; on any other document it would be
  # ignored and the domain loaded without its tenant, so it refuses.
  defp top_level_tenant?(domain),
    do: Map.has_key?(domain, "tenant") or Map.has_key?(domain, :tenant)

  defp top_level_tenant_diagnostics do
    Diagnostics.new(
      errors: [
        %{
          code: :unknown_domain_key,
          path: ["tenant"],
          keys: ["tenant"],
          message: "a top-level tenant needs schema_version 2"
        }
      ]
    )
  end

  defp schema_v2_diagnostics(errors) do
    Diagnostics.new(
      errors: Enum.map(errors, &schema_v2_error/1),
      schema_version: 2,
      schema_version_inferred: false
    )
  end

  defp normalize_version_1(domain) do
    {:ok, normalized, diagnostics} = normalize_lowered(domain)

    case Selecto.Rule.FieldRules.lower(normalized.domain) do
      {:ok, lowered, origins} ->
        result =
          normalized_domain(
            domain,
            lowered,
            normalized.schema_version,
            normalized.domain_version,
            normalized.domain_fingerprint,
            normalized.sections
          )

        {:ok, Map.put(result, :rule_origins, origins), diagnostics}

      {:error, errors} ->
        {:error, %{diagnostics | errors: diagnostics.errors ++ errors}}
    end
  end

  defp collect_version_1(domain) do
    {:ok, normalized, diagnostics} = normalize_lowered(domain)

    case Selecto.Rule.FieldRules.collect(normalized.domain) do
      {:ok, lowered, origins, errors, locations} ->
        result =
          normalized_domain(
            domain,
            lowered,
            normalized.schema_version,
            normalized.domain_version,
            normalized.domain_fingerprint,
            normalized.sections
          )

        {:ok, result |> Map.put(:rule_origins, origins) |> maybe_rule_locations(locations),
         %{diagnostics | errors: diagnostics.errors ++ errors}}

      {:error, errors} ->
        {:ok, normalized, %{diagnostics | errors: diagnostics.errors ++ errors}}
    end
  end

  defp maybe_rule_locations(result, locations) when map_size(locations) == 0, do: result
  defp maybe_rule_locations(result, locations), do: Map.put(result, :rule_locations, locations)

  defp normalize_lowered(domain) do
    {schema_version, schema_version_inferred, schema_version_warnings} = schema_version(domain)
    domain_version = domain_version(domain)
    domain_fingerprint = domain_fingerprint(domain)
    sections = Sections.classify_top_level_keys(domain)

    diagnostics =
      Diagnostics.new(
        errors: Shorthand.authoring_errors(domain),
        warnings: schema_version_warnings ++ section_shape_warnings(domain),
        sections: sections,
        schema_version: schema_version,
        schema_version_inferred: schema_version_inferred
      )

    canonical_domain =
      domain
      |> Map.put(:schema_version, schema_version)
      |> maybe_put_domain_version(domain_version)
      |> maybe_put_domain_fingerprint(domain_fingerprint)
      |> Shorthand.normalize_authoring_shorthand()
      |> EditorNormalization.normalize()
      |> Unit.normalize_domain_columns()
      |> Selecto.RatioMeasures.decorate()
      |> Values.decorate()

    {:ok,
     normalized_domain(
       domain,
       canonical_domain,
       schema_version,
       domain_version,
       domain_fingerprint,
       sections
     ), diagnostics}
  end

  @doc "Applies a declared string field's text_case to a scalar write or import value."
  @spec normalize_field_value(map(), atom() | String.t(), term()) :: term()
  def normalize_field_value(domain, field, value)
      when is_map(domain) and (is_atom(field) or is_binary(field)) and is_binary(value) do
    column = field_column(domain, field)

    case MapHelpers.map_value(column, :text_case) do
      case_mode when case_mode in [:uppercase, "uppercase"] -> String.upcase(value)
      case_mode when case_mode in [:lowercase, "lowercase"] -> String.downcase(value)
      _ -> value
    end
  end

  def normalize_field_value(_domain, _field, value), do: value

  @doc """
  Returns a field's description by field path (`"total"`, `"customer.name"`),
  or `nil` when its column declares none.

  Accepts an authored domain (atom or string keys, schema 1 or 2) or a
  normalized one. Like other field metadata, a caller showing the description
  to someone should first check that the field is public.
  """
  @spec field_description(map(), atom() | String.t()) :: String.t() | nil
  def field_description(domain, field)
      when is_map(domain) and (is_atom(field) or is_binary(field)) do
    domain
    |> metadata_form()
    |> field_column(field)
    |> MapHelpers.map_value(:description)
    |> description_text()
  end

  def field_description(_domain, _field), do: nil

  @doc """
  Returns the description of a `components.filter_choices` entry by its field
  path, or `nil` when the entry declares none.
  """
  @spec filter_choice_description(map(), atom() | String.t()) :: String.t() | nil
  def filter_choice_description(domain, field)
      when is_map(domain) and (is_atom(field) or is_binary(field)) do
    domain
    |> MapHelpers.map_value(:components)
    |> MapHelpers.map_value(:filter_choices)
    |> fetch_domain_entry(to_string(field))
    |> MapHelpers.map_value(:description)
    |> description_text()
  end

  def filter_choice_description(_domain, _field), do: nil

  defp description_text(description) when is_binary(description), do: description
  defp description_text(_description), do: nil

  defp metadata_form(domain) do
    if SchemaV2.version_2?(domain), do: SchemaV2.to_version_1(domain), else: domain
  end

  # The column definition of a root field or a one-hop association field.
  defp field_column(domain, field) do
    case field |> to_string() |> String.split(".") do
      [name] ->
        domain
        |> MapHelpers.map_value(:source)
        |> MapHelpers.map_value(:columns)
        |> fetch_domain_entry(name)

      [association, name] ->
        root = MapHelpers.map_value(domain, :source)
        association_spec = MapHelpers.relation_association(root, association)
        schema_id = MapHelpers.map_value(association_spec, :queryable)
        schemas = MapHelpers.map_value(domain, :schemas)

        schemas
        |> fetch_domain_entry(schema_id)
        |> MapHelpers.map_value(:columns)
        |> fetch_domain_entry(name)

      _ ->
        nil
    end
  end

  @doc "Declared field synonyms in authored order, including internal and redacted fields."
  defdelegate field_synonyms(domain, path), to: Selecto.Domain.Synonyms

  @doc "Declared source association synonyms in authored order."
  defdelegate association_synonyms(domain, name), to: Selecto.Domain.Synonyms

  @doc "Declared domain synonyms in authored order."
  defdelegate synonyms(domain), to: Selecto.Domain.Synonyms

  @doc "Resolves an ASCII-case-insensitive term to every matching public field and association."
  defdelegate resolve_term(domain, term), to: Selecto.Domain.Synonyms

  @doc "The short names declared for association paths, each with its path. See `Selecto.PathAliases`."
  defdelegate path_aliases(domain), to: Selecto.PathAliases, as: :aliases

  @doc "The full path of a field name that may start with a path alias."
  defdelegate full_path(domain, name), to: Selecto.PathAliases

  @doc "Returns declared one-to-one inline-values foreign keys by owner field."
  @spec values_foreign_keys(map()) :: map()
  def values_foreign_keys(domain) when is_map(domain) do
    {keys, _errors} = Values.foreign_keys(domain)

    Map.new(keys, fn {field, spec} ->
      {field,
       %{
         association: spec.association,
         display_name: spec.display_name,
         value_field: spec.value_field,
         values: Enum.map(spec.options, & &1.value)
       }}
    end)
  end

  defp fetch_domain_entry(map, key) when is_map(map) and not is_nil(key) do
    case MapHelpers.fetch_key(map, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  defp fetch_domain_entry(_, _), do: nil

  @doc """
  Normalizes an authored domain and validates it against the schema-v1 contract.

  Runtime configuration uses `Selecto.DomainValidator` for its authored-map
  checks. Domain producers should use this function as the portable contract
  boundary in addition to runtime validation.

  A domain declaring `schema_version: 2` is checked against the domain schema 2
  rules (`Selecto.Domain.SchemaV2.validate/1`, errors carry the rule code and
  path) and then against the schema-v1 contract on its version 1 form
  (`Selecto.Domain.SchemaV2.to_version_1/1`); the normalized domain is that
  version 1 form and the diagnostics report `schema_version: 2`. A schema 1
  domain validates exactly as before: `Selecto.Domain.SchemaV2.migrate/1`
  reports `:domain_schema_deprecated` with its schema 2 form.

  """
  @spec validate(term()) :: {:ok, map(), Diagnostics.t()} | {:error, Diagnostics.t()}
  def validate(domain) do
    if V3.Check.version_3?(domain) do
      validate_version_3(domain)
    else
      validated = validate_part(domain)

      case {TenantPaths.errors(domain), validated} do
        {[], validated} ->
          validated

        {errors, {:ok, _normalized, diagnostics}} ->
          {:error, %{diagnostics | errors: errors}}

        {errors, {:error, diagnostics}} ->
          {:error, Map.update!(diagnostics, :errors, &TenantPaths.first(errors, &1, domain))}
      end
    end
  end

  defp validate_version_3(domain) do
    case V3.Check.check(domain) do
      [] ->
        diagnostics =
          Diagnostics.new(
            warnings: V3.Check.warnings(domain),
            schema_version: 3,
            schema_version_inferred: false
          )

        {:ok,
         %{
           schema_version: 3,
           domain: domain,
           authored_domain: domain,
           domain_fingerprint: V3.Decode.fingerprint(domain)
         }, diagnostics}

      findings ->
        {:error,
         Diagnostics.new(
           errors: findings,
           schema_version: 3,
           schema_version_inferred: false
         )}
    end
  end

  @doc false
  # Why the paths between the tables of a whole domain refuse it, for a host that loads
  # domains without `validate/1`.
  @spec path_errors(term()) :: [map()]
  def path_errors(domain), do: TenantPaths.errors(domain)

  @doc false
  # The same without the paths between tenants, for a domain that may be nested in another
  # one: only the whole domain shows whose rows an owned child has.
  @spec validate_part(term()) :: {:ok, map(), Diagnostics.t()} | {:error, Diagnostics.t()}
  def validate_part(domain) do
    result =
      if SchemaV2.version_2?(domain) do
        validate_version_2(domain)
      else
        validate_version_1(domain)
      end

    nested_errors = native_nested_errors(domain)

    case result do
      {:ok, _, _} when nested_errors == [] ->
        result

      {:ok, _, diagnostics} ->
        {:error, %{diagnostics | errors: nested_errors}}

      {:error, diagnostics} ->
        {:error, %{diagnostics | errors: diagnostics.errors ++ nested_errors}}
    end
  end

  # Each nested declaration is a domain root under the admission table's D.
  # Contract.Writes validates the relationship itself without recursing again.
  defp native_nested_errors(domain) when is_map(domain) do
    writes = Core.map_value(domain, :writes)

    relationships =
      if is_map(writes), do: Core.map_value(writes, :relationships)

    if is_map(relationships) do
      Enum.flat_map(relationships, fn {name, spec} ->
        child = if is_map(spec), do: Core.map_value(spec, :domain)

        if is_map(child) do
          case validate_part(child) do
            {:ok, _, _} ->
              []

            {:error, diagnostics} ->
              Enum.map(diagnostics.errors, fn error ->
                Map.update(
                  error,
                  :path,
                  [:writes, :relationships, name, :domain],
                  &([:writes, :relationships, name, :domain] ++ &1)
                )
              end)
          end
        else
          []
        end
      end)
    else
      []
    end
  end

  defp native_nested_errors(_), do: []

  # Schema 2: its own rules first, then the schema-v1 contract on the version 1
  # form it maps to. The normalized domain is that version 1 form.
  defp validate_version_2(domain) do
    case SchemaV2.validate(domain) do
      [] ->
        # The computed fingerprint is the domain's identity, so the version 1
        # form carries it as domain_fingerprint.
        case validate_version_1(version_1_form(domain)) do
          {:ok, normalized, diagnostics} -> {:ok, normalized, version_2_diagnostics(diagnostics)}
          {:error, diagnostics} -> {:error, version_2_diagnostics(diagnostics)}
        end

      errors ->
        {:error, schema_v2_diagnostics(errors)}
    end
  end

  defp version_2_diagnostics(diagnostics), do: %{diagnostics | schema_version: 2}

  defp schema_v2_error(%{code: code, path: path}) do
    %{code: code, path: path, message: "domain schema 2 rule #{code} failed at #{inspect(path)}"}
  end

  @doc """
  Decode and validate a JSON domain document without I/O or connection setup.

  Uses the closed canonical key tables and returns an authored runtime domain
  accepted by `Selecto.configure/3`. Dynamic identifiers and literal values
  remain strings; only finite syntax keys and enumerations become atoms.
  Invalid JSON, domain declarations, or unsupported runtime filter shapes
  return a `Selecto.Error`.
  """
  @spec load_json(binary()) :: {:ok, map()} | {:error, Selecto.Error.t()}
  def load_json(json) when is_binary(json) do
    if v3_json?(json) do
      load_json_v3(json)
    else
      case Selecto.Domain.Check.collect(json) do
        {:ok, document, _normalized, _warnings} ->
          {:ok, JsonRuntime.from_document(document)}

        {:error, errors, _document, _warnings} ->
          {:error,
           Selecto.Error.new(:configuration_error, json_load_message(errors),
             code: json_load_error_code(errors),
             details: %{errors: Enum.map(errors, &Map.take(&1, [:code, :path]))}
           )}
      end
    end
  rescue
    exception ->
      errors = Selecto.Domain.Check.unexpected_errors(exception, __STACKTRACE__)

      {:error,
       Selecto.Error.new(:configuration_error, "Invalid domain document",
         code: :invalid_domain,
         details: %{errors: errors}
       )}
  end

  def load_json(_json), do: raise(ArgumentError, "expected a JSON binary")

  defp v3_json?(json) do
    case :json.decode(json) do
      doc when is_map(doc) -> V3.Check.version_3?(doc)
      _ -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp load_json_v3(json) do
    with {:ok, doc} <- V3.Decode.decode(json),
         [] <- V3.Check.check(doc),
         {:ok, compiled} <- V3.Compile.compile(doc) do
      {:ok, compiled}
    else
      {:error, %{} = finding} ->
        {:error,
         Selecto.Error.new(:configuration_error, "Invalid domain document: #{finding.message}",
           code: :invalid_domain,
           details: %{errors: [finding]}
         )}

      {:error, findings} when is_list(findings) ->
        code =
          if Enum.any?(findings, &(&1.code == "unsupported_feature")),
            do: :unsupported_feature,
            else: :invalid_domain

        {:error,
         Selecto.Error.new(:configuration_error, "Invalid domain document",
           code: code,
           details: %{errors: findings}
         )}

      findings when is_list(findings) ->
        {:error,
         Selecto.Error.new(:configuration_error, "Invalid domain document",
           code: :invalid_domain,
           details: %{errors: findings}
         )}
    end
  end

  # Which line to add for a tenant column that only the write settings name, which path in
  # the `on` of a join is not read, and what is wrong with a path between tenants.
  defp json_load_message(errors) do
    lines =
      for %{code: code, message: message} = error <- errors,
          code in [:invalid_tenant_field, :invalid_join_conditions] or error[:refused?] == true,
          do: message

    Enum.join(["Invalid domain document" | Enum.uniq(lines)], ": ")
  end

  defp json_load_error_code(errors) do
    if Enum.any?(errors, &(Map.get(&1, :reason) == :invalid_json)),
      do: :invalid_json,
      else: TenantPaths.code(errors)
  end

  @doc """
  Checks bounded authored JSON (text or a string-keyed object) offline.

  Uses the JSON loader's collector. Returns the domain-check v1 wire result;
  `adapter_config: config` adds static adapter diagnostics separately. No I/O,
  database, module discovery or publication is performed.
  """
  @spec check(term(), keyword()) :: map()
  defdelegate check(document, opts \\ []), to: Selecto.Domain.Check

  @doc """
  Checks a static adapter configuration (JSON text or a string-keyed object).

  Returns the domain-check v1 error findings array. An empty array admits the
  configuration. This performs no module loading, database access or I/O and
  uses the same input limits and adapter checks as `check/2`'s `adapter_config`.
  """
  @spec check_adapter_config(term()) :: [map()]
  def check_adapter_config(config) do
    config
    |> Selecto.Domain.Check.adapter_errors()
    |> Selecto.Domain.Check.findings("error")
  end

  @doc """
  Validates a schema-v1 JSON domain document: the canonical JSON v1 parser.

  `document` is the domain as decoded from JSON (string keys). It is
  `validate/1` with the key tables of `contract_keys/0` closed: any other key
  at the top level, on the root `source`, on a `schemas` relation, on an
  association, its `through` or a join, a `through` that is not an object, and
  a join type outside `left`, `inner`, `star_dimension`, `right` and `full`
  (case-insensitive) refuse with code `:invalid_domain` and a `reason`
  (`:unknown_domain_key`, `:invalid_through`, `:unsupported_join_type`).

  Native (atom-map) authoring keeps `validate/1`, which also admits Selecto's
  native join sugar and its keys (dimension and snowflake_dimension, which
  are star dimensions; self_join, a left association join; full_outer_join, a
  full join; tagging; the PostgreSQL adjacency-list hierarchical join),
  relation `source_schema` and Ecto-style `through` lists. The removed types
  (cross_join, the raw-SQL lateral_join, conditional_join, materialized_path
  and closure_table hierarchies, snowflake `normalization_joins` lists)
  refuse on both paths with `:unsupported_join_type`.
  A schema 2 document is validated by `validate/1` (its own rules).
  """
  @spec validate_json(term()) :: {:ok, map(), Diagnostics.t()} | {:error, Diagnostics.t()}
  def validate_json(document) do
    if is_map(document) and V3.Check.version_3?(document) do
      validate_version_3(document)
    else
      case Selecto.Domain.Check.collect(document) do
        {:ok, _document, normalized, warnings} ->
          {:ok, normalized, Diagnostics.new(warnings: warnings)}

        {:error, errors, _document, warnings} ->
          {:error, Diagnostics.new(errors: errors, warnings: warnings)}
      end
    end
  end

  @doc false
  def validate_json_contract(document) do
    with {:ok, normalized, diagnostics} <- collect_version_1(document) do
      normalized = Map.put(normalized, :json_admission, true)
      version_1_result(normalized, diagnostics, Contract.errors(normalized))
    end
  end

  defp validate_version_1(domain) do
    with {:ok, normalized, diagnostics} <-
           if(is_map(domain) and not top_level_tenant?(domain),
             do: collect_version_1(domain),
             else: normalize(domain)
           ) do
      version_1_result(normalized, diagnostics, Contract.errors(normalized))
    end
  end

  defp version_1_result(normalized, diagnostics, []) do
    # `Selecto.configure/3` refuses such a domain, so nothing may publish one.
    errors =
      diagnostics.errors ++ Selecto.Domain.LookupVisibility.errors(normalized.authored_domain)

    if errors == [] do
      {:ok, normalized, diagnostics}
    else
      {:error, %{diagnostics | errors: errors}}
    end
  end

  defp version_1_result(_normalized, diagnostics, errors) do
    # Action shape checks also run during field-rule lowering. Keep one native
    # diagnostic for identical findings, preserving distinct details at a path.
    errors = Enum.uniq(diagnostics.errors ++ errors)

    {:error, %{diagnostics | errors: errors}}
  end

  @doc """
  Returns the domain's canonical contract as JSON data, with JSON booleans at
  its flag positions.

  `domain` is an authored domain map (atom- or string-keyed, schema 1 or 2) or
  a configured `%Selecto{}`. The result is the string-keyed canonical form
  `validate/1` normalizes to (a schema 2 document exports its schema 1 form),
  ready to encode, for example with `Selecto.Domain.SchemaV2.jcs/1`. Atoms
  become strings and tuples arrays.

  Flag positions hold `true`/`false`: a flag written as `0`/`1` (or any value)
  is exported by the portable truth test, where `false`, `nil`, `0`, `""` and
  `"0"` are false and every other value is true. The positions are the
  domain's `tenant_required` and `require_tenant` (a null alias beside a
  present one takes that one's value); each column's `hidden`, `internal`,
  `redacted`, `nullable`, `selectable`, `filterable`, `sortable`, `groupable`,
  `detail_selectable`, `query_filterable` and `aggregatable` (on `source`,
  each `schemas` relation and top-level `columns`); `components.query_params`
  and each filter choice's `picker_hidden`; each co-domain's `search.rank`;
  each action's `prerequisite_column` and its inputs' `required`; each detail
  action's `payload.navigation_enabled`; each editor field's `required`,
  `nullable` and `readonly`; `writes.operations.*` `enabled`, `bulk` and
  `require_filter`; `writes.fields.*` `insertable`, `updatable`, `required`
  and `write_once`; and
  `writes.relationships.*` `writable`, `delete_missing`, `required`,
  `cascade_delete` and `cascade_update`, recursively through each
  relationship's `domain`. Everything else is data and keeps its JSON type
  (a column's `options`, literals, choice values, inline rows).

  `writes.scope.tenant.required` must be true or absent. It is never coerced.
  The contract is validated (`validate/1`) after its flags are read. A
  configured `%Selecto{}` exports its domain only: required filters a host
  attached to the query (`Selecto.require_tenant_filter/2`, a tenant scope)
  are trusted scope, not contract. Encoding the export canonically, validating
  it again and exporting gives the same bytes. Parsing, validation and
  fingerprints are unchanged by this function.

  Returns `{:error, diagnostics}` when the domain does not validate, names a
  key both as an atom and as a string, or holds a value that is not JSON data
  (a function, a pid).
  """
  @spec contract_json(map() | Selecto.t()) :: {:ok, map()} | {:error, Diagnostics.t()}
  defdelegate contract_json(domain), to: Selecto.Domain.ContractExport

  @doc """
  Returns the key tables of the canonical JSON v1 parser (`validate_json/1`),
  so a host can tell which keys a domain may carry without parsing one:
  `top_level`, `source` (the root source: the `relation` keys and
  `fts5_index`), `relation` (each `schemas` entry), `association`, `join` and
  `through` (sorted key names) and `join_types` (`left`, `inner`,
  `star_dimension`, `right`, `full`, in that order). These are the shared
  tables of certification specification 4.1.0. Column metadata is open.
  Native authoring (`validate/1`) also admits Selecto's own join families.
  """
  @spec contract_keys() :: %{
          top_level: [String.t()],
          source: [String.t()],
          relation: [String.t()],
          association: [String.t()],
          join: [String.t()],
          through: [String.t()],
          join_types: [String.t()]
        }
  defdelegate contract_keys(), to: Selecto.Domain.ContractExport

  @doc """
  The truth test of a domain flag (`hidden`, `internal`, `redacted`,
  `nullable`, `selectable`, `filterable`, `sortable`, `groupable`,
  `aggregatable` and the other boolean positions): `false`, `nil`, `0`, `0.0`,
  `""` and `"0"` are false and every other value is true, so `internal: 1`
  withholds a column exactly as `internal: true` does. Every runtime reads
  flags this way.
  """
  @spec flag?(term()) :: boolean()
  defdelegate flag?(value), to: Selecto.Domain.ContractExport, as: :truthy?

  @doc """
  Reads the flag `key` (an atom; the string spelling is read too) of a column
  or other domain map by `flag?/1`, or returns `default` when the map does not
  carry it or carries `nil`.
  """
  @spec flag(term(), atom(), boolean()) :: boolean()
  defdelegate flag(map, key, default), to: Selecto.Domain.ContractExport

  @doc """
  The fields a relation (the root source or a schema) withholds: the names in
  its `redact_fields` and every column whose `redacted`, `hidden` or `internal`
  flag holds by `flag?/1`; `internal` on a computed column does not count. A withheld field is never selected, filtered, ordered, listed or
  replaced by a host property; `redacted: false` withholds nothing. A name a
  column map keys differently from the relation's `fields` (a string beside
  atom fields) takes the spelling of `fields`.
  """
  @spec redacted_fields(map()) :: [atom() | String.t()]
  defdelegate redacted_fields(relation), to: Selecto.Domain.ContractExport

  @doc """
  The domain without the lookups that name a field it withholds.

  `Selecto.configure/3` refuses a domain with a choice source, a column's
  `reference` or a co-domain that names such a field. A host that withholds more
  fields for one role or request, by an overlay or in its own code, calls this on
  the narrowed domain, so that the reader loses those lookups and not the whole
  domain. The `choice_source` of a column that names a dropped source goes too,
  and so does an action with an input that looks up a dropped co-domain. A named CTE
  or lateral that selects such a field is refused and dropped in the same way. Any other
  domain is returned as it is.

      domain
      |> Map.update(:redact_fields, ["owner.email"], &["owner.email" | &1])
      |> Selecto.Domain.drop_withheld_lookups()
      |> Selecto.configure!(repo)
  """
  @spec drop_withheld_lookups(map()) :: map()
  defdelegate drop_withheld_lookups(domain), to: Selecto.Domain.LookupVisibility, as: :drop

  @doc """
  Composes an authored domain with one or more domain overlays.

  This is the Stage 2 composition boundary. It is opt-in and does not participate
  in `Selecto.configure/3` yet. Composition uses explicit, deterministic merge
  semantics:

  - maps deep-merge by section
  - `redact_fields` of the domain, of its `source` and of each schema are unioned
  - `extensions` are appended uniquely
  - other lists and scalar values are replaced by later overlays

  After overlays are merged, declared extension `merge_domain/2` callbacks are
  applied in declaration order and the result is normalized again.
  """
  @spec compose(term(), term()) :: {:ok, map(), Diagnostics.t()} | {:error, Diagnostics.t()}
  def compose(domain, overlays \\ []) do
    Compose.compose(domain, overlays, &validate/1)
  end

  @doc """
  Returns structured inspection output for an authored or normalized domain.

  The inspection map is intentionally compact and deterministic so generators,
  Studio, docs, and tests can reason about the normalized contract without
  walking the whole domain map directly.
  """
  @spec describe(term()) :: {:ok, map(), Diagnostics.t()} | {:error, Diagnostics.t()}
  def describe(
        %{
          schema_version: schema_version,
          domain: %{} = _domain,
          query: %{} = _query,
          projection: %{} = _projection,
          sections: sections
        } = normalized
      ) do
    diagnostics =
      Diagnostics.new(
        sections: sections,
        schema_version: schema_version,
        schema_version_inferred: false
      )

    {:ok, Inspector.inspection_output(normalized, diagnostics), diagnostics}
  end

  def describe(domain) do
    with {:ok, normalized, diagnostics} <- normalize(domain) do
      {:ok, Inspector.inspection_output(normalized, diagnostics), diagnostics}
    end
  end

  @doc """
  Returns the constrained query contract projection for an authored or normalized
  domain.

  This is a convenience wrapper around `normalize/1` and
  `project(normalized, :query_contract)` for Components, AI tooling, and other
  consumers that should not need to walk the normalized domain map directly.
  """
  @spec query_contract(term()) :: {:ok, map(), Diagnostics.t()} | {:error, Diagnostics.t()}
  def query_contract(
        %{
          schema_version: schema_version,
          domain: %{} = _domain,
          query: %{} = _query,
          projection: %{} = _projection,
          sections: sections
        } = normalized
      ) do
    diagnostics =
      Diagnostics.new(
        sections: sections,
        schema_version: schema_version,
        schema_version_inferred: false
      )

    {:ok, Projector.project(normalized, :query_contract), diagnostics}
  end

  def query_contract(domain) do
    with {:ok, normalized, diagnostics} <- normalize(domain) do
      {:ok, Projector.project(normalized, :query_contract), diagnostics}
    end
  end

  @doc """
  Projects a normalized domain into a read-only consumer view.

  Projection helpers reshape the normalized map into explicit consumer
  contracts. Runtime query configuration does not consume these projections.

  Supported projections:

  - `:query` - query/runtime-facing sections
  - `:write` - write/action/reference sections
  - `:ui` - display defaults, choices, actions, and detail actions
  - `:api` - read/write/action contract for API-style consumers
  - `:import` - governed importer policy with derived write and action metadata
  - `:query_contract` - constrained query metadata for tools, Components, and AI
  """
  @spec project(map(), :query | :write | :ui | :api | :import | :query_contract) :: map()
  defdelegate project(normalized, projection), to: Projector

  @doc "Compiles the canonical nested relationship composition contract."
  @spec composition_contract(term()) :: {:ok, map()} | {:error, [map()]}
  def composition_contract(domain), do: CompositionContract.compile(domain)

  @doc "Compiles an immutable projection-specific nested consumer release."
  @spec consumer_projection_release(term(), keyword()) ::
          {:ok, map()} | {:error, map() | [map()]}
  def consumer_projection_release(domain, opts \\ []),
    do: ConsumerProjectionRelease.compile(domain, opts)

  @doc "Returns the published nested runtime/adapter capability matrix."
  @spec nested_capability_matrix() :: [map()]
  def nested_capability_matrix, do: NestedCapabilityMatrix.profiles()

  @doc "Classifies compatibility changes between nested consumer releases."
  @spec diff_consumer_projection_releases(map(), map()) :: map()
  def diff_consumer_projection_releases(previous, current),
    do: ConsumerProjectionRelease.diff(previous, current)

  def normalized_domain(
        authored_domain,
        canonical_domain,
        schema_version,
        domain_version,
        domain_fingerprint,
        sections
      ) do
    %{
      schema_version: schema_version,
      domain_version: domain_version,
      domain_fingerprint: domain_fingerprint,
      authored_domain: authored_domain,
      domain: canonical_domain,
      sections: sections,
      source: MapHelpers.section(canonical_domain, :source),
      schemas: MapHelpers.section(canonical_domain, :schemas, %{}),
      joins: MapHelpers.section(canonical_domain, :joins, %{}),
      query: Projector.query_sections(canonical_domain),
      projection: Projector.projection_sections(canonical_domain),
      writes: MapHelpers.section(canonical_domain, :writes, %{}),
      rules: MapHelpers.section(canonical_domain, :rules, %{}),
      actions: MapHelpers.section(canonical_domain, :actions, %{}),
      events: MapHelpers.section(canonical_domain, :events, %{}),
      capabilities: MapHelpers.section(canonical_domain, :capabilities, %{}),
      source_relationships: MapHelpers.section(canonical_domain, :source_relationships, %{}),
      choice_sources: MapHelpers.section(canonical_domain, :choice_sources, %{}),
      co_domains: MapHelpers.section(canonical_domain, :co_domains, %{}),
      domain_dependencies: MapHelpers.section(canonical_domain, :domain_dependencies, []),
      operations: MapHelpers.section(canonical_domain, :operations, %{}),
      experiences: MapHelpers.section(canonical_domain, :experiences, %{}),
      detail_actions: MapHelpers.section(canonical_domain, :detail_actions, %{}),
      editors: MapHelpers.section(canonical_domain, :editors, %{}),
      components: MapHelpers.section(canonical_domain, :components, %{}),
      imports: MapHelpers.section(canonical_domain, :imports, %{}),
      domain_data: MapHelpers.section(canonical_domain, :domain_data, %{}),
      extensions: MapHelpers.section(canonical_domain, :extensions, [])
    }
  end

  def domain_version(domain) do
    case MapHelpers.fetch_section(domain, :domain_version) do
      {:ok, version} when is_binary(version) ->
        case String.trim(version) do
          "" -> nil
          trimmed -> trimmed
        end

      {:ok, version} when is_atom(version) or is_integer(version) ->
        version

      {:ok, _version} ->
        nil

      :error ->
        nil
    end
  end

  def maybe_put_domain_version(domain, nil), do: domain

  def maybe_put_domain_version(domain, domain_version),
    do: MapHelpers.put_section(domain, :domain_version, domain_version)

  def domain_fingerprint(domain) do
    if SchemaV2.version_2?(domain),
      do: SchemaV2.computed_fingerprint(domain),
      else: declared_domain_fingerprint(domain)
  end

  defp declared_domain_fingerprint(domain) do
    case MapHelpers.fetch_section(domain, :domain_fingerprint) do
      {:ok, fingerprint} when is_binary(fingerprint) ->
        case String.trim(fingerprint) do
          "" -> nil
          trimmed -> trimmed
        end

      {:ok, _fingerprint} ->
        nil

      :error ->
        nil
    end
  end

  def maybe_put_domain_fingerprint(domain, nil), do: domain

  def maybe_put_domain_fingerprint(domain, domain_fingerprint),
    do: MapHelpers.put_section(domain, :domain_fingerprint, domain_fingerprint)

  def schema_version(domain) do
    case MapHelpers.fetch_section(domain, :schema_version) do
      {:ok, version} -> normalize_schema_version(version)
      :error -> {@current_schema_version, true, []}
    end
  end

  def normalize_schema_version(version) do
    case parse_schema_version(version) do
      version when is_integer(version) and version > @current_schema_version ->
        {version, false, [unsupported_schema_version_warning(version)]}

      version when is_integer(version) and version > 0 ->
        {version, false, []}

      _invalid ->
        {@current_schema_version, false, [invalid_schema_version_warning(version)]}
    end
  end

  def parse_schema_version(version) when is_integer(version), do: version

  def parse_schema_version(version) when is_binary(version) do
    case Integer.parse(version) do
      {integer, ""} -> integer
      _ -> version
    end
  end

  def parse_schema_version(version), do: version

  def unsupported_schema_version_warning(version) do
    %{
      code: :unsupported_schema_version,
      message: "schema_version is newer than this Selecto release understands",
      schema_version: version,
      supported_schema_version: @current_schema_version
    }
  end

  def invalid_schema_version_warning(version) do
    %{
      code: :invalid_schema_version,
      message: "schema_version must be a positive integer; using the current schema version",
      value: version,
      schema_version: @current_schema_version
    }
  end

  def section_shape_warnings(domain) do
    []
    |> Kernel.++(shape_warnings(domain, [:name], "atom or string", &name?/1))
    |> Kernel.++(
      shape_warnings(
        domain,
        [:domain_version],
        "non-empty atom, string, or integer",
        &domain_version?/1
      )
    )
    |> Kernel.++(
      shape_warnings(domain, [:domain_fingerprint], "non-empty string", &domain_fingerprint?/1)
    )
    |> Kernel.++(shape_warnings(domain, @map_sections, "map", &is_map/1))
    |> Kernel.++(shape_warnings(domain, @list_sections, "list", &is_list/1))
    |> Kernel.++(
      shape_warnings(domain, [:extensions], "list or map", &(is_list(&1) or is_map(&1)))
    )
  end

  def shape_warnings(domain, sections, expected, valid?) do
    Enum.flat_map(sections, fn section ->
      section_shape_warning(domain, section, expected, valid?)
    end)
  end

  defp section_shape_warning(domain, section, expected, valid?) do
    case MapHelpers.fetch_section(domain, section) do
      {:ok, value} ->
        if valid?.(value) do
          []
        else
          [invalid_section_shape_warning(section, expected, value)]
        end

      :error ->
        []
    end
  end

  def invalid_section_shape_warning(section, expected, value) do
    %{
      code: :invalid_section_shape,
      message: "domain section #{inspect(section)} should be a #{expected}",
      section: section,
      expected: expected,
      actual: MapHelpers.value_type(value)
    }
  end

  def name?(value), do: is_atom(value) or is_binary(value)
  def domain_version?(value) when is_binary(value), do: String.trim(value) != ""
  def domain_version?(value), do: is_atom(value) or is_integer(value)
  def domain_fingerprint?(value) when is_binary(value), do: String.trim(value) != ""
  def domain_fingerprint?(_value), do: false
end
