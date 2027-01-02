defmodule Selecto.Domain.V3.Compile do
  @moduledoc """
  Compiles a validated Domain v3 document into a Selecto runtime domain map
  accepted by `Selecto.configure/3`, while preserving full v3 metadata for
  runtime queries, writes, actions, and lookups.

  Invariant: input should have passed `Selecto.Domain.V3.Check.check/1`.
  Uses closed finite atom tables only (never creates dynamic atoms from
  authored identifiers).
  """

  alias Selecto.Domain.Contract.ComputedPredicates
  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Decode
  alias Selecto.Domain.V3.Derived
  alias Selecto.Domain.V3.Ordinary

  @known_extensions MapSet.new(~w(catalog authorization))

  @type_atoms %{
    "integer" => :integer,
    "bigint" => :bigint,
    "string" => :string,
    "citext" => :string,
    "boolean" => :boolean,
    "decimal" => :decimal,
    "float" => :float,
    "date" => :date,
    "time" => :time,
    "utc_datetime" => :utc_datetime,
    "naive_datetime" => :naive_datetime,
    "epoch_datetime" => :utc_datetime,
    "binary" => :binary,
    "uuid" => :uuid,
    "json" => :json,
    "array" => :array,
    "unknown" => :string
  }

  @cardinality_atoms %{"one" => :one, "many" => :many}
  @join_atoms %{"left" => :left, "inner" => :inner, "right" => :right, "full" => :full}
  @direction_atoms %{
    "asc" => :asc,
    "desc" => :desc,
    "asc_nulls_first" => :asc_nulls_first,
    "asc_nulls_last" => :asc_nulls_last,
    "desc_nulls_first" => :desc_nulls_first,
    "desc_nulls_last" => :desc_nulls_last
  }

  @doc """
  Checks declared `extensions` against supported extensions.
  Returns `:ok` or `{:error, finding}`.
  """
  @spec check_extensions(map()) :: :ok | {:error, Check.finding()}
  def check_extensions(doc) when is_map(doc) do
    exts = to_map(Map.get(doc, "extensions"))

    exts
    |> sorted_keys()
    |> Enum.find(fn name -> not MapSet.member?(@known_extensions, name) end)
    |> case do
      nil ->
        :ok

      unknown ->
        {:error,
         %{
           code: "unsupported_feature",
           pointer: "/extensions/" <> Decode.escape_pointer(unknown),
           message: "domain uses unknown extension #{unknown}"
         }}
    end
  end

  @doc """
  Validates (optional, default `validate: false` when caller already ran `Check.check/1`)
  and compiles a Domain v3 document into a Selecto runtime domain map.

  Returns `{:ok, runtime_domain}` or `{:error, findings}`.
  """
  @spec compile(map(), keyword()) :: {:ok, map()} | {:error, [Check.finding()]}
  def compile(doc, opts \\ []) when is_map(doc) do
    validate? = Keyword.get(opts, :validate, false)

    with :ok <- maybe_validate(doc, validate?),
         :ok <- check_extensions(doc) do
      {:ok, build_runtime_domain(doc)}
    else
      {:error, %{} = finding} -> {:error, [finding]}
      {:error, findings} when is_list(findings) -> {:error, findings}
    end
  end

  @doc "Like `compile/2`, raising `Selecto.DomainValidator.ValidationError` on failure."
  @spec compile!(map(), keyword()) :: map()
  def compile!(doc, opts \\ []) do
    case compile(doc, opts) do
      {:ok, runtime} ->
        runtime

      {:error, findings} ->
        msg = Enum.map_join(findings, "; ", fn f -> "#{f.code} at #{f.pointer}: #{f.message}" end)

        raise Selecto.DomainValidator.ValidationError,
          message: "Domain v3 validation failed: #{msg}",
          errors: findings
    end
  end

  defp maybe_validate(_doc, false), do: :ok

  defp maybe_validate(doc, true) do
    case Check.check(doc) do
      [] -> :ok
      findings -> {:error, findings}
    end
  end

  defp build_runtime_domain(v3) do
    state = v3 |> Check.new_state() |> Check.read()
    {id_to_schema, _used} = assign_schema_names(state)
    tables = state |> build_tables(id_to_schema) |> narrow_associations()
    root = Map.fetch!(tables, "source")
    all_tenants? = Map.get(v3, "tenants") == "all"

    has_self_ref? =
      Enum.any?(tables, fn {_sn, tbl} ->
        Enum.any?(tbl.associations, fn {_an, a} -> Map.get(a, "to_schema") == "source" end)
      end)

    schemas =
      tables
      |> Enum.reject(fn {sname, _} -> sname == "source" end)
      |> Map.new(fn {sname, tbl} -> {sname, runtime_relation(tbl, tables, sname)} end)

    schemas = Map.merge(schemas, narrowed_relations(tables))

    schemas =
      if has_self_ref? do
        Map.put(schemas, "__v3_source", runtime_relation(root, tables, "source"))
      else
        schemas
      end

    domain = %{
      schema_version: 3,
      name: Map.get(v3, "name"),
      domain_fingerprint: Decode.fingerprint(v3),
      source: runtime_relation(root, tables, "source"),
      schemas: schemas,
      joins: runtime_joins(root, tables, MapSet.new([], & &1)),
      v3_document: v3,
      v3_meta: %{
        tables: tables,
        scopes: root.scopes,
        all_tenants: all_tenants?,
        shared: root.shared,
        derived_tables:
          tables
          |> Enum.filter(fn {_k, t} -> t.is_derived end)
          |> Map.new(fn {k, t} -> {k, t.derived} end)
      }
    }

    domain = if all_tenants?, do: Map.put(domain, :tenants, "all"), else: domain

    domain =
      if not all_tenants? and Map.has_key?(root.scopes, "tenant") do
        Map.put(domain, :tenant_required, true)
      else
        domain
      end

    domain =
      domain
      |> maybe_put(:domain_version, Map.get(v3, "domain_version"))
      |> maybe_put(:label, Map.get(v3, "label"))
      |> maybe_put(:description, Map.get(v3, "description"))
      |> maybe_put(:synonyms, Map.get(v3, "synonyms"))
      |> maybe_put(:default_selected, Map.get(v3, "default_selected"))
      |> maybe_put(:required_selected, Map.get(v3, "required_selected"))
      |> maybe_put(:required_group_by, Map.get(v3, "required_group_by"))
      |> maybe_put(:path_aliases, Map.get(v3, "path_aliases"))
      |> maybe_put(:filters, Map.get(v3, "filters"))
      |> maybe_put(:capabilities, Map.get(v3, "capabilities"))
      |> maybe_put(:query_library, compile_query_library(Map.get(v3, "query_library")))
      |> maybe_put(:ratio_measures, Map.get(v3, "ratio_measures"))
      |> maybe_put(:retarget, compile_retarget(Map.get(v3, "retarget")))
      |> maybe_put(:pagination, Map.get(v3, "pagination"))
      |> maybe_put(:imports, Map.get(v3, "imports"))
      |> maybe_put(:events, Map.get(v3, "events"))
      |> maybe_put(:published_views, Map.get(v3, "published_views"))
      |> maybe_put(:json_schemas, Map.get(v3, "json_schemas"))
      |> maybe_put(:extensions, Map.get(v3, "extensions"))
      |> maybe_put(:annotations, Map.get(v3, "annotations"))

    domain =
      case Map.get(v3, "required_order_by") do
        orders when is_list(orders) ->
          Map.put(domain, :required_order_by, compile_orders(orders))

        _ ->
          domain
      end

    domain =
      case Map.get(v3, "required_filters") do
        filters when is_list(filters) ->
          domain
          |> Map.update!(:source, fn source ->
            maybe_put(
              source,
              :unsupported,
              source[:unsupported] || Ordinary.required_filters(filters)
            )
          end)
          |> Map.put(
            :required_filters,
            compile_filters(filters, root.primary_key |> List.wrap() |> hd())
          )
          |> Map.put(:v3_required_filters, filters)

        _ ->
          domain
      end

    domain =
      case List.wrap(Map.get(v3, "hidden_paths")) ++ closed_paths(root, tables, [], false, []) do
        [] -> domain
        paths -> Map.put(domain, :redact_fields, Enum.uniq(paths))
      end

    domain =
      case Map.get(v3, "functions") do
        funcs when is_map(funcs) ->
          %{"functions" => compiled} =
            Selecto.Domain.JsonRuntime.function_declarations(%{"functions" => funcs})

          Map.put(domain, :functions, compiled)

        _ ->
          domain
      end

    domain =
      if root.rules != nil do
        Map.put(domain, :rules, root.rules)
      else
        domain
      end

    domain =
      if is_map(Map.get(v3, "writes")) or is_map(Map.get(v3, "actions")) do
        Map.put(
          domain,
          :writes,
          compile_writes(Map.get(v3, "writes"), root, tables, all_tenants?, MapSet.new([], & &1))
        )
      else
        domain
      end

    domain = if Map.has_key?(domain, :writes), do: lower_rules(domain), else: domain

    if is_map(Map.get(v3, "actions")) do
      Map.put(domain, :actions, compile_actions(Map.get(v3, "actions"), root, tables))
    else
      domain
    end
  end

  defp assign_schema_names(state) do
    ids = state.tables |> Map.keys() |> Enum.sort()

    Enum.reduce(ids, {%{}, MapSet.new(["source"])}, fn id, {mapping, used} ->
      cond do
        id == "source" ->
          {Map.put(mapping, "source", "source"), used}

        Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, id) and not MapSet.member?(used, id) ->
          {Map.put(mapping, id, id), MapSet.put(used, id)}

        true ->
          clean = String.replace(id, ~r/[^A-Za-z0-9_]+/, "_")
          candidate = unique_schema_name("__v3_" <> clean, used, 0)
          {Map.put(mapping, id, candidate), MapSet.put(used, candidate)}
      end
    end)
  end

  defp unique_schema_name(base, used, 0) do
    if MapSet.member?(used, base), do: unique_schema_name(base, used, 1), else: base
  end

  defp unique_schema_name(base, used, n) do
    candidate = "#{base}_#{n}"
    if MapSet.member?(used, candidate), do: unique_schema_name(base, used, n + 1), else: candidate
  end

  defp build_tables(state, id_to_schema) do
    state.tables
    |> Map.keys()
    |> Enum.sort()
    |> Map.new(fn id ->
      sname = Map.fetch!(id_to_schema, id)
      tbl = Map.get(state.tables, id) || %{}
      rows = Derived.rows_of(state, id)
      is_derived? = Derived.derived?(state, id)

      scopes =
        if is_map(rows) and not is_struct(rows) do
          rows
          |> Enum.reject(fn {_k, v} -> not is_binary(v) or String.starts_with?(v, "\x00") end)
          |> Map.new()
        else
          %{}
        end

      cols = to_map(Map.get(tbl, "columns"))

      field_order =
        case Map.get(tbl, "field_order") do
          list when is_list(list) -> list
          _ -> sorted_keys(cols)
        end

      derived =
        if is_derived? do
          from_id = Derived.from(state, id)

          %{
            id: sname,
            kind:
              cond do
                Map.get(tbl, "query") != nil -> :query
                Map.get(tbl, "values") != nil -> :values
                true -> :entries
              end,
            query: Map.get(tbl, "query"),
            values: Map.get(tbl, "values"),
            entries: Map.get(tbl, "entries"),
            from: from_id,
            from_schema: if(from_id != "", do: Map.get(id_to_schema, from_id, from_id), else: ""),
            scopes: scopes,
            owned_rows: rows == "owned",
            columns: cols,
            primary_key: Map.get(tbl, "primary_key")
          }
        else
          nil
        end

      assocs =
        tbl
        |> Map.get("associations")
        |> to_map()
        |> Enum.map(fn {aname, a} ->
          a = to_map(a)
          to_id = Check.leads_to(state, id, aname)
          to_sn = if to_id != "", do: Map.get(id_to_schema, to_id, to_id), else: Map.get(a, "to")

          a =
            a
            |> Map.put("to_schema", to_sn)
            |> Map.put("to_id", to_id)

          a =
            case Map.get(a, "through") do
              th when is_map(th) ->
                th_schema = Map.get(th, "schema")

                Map.put(
                  a,
                  "through",
                  Map.put(th, "schema_name", Map.get(id_to_schema, th_schema, th_schema))
                )

              _ ->
                a
            end

          {aname, a}
        end)
        |> Map.new()

      entry = %{
        id: id,
        schema_name: sname,
        is_derived: is_derived?,
        derived: derived,
        source_table: Map.get(tbl, "source_table") || sname,
        source_kind: Map.get(tbl, "source_kind") || "table",
        primary_key: Map.get(tbl, "primary_key"),
        rows: rows,
        scopes: scopes,
        shared: rows == "shared",
        owned_rows: rows == "owned",
        columns: cols,
        field_order: field_order,
        label_field: Map.get(tbl, "label_field"),
        lookup: Map.get(tbl, "lookup"),
        row_revision: Map.get(tbl, "row_revision"),
        unique_keys: Map.get(tbl, "unique_keys"),
        rules: Map.get(tbl, "rules"),
        label: Map.get(tbl, "label"),
        description: Map.get(tbl, "description"),
        synonyms: Map.get(tbl, "synonyms"),
        associations: assocs
      }

      {sname, entry}
    end)
  end

  # An association with a `where` leads to a schema of its own: the same table with the
  # rows that it means. So each way to read a table by it holds the `where`, and another
  # association to the same table does not.
  defp narrow_associations(tables) do
    Map.new(tables, fn {sname, tbl} ->
      associations =
        Map.new(tbl.associations, fn {name, a} -> {name, narrow(name, a, tbl, tables)} end)

      {sname, %{tbl | associations: associations}}
    end)
  end

  defp narrow(name, a, tbl, tables) do
    target = tables[a["to_schema"]]
    through = tables[to_map(a["through"])["schema_name"]]
    relation = target && runtime_relation(target, tables, target.schema_name)

    case Ordinary.association(a, tbl, target, through, relation) do
      :all ->
        a

      {:rows, [], conditions} ->
        Map.put(a, "conditions", conditions)

      narrowed ->
        a
        |> Map.put("narrowed_to", narrowed_name(tbl, name, tables))
        |> Map.put("narrowed", narrowed)
        |> maybe_put("conditions", conditions_of(narrowed))
    end
  end

  defp conditions_of({:rows, _filters, [_ | _] = conditions}), do: conditions
  defp conditions_of(_narrowed), do: nil

  defp narrowed_name(tbl, name, tables) do
    used = tables |> Map.keys() |> MapSet.new()
    unique_schema_name("__v3_#{tbl.schema_name}__#{name}", used, 0)
  end

  defp narrowed_relations(tables) do
    for {_sname, tbl} <- tables,
        {_name, %{"narrowed_to" => schema, "narrowed" => narrowed} = a} <- tbl.associations,
        target = tables[a["to_schema"]],
        target != nil,
        into: %{} do
      relation =
        target
        |> runtime_relation(tables, target.schema_name)
        |> Map.put(:where_of_association, a["to_schema"])

      case narrowed do
        {:rows, filters, _conditions} -> {schema, Map.put(relation, :required_filters, filters)}
        {:unsupported, reason} -> {schema, Map.put(relation, :unsupported, reason)}
      end
    end
  end

  defp derived?(tables, a), do: match?(%{is_derived: true}, tables[a["to_schema"]])

  defp runtime_relation(tbl, tables, sname) do
    {columns, redacted} =
      tbl.columns
      |> sorted_keys()
      |> Enum.reduce({%{}, []}, fn cname, {cols_acc, red_acc} ->
        col = to_map(Map.get(tbl.columns, cname))
        hidden? = Map.get(col, "hidden") == true
        write_only? = Map.get(col, "write_only") == true
        red_acc = if hidden? or write_only?, do: [cname | red_acc], else: red_acc
        {Map.put(cols_acc, cname, compile_column(col, write_only?)), red_acc}
      end)

    assocs =
      tbl.associations
      |> sorted_keys()
      |> Map.new(fn aname ->
        a = Map.fetch!(tbl.associations, aname)
        {aname, runtime_association(aname, a, tbl, tables)}
      end)

    rel = %{
      primary_key: tbl.primary_key,
      fields: tbl.field_order,
      columns: columns,
      associations: assocs,
      redact_fields: Enum.reverse(redacted)
    }

    rel =
      if tbl.is_derived and tbl.derived.kind == :values do
        Map.put(rel, :values, tbl.derived.values)
      else
        Map.put(rel, :source_table, tbl.source_table)
      end

    rel =
      cond do
        Map.has_key?(tbl.scopes, "tenant") ->
          Map.put(rel, :tenant_field, tbl.scopes["tenant"])

        tbl.shared and sname != "source" ->
          Map.put(rel, :tenant_field, false)

        true ->
          rel
      end

    rows_below = rows_below(tbl, tables)

    rel
    |> maybe_put(:unsupported, Ordinary.table(tbl))
    |> maybe_put(:rows_below, if(rows_below != [], do: Enum.sort(rows_below)))
    |> maybe_put(:source_kind, if(tbl.source_kind != "table", do: tbl.source_kind))
    |> maybe_put(:rows, tbl.rows)
    |> maybe_put(:scopes, if(map_size(tbl.scopes) > 0, do: tbl.scopes))
    |> maybe_put(:label_field, tbl.label_field)
    |> maybe_put(:lookup, tbl.lookup)
    |> maybe_put(:derived, tbl.derived)
  end

  defp compile_column(col, write_only?) do
    raw_type = Map.get(col, "type", "string")
    atom_type = Map.get(@type_atoms, raw_type, :string)

    base =
      %{type: atom_type, v3_type: raw_type}
      |> maybe_put(:items, Map.get(col, "items"))
      |> maybe_put(:storage, Map.get(col, "storage"))
      |> maybe_put(:label, Map.get(col, "label"))
      |> maybe_put(:description, Map.get(col, "description"))
      |> maybe_put(:synonyms, Map.get(col, "synonyms"))
      |> maybe_put(:hidden, Map.get(col, "hidden"))
      |> maybe_put(:write_only, Map.get(col, "write_only"))
      |> maybe_put(:selectable, Map.get(col, "selectable"))
      |> maybe_put(:filterable, Map.get(col, "filterable"))
      |> maybe_put(:sortable, Map.get(col, "sortable"))
      |> maybe_put(:groupable, Map.get(col, "groupable"))
      |> maybe_put(:aggregatable, Map.get(col, "aggregatable"))
      |> maybe_put(:nullable, Map.get(col, "nullable"))
      |> maybe_put(:required, Map.get(col, "required"))
      |> maybe_put(:default, Map.get(col, "default"))
      |> maybe_put(:default_stored, if(Map.has_key?(col, "default"), do: true))
      |> maybe_put(:unit, Map.get(col, "unit"))
      |> maybe_put(:format, Map.get(col, "format"))
      |> maybe_put(:text_case, Map.get(col, "text_case"))
      |> maybe_put(:value_tones, Map.get(col, "value_tones"))
      |> maybe_put(:default_aggregate, Map.get(col, "default_aggregate"))
      |> maybe_put(:default_grouping, Map.get(col, "default_grouping"))
      |> maybe_put(:capability, Map.get(col, "capability"))
      |> maybe_put(:computed, col |> Map.get("computed") |> count_none() |> compile_computed())
      |> maybe_put(:comparators, Map.get(col, "comparators"))
      |> maybe_put(:aggregate_functions, Map.get(col, "aggregate_functions"))
      |> maybe_put(:transitions, Map.get(col, "transitions"))
      |> maybe_put(:never_empty, if(Map.get(col, "required") == true, do: true))

    if write_only? do
      Map.merge(base, %{
        selectable: false,
        filterable: false,
        sortable: false,
        groupable: false,
        aggregatable: false
      })
    else
      base
    end
  end

  # In this format a count of no rows is 0.
  defp count_none(%{"kind" => "association_aggregate", "function" => "count"} = computed),
    do: Map.put_new(computed, "default", 0)

  defp count_none(computed), do: computed

  # The engine takes one filter here. A form that it does not know stays, and refuses the
  # column.
  defp compile_computed(%{"kind" => "association_aggregate", "where" => [_ | _] = where} = column) do
    case {Ordinary.required_filters(where), Enum.map(where, &Ordinary.portable/1)} do
      {nil, [filter]} -> Map.put(column, "where", filter)
      {nil, filters} -> Map.put(column, "where", ["and", filters])
      {_unknown, _filters} -> column
    end
  end

  defp compile_computed(computed), do: computed

  defp runtime_association(aname, a, owner_tbl, tables) do
    to_sn = Map.get(a, "to_schema")
    queryable = a["narrowed_to"] || if(to_sn == "source", do: "__v3_source", else: to_sn)
    to_tbl = Map.get(tables, to_sn)
    src_scopes = owner_tbl.scopes
    tgt_scopes = if to_tbl, do: to_tbl.scopes, else: %{}

    assoc =
      %{
        queryable: queryable,
        field: aname,
        cardinality: Map.get(@cardinality_atoms, Map.get(a, "cardinality"), :one),
        join: Map.get(@join_atoms, Map.get(a, "join"), :left)
      }
      |> maybe_put(:hidden, if(Map.get(a, "hidden") == true, do: true))
      |> maybe_put(:conditions, a["conditions"])
      |> maybe_put(:key_compare, Map.get(a, "key_compare"))
      |> maybe_put(:synonyms, Map.get(a, "synonyms"))
      |> maybe_put(:label, Map.get(a, "label"))
      |> maybe_put(:description, Map.get(a, "description"))
      |> maybe_put(:ownership, if(Map.get(a, "owned") == true, do: :owned))
      |> maybe_put(:source_scopes, if(map_size(src_scopes) > 0, do: src_scopes))
      |> maybe_put(:target_scopes, if(map_size(tgt_scopes) > 0, do: tgt_scopes))
      |> maybe_put(:derived, if(to_tbl && to_tbl.is_derived, do: to_tbl.derived))

    assoc =
      cond do
        is_map(Map.get(a, "on")) ->
          on = Map.get(a, "on")
          keys = sorted_keys(on)

          {owner_key, related_key} =
            case keys do
              [single] -> {single, Map.get(on, single)}
              many -> {many, Enum.map(many, &Map.get(on, &1))}
            end

          assoc =
            assoc
            |> Map.put(:owner_key, owner_key)
            |> Map.put(:related_key, related_key)
            |> Map.put(:on, on)

          if Map.has_key?(src_scopes, "tenant") and Map.has_key?(tgt_scopes, "tenant") do
            assoc
            |> Map.put(:source_scope_key, src_scopes["tenant"])
            |> Map.put(:target_scope_key, tgt_scopes["tenant"])
          else
            assoc
          end

        is_map(Map.get(a, "through")) ->
          th = Map.get(a, "through")
          th_sn = Map.get(th, "schema_name") || Map.get(th, "schema")
          th_tbl = Map.get(tables, th_sn)
          th_scopes = if th_tbl, do: th_tbl.scopes, else: %{}
          from_map = to_map(Map.get(th, "from"))
          to_map_val = to_map(Map.get(th, "to"))
          fkeys = sorted_keys(from_map)
          tkeys = sorted_keys(to_map_val)

          rth =
            %{
              table: if(th_tbl, do: th_tbl.source_table, else: Map.get(th, "schema")),
              owner_key:
                if(length(fkeys) == 1,
                  do: Map.get(from_map, hd(fkeys)),
                  else: Enum.map(fkeys, &Map.get(from_map, &1))
                ),
              related_key: if(length(tkeys) == 1, do: hd(tkeys), else: tkeys)
            }
            |> maybe_put(
              :source_scope_key,
              if(
                Map.has_key?(src_scopes, "tenant") and Map.has_key?(th_scopes, "tenant") and
                  Map.has_key?(tgt_scopes, "tenant"),
                do: src_scopes["tenant"]
              )
            )
            |> maybe_put(
              :through_scope_key,
              if(
                Map.has_key?(src_scopes, "tenant") and Map.has_key?(th_scopes, "tenant") and
                  Map.has_key?(tgt_scopes, "tenant"),
                do: th_scopes["tenant"]
              )
            )
            |> maybe_put(
              :target_scope_key,
              if(
                Map.has_key?(src_scopes, "tenant") and Map.has_key?(th_scopes, "tenant") and
                  Map.has_key?(tgt_scopes, "tenant"),
                do: tgt_scopes["tenant"]
              )
            )
            |> maybe_put(:target_key_cast, Map.get(th, "target_key_cast"))

          assoc
          |> Map.put(:owner_key, if(length(fkeys) == 1, do: hd(fkeys), else: fkeys))
          |> Map.put(
            :related_key,
            if(length(tkeys) == 1,
              do: Map.get(to_map_val, hd(tkeys)),
              else: Enum.map(tkeys, &Map.get(to_map_val, &1))
            )
          )
          |> Map.put(:through, rth)

        true ->
          assoc
      end

    maybe_put(assoc, :v3_where, Map.get(a, "where"))
  end

  defp runtime_joins(tbl, tables, seen_places) do
    tbl.associations
    |> sorted_keys()
    |> Enum.reduce(%{}, fn aname, acc ->
      a = Map.fetch!(tbl.associations, aname)
      place = "#{tbl.id}/associations/#{aname}"

      if MapSet.member?(seen_places, place) do
        acc
      else
        entry = %{type: Map.get(@join_atoms, Map.get(a, "join"), :left)}
        to_tbl = Map.get(tables, Map.get(a, "to_schema"))

        entry =
          if to_tbl && map_size(to_tbl.associations) > 0 do
            nested = runtime_joins(to_tbl, tables, MapSet.put(seen_places, place))
            if map_size(nested) > 0, do: Map.put(entry, :joins, nested), else: entry
          else
            entry
          end

        Map.put(acc, aname, entry)
      end
    end)
  end

  # `"hidden": true` closes an association: every field of each path that takes it is
  # withheld, as one in `hidden_paths` is.
  defp closed_paths(tbl, tables, path, closed?, seen_places) do
    own =
      if closed?, do: Enum.map(sorted_keys(tbl.columns), &Enum.join(path ++ [&1], ".")), else: []

    below =
      for name <- sorted_keys(tbl.associations),
          a = Map.fetch!(tbl.associations, name),
          place = {tbl.id, name},
          place not in seen_places,
          target = tables[a["to_schema"]],
          target != nil,
          field <-
            closed_paths(
              target,
              tables,
              path ++ [name],
              closed? or a["hidden"] == true,
              [place | seen_places]
            ),
          do: field

    own ++ below
  end

  defp compile_writes(v3_writes, tbl, tables, all_tenants?, seen_tables) do
    v3_writes = to_map(v3_writes)

    operations =
      Enum.reduce(~w(insert update delete upsert), %{}, fn op, acc ->
        case Map.get(v3_writes, op) do
          spec when is_map(spec) ->
            ospec =
              %{"enabled" => true}
              |> maybe_put("require_filter", if(op in ~w(update delete), do: true))
              |> maybe_put("bulk", Map.get(spec, "bulk"))
              |> maybe_put("returning", Map.get(spec, "returning"))
              |> maybe_put("conflict_targets", Map.get(spec, "conflict_targets"))
              |> maybe_put("expected_cardinality", Map.get(spec, "expected_cardinality"))

            Map.put(acc, op, ospec)

          _ ->
            acc
        end
      end)

    scope =
      cond do
        not all_tenants? and Map.has_key?(tbl.scopes, "tenant") ->
          %{
            "tenant" => %{
              "required" => true,
              "field" => tbl.scopes["tenant"],
              "satisfied_by" => ["trusted_context"]
            }
          }

        tbl.shared ->
          %{"shared" => true}

        true ->
          %{}
      end

    scope =
      case Map.get(to_map(Map.get(v3_writes, "update")), "may_leave") do
        list when is_list(list) -> Map.put(scope, "may_leave", list)
        _ -> scope
      end

    {fields, host_bound, transitions, fks} =
      tbl.columns
      |> sorted_keys()
      |> Enum.reduce({%{}, %{}, %{}, %{}}, fn cname, {f_acc, hb_acc, tr_acc, fk_acc} ->
        col = to_map(Map.get(tbl.columns, cname))
        write_ops = to_list(Map.get(col, "write"))

        f =
          %{}
          |> maybe_put("insertable", if("insert" in write_ops, do: true))
          |> maybe_put("updatable", if("update" in write_ops or "fill" in write_ops, do: true))
          |> maybe_put("write_once", if("fill" in write_ops, do: true))
          |> maybe_put(
            "immutable",
            if("insert" in write_ops and "update" not in write_ops and "fill" not in write_ops,
              do: true
            )
          )
          # What `default` gives is not asked for. `never_empty` refuses NULL either way.
          |> maybe_put(
            "required",
            if(Map.get(col, "required") == true and not Map.has_key?(col, "default"), do: true)
          )
          |> maybe_put("default", Map.get(col, "default"))
          |> maybe_put("rules", Map.get(col, "rules"))
          |> maybe_put("normalize", Map.get(col, "normalize"))

        {f, hb_acc} =
          case Map.get(col, "value_from") do
            vf when is_map(vf) ->
              on = if is_list(Map.get(vf, "on")), do: Map.get(vf, "on"), else: ["insert"]

              mode =
                if Map.has_key?(vf, "clock") do
                  if "update" in on, do: "modified_at", else: "created_at"
                else
                  if "update" in on, do: "modified_by", else: "created_by"
                end

              hb =
                %{"mode" => mode}
                |> maybe_put("on", if(on == ["update"], do: "update"))
                |> maybe_put(
                  "source",
                  if(Map.has_key?(vf, "context"), do: ["context", Map.get(vf, "context")])
                )

              # `host_bound_fields` closes it to callers.
              {f, Map.put(hb_acc, cname, hb)}

            _ ->
              {f, hb_acc}
          end

        tr_acc =
          case Map.get(col, "transitions") do
            tr when is_map(tr) -> Map.put(tr_acc, cname, tr)
            _ -> tr_acc
          end

        fk_acc =
          if Map.has_key?(col, "refers_to") do
            {target_id, limited} = Check.referred(Map.get(col, "refers_to"))

            case Map.get(tables, target_id) do
              nil ->
                fk_acc

              target_tbl ->
                field = primary_key_without_scopes(target_tbl)
                Map.put(fk_acc, cname, reference(target_tbl, field, limited))
            end
          else
            fk_acc
          end

        f_acc = if map_size(f) > 0, do: Map.put(f_acc, cname, f), else: f_acc
        {f_acc, hb_acc, tr_acc, fk_acc}
      end)

    own_references = own_references(tbl, tables)

    fks =
      for references <- [own_references, kind_references(tbl, tables), fks],
          reduce: join_table_references(tbl, tables),
          do: (known -> Map.merge(known, references))

    # A new row without its key would get one from the database, which names nobody.
    fields =
      for column <- Check.str_list(tbl.primary_key),
          is_map_key(own_references, column),
          reduce: fields do
        fields ->
          Map.update(fields, column, %{"required" => true}, &Map.put(&1, "required", true))
      end

    relationships =
      tbl.associations
      |> sorted_keys()
      |> Enum.reduce(%{}, fn aname, acc ->
        a = Map.fetch!(tbl.associations, aname)
        to_sn = Map.get(a, "to_schema")
        to_tbl = Map.get(tables, to_sn)
        ops = to_list(Map.get(a, "write"))

        if Map.get(a, "owned") == true and ops != [] and to_tbl != nil and
             not MapSet.member?(seen_tables, to_sn) do
          child_writes_spec = Map.new(ops, fn op -> {op, %{}} end)

          child_writes =
            compile_writes(
              child_writes_spec,
              to_tbl,
              tables,
              all_tenants?,
              MapSet.put(seen_tables, to_sn)
            )

          on = to_map(Map.get(a, "on"))
          on_keys = sorted_keys(on)
          child_writes = given_by_parent(child_writes, Map.values(on))

          rel = %{
            "ownership" => "owned",
            "cardinality" => Map.get(a, "cardinality"),
            "writable" => true,
            "parent_key" => if(length(on_keys) == 1, do: hd(on_keys), else: on_keys),
            "child_key" =>
              if(length(on_keys) == 1,
                do: Map.get(on, hd(on_keys)),
                else: Enum.map(on_keys, &Map.get(on, &1))
              ),
            "allowed_ops" => ops,
            "domain" => child_domain(aname, a, to_tbl, tables, child_writes, all_tenants?)
          }

          rel =
            rel
            |> maybe_put("min_items", Map.get(a, "min_items"))
            |> maybe_put("max_items", Map.get(a, "max_items"))
            |> maybe_put("unique_by", Map.get(a, "unique_by"))
            |> Map.put("identity_fields", a["identity"] || recognised_by(to_tbl, on))
            |> maybe_put("delete_missing", if(Map.get(a, "left_out") == "delete", do: true))
            |> Map.put(
              "write",
              maybe_put(
                %{"modes" => sent_as(a, to_tbl, tables)},
                "max_mutations",
                Map.get(a, "max_changes")
              )
            )

          Map.put(acc, aname, rel)
        else
          acc
        end
      end)

    %{"operations" => operations, "fields" => fields}
    |> maybe_put("scope", if(map_size(scope) > 0, do: scope))
    |> maybe_put("row_revision", tbl.row_revision)
    |> maybe_put("unique_keys", tbl.unique_keys)
    |> maybe_put("host_bound_fields", if(map_size(host_bound) > 0, do: host_bound))
    |> maybe_put("transitions", if(map_size(transitions) > 0, do: transitions))
    |> maybe_put("constraints", if(map_size(fks) > 0, do: %{"foreign_keys" => fks}))
    |> maybe_put("relationships", if(map_size(relationships) > 0, do: relationships))
  end

  # The primary key recognises a row below. What the row above and the tenant give of it is
  # not asked for, unless that is all of it.
  defp recognised_by(tbl, on) do
    key = Check.str_list(tbl.primary_key)

    case key -- (Map.values(on) ++ Map.values(tbl.scopes)) do
      [] -> key
      rest -> rest
    end
  end

  # The key of the row above is given to a row below, not asked for.
  defp given_by_parent(writes, columns) do
    Map.update!(writes, "fields", fn fields ->
      for {name, field} <- fields,
          field = if(name in columns, do: Map.delete(field, "required"), else: field),
          field != %{},
          into: %{},
          do: {name, field}
    end)
  end

  # The engine guards a reference by one column that is not in the primary key of its own row.
  # The others are declared to it: a primary key, or a part of one, that names a row, and a
  # reference by several columns, which cannot be guarded, so a write that gives one is refused.
  defp own_references(tbl, tables) do
    own_key = Check.str_list(tbl.primary_key)

    for {_name, %{"on" => %{} = on} = a} <- tbl.associations,
        a["owned"] != true,
        %{is_derived: false} = target <- [tables[a["to_schema"]]],
        columns = named_by(on, tbl),
        length(columns) > 1 or Enum.any?(columns, &(&1 in own_key)),
        names_key?(on, target),
        column <- columns,
        into: %{} do
      limit = if length(columns) > 1 or a["conditions"] not in [nil, []], do: %{"where" => [on]}
      {column, reference(target, on[column], limit)}
    end
  end

  # Columns named by `this` that say from which of several tables another column takes its row.
  # They are part of that reference, and the guard compares no such thing.
  defp kind_references(tbl, tables) do
    by_kind =
      for {_name, %{"on" => %{} = on} = a} <- tbl.associations,
          a["owned"] != true and not is_map(a["through"]),
          %{} = target <- [tables[a["to_schema"]]],
          names_key?(on, target),
          columns = for(["eq", _, ["this", column]] <- to_list(a["where"]), do: column),
          columns != [],
          do: {named_by(on, tbl), target, columns}

    for {_on, [_, _ | _] = several} <- Enum.group_by(by_kind, &elem(&1, 0)),
        {_on, target, columns} <- several,
        column <- columns,
        into: %{},
        do:
          {column,
           reference(target, primary_key_without_scopes(target), %{
             "where" => [["names_relation" | columns]]
           })}
  end

  # Whether `on` compares the whole primary key of the other table. Its scopes may stand beside.
  defp names_key?(on, target) do
    scopes = Map.values(target.scopes)
    key = Check.str_list(target.primary_key) -- scopes
    key != [] and Enum.sort(Map.values(on) -- scopes) == Enum.sort(key)
  end

  # The columns that a join table makes references: of this table, those that name the row in
  # between, and if this is the join table, those that name the rows at both ends. The engine
  # guards the columns of `on` by itself.
  defp join_table_references(tbl, tables) do
    between =
      for {_name, %{"through" => %{} = through}} <- tbl.associations,
          from = to_map(through["from"]),
          named_by(from, tbl) !=
            named_by(Map.new(Check.str_list(tbl.primary_key), &{&1, &1}), tbl),
          do: {from, tables[through["schema_name"]]}

    ends =
      for {_id, holder} <- tables,
          {_name, %{"through" => %{} = through} = a} <- holder.associations,
          %{source_table: name} <- [tables[through["schema_name"]]],
          name == tbl.source_table,
          reference <- [
            {to_map(through["to"]), tables[a["to_schema"]]},
            {Map.new(to_map(through["from"]), fn {from, to} -> {to, from} end), holder}
          ],
          do: reference

    for {on, %{is_derived: false} = target} <- between ++ ends,
        columns = named_by(on, tbl),
        column <- columns,
        given?(tbl.columns[column]),
        into: %{} do
      # A key of several columns cannot be guarded, so a write that gives one is refused.
      limit = if length(columns) > 1, do: %{"where" => [on]}
      {column, reference(target, on[column], limit)}
    end
  end

  defp named_by(on, tbl), do: sorted_keys(on) -- Map.values(tbl.scopes)

  defp given?(column),
    do: Enum.any?(["write", "value_from", "default"], &Map.has_key?(to_map(column), &1))

  # The guard compares the key and the tenant only, so a write that gives a limited reference
  # is refused.
  defp reference(target, field, limited) do
    maybe_put(
      %{
        "source" => "input",
        "references" => %{
          "relation" => target.source_table,
          "field" => field,
          "tenant_field" => Map.get(target.scopes, "tenant", false)
        }
      },
      "where",
      reference_limit(limited, target)
    )
  end

  # Explicit changes always, and a full list if `left_out` says what happens to the rows that
  # it leaves out. The engine cannot refuse a list for leaving some out, does not count those
  # that it deletes, and does not see whether they have rows below themselves. So it takes no
  # list in these three cases.
  defp sent_as(a, tbl, tables) do
    list? =
      case a["left_out"] do
        "keep" -> true
        "delete" -> rows_below(tbl, tables) == []
        _refused -> false
      end

    if list? and not is_map_key(a, "max_changes"),
      do: ["append_only", "delta", "full_set"],
      else: ["append_only", "delta"]
  end

  defp rows_below(tbl, tables) do
    for {name, a} <- tbl.associations, a["owned"] == true, not derived?(tables, a), do: name
  end

  # The rows below as a domain of their own, as the engine writes them.
  defp child_domain(name, a, tbl, tables, writes, all_tenants?) do
    schemas =
      for {sname, other} <- tables, sname != "source", into: narrowed_relations(tables) do
        {sname, runtime_relation(other, tables, sname)}
      end

    schemas =
      Map.put(schemas, "__v3_source", runtime_relation(tables["source"], tables, "source"))

    source = Map.get(schemas, a["narrowed_to"]) || runtime_relation(tbl, tables, tbl.schema_name)
    # The table that is written says in `writes.scope` that all tenants share it.
    source =
      if source[:tenant_field] == false, do: Map.delete(source, :tenant_field), else: source

    %{name: name, source: source, schemas: schemas, joins: %{}, writes: writes}
    |> maybe_put(:rules, tbl.rules)
    |> maybe_put(:tenants, if(all_tenants?, do: "all"))
    |> lower_rules()
  end

  # `rules` and `normalize` of the columns are entries of the rules of their table.
  defp lower_rules(domain) do
    case Selecto.Rule.FieldRules.lower(domain) do
      {:ok, lowered, _origins} ->
        lowered

      {:error, errors} ->
        raise Selecto.DomainValidator.ValidationError,
          message: Enum.map_join(errors, "; ", &(&1[:message] || inspect(&1))),
          errors: errors
    end
  end

  defp reference_limit(limited, target) do
    case {limited, Ordinary.table(target)} do
      {%{"where" => where}, _reason} -> where
      {_limited, nil} -> nil
      {_limited, reason} -> [["unsupported", reason]]
    end
  end

  defp primary_key_without_scopes(tbl) do
    scope_vals = Map.values(tbl.scopes)

    tbl.primary_key
    |> Check.str_list()
    |> Enum.reject(&(&1 in scope_vals))
    |> List.first()
  end

  defp compile_actions(v3_actions, root, tables) do
    transitions =
      root.columns
      |> sorted_keys()
      |> Enum.reduce(%{}, fn cname, acc ->
        case Map.get(to_map(Map.get(root.columns, cname)), "transitions") do
          tr when is_map(tr) -> Map.put(acc, cname, tr)
          _ -> acc
        end
      end)

    Map.new(v3_actions, fn {id, raw_action} ->
      action = to_map(raw_action)
      unsupported = unsupported_action_word(action, root)
      {execution, scope} = compile_action_execution(action, unsupported)
      {transition, preconditions} = compile_action_guards(action, execution, transitions)
      references = if execution, do: input_references(action, execution["set"], tables), else: %{}

      execution =
        if references == %{}, do: execution, else: Map.put(execution, "references", references)

      compiled =
        action
        |> Map.put("v3", true)
        |> maybe_put("unsupported", unsupported)
        |> maybe_put("scope", Map.get(action, "scope") || scope)
        |> maybe_put("execution", Map.get(action, "execution") || execution)
        |> maybe_put("transition", Map.get(action, "transition") || transition)
        |> maybe_put(
          "type",
          Map.get(action, "type") || if(transition != nil, do: "transition", else: nil)
        )
        |> maybe_put(
          "preconditions",
          Map.get(action, "preconditions") ||
            if(preconditions != [], do: preconditions, else: nil)
        )

      {id, compiled}
    end)
  end

  # What the ordinary engine cannot keep of an action. It would do the rest of the action
  # without it, so such an action gets no execution and the planner refuses it.
  defp unsupported_action_word(action, root) do
    inputs = to_map(action["inputs"])
    conditions = to_list(action["if"])

    cond do
      word = Enum.find(["cases", "targets", "collection_patches"], &Map.has_key?(action, &1)) ->
        word

      not Enum.all?(conditions, &Ordinary.action_condition?(&1, root)) ->
        "if"

      # Nothing here asks the host whether the caller may use the row.
      input_says?(inputs, "lookup_source") ->
        "lookup_source"

      unguarded_input?(inputs, action) ->
        "refers_to"

      # Without the input the column keeps its value, and a write here puts that of the host.
      host_value?(action_set(action), root) ->
        "value_from"

      true ->
        nil
    end
  end

  # A write checks the references of the columns that it sets, and of nothing else.
  defp unguarded_input?(inputs, action) do
    set = action_set(action)

    Enum.any?(inputs, fn {name, input} ->
      input = to_map(input)

      input_says?(to_map(input["item"]), "refers_to") or
        (Map.has_key?(input, "refers_to") and columns_of_input(set, name) == [])
    end)
  end

  defp action_set(action), do: to_map(action["update"] || action["insert"] || action["upsert"])

  defp host_value?(set, root) do
    Enum.any?(set, fn {column, value} ->
      match?(["input" | _], value) and is_map_key(to_map(root.columns[column]), "value_from")
    end)
  end

  defp input_says?(inputs, word) do
    Enum.any?(inputs, fn {_name, input} ->
      input = to_map(input)
      Map.has_key?(input, word) or input_says?(to_map(input["item"]), word)
    end)
  end

  defp columns_of_input(set, name),
    do: for({column, ["input", ^name]} <- to_map(set), do: column)

  # What an input says of the row that it names holds for the column that takes it.
  defp input_references(action, set, tables) do
    for {name, %{"refers_to" => refers_to}} <- to_map(action["inputs"]),
        {target, limited} = Check.referred(refers_to),
        %{} = table <- [tables[target]],
        column <- columns_of_input(set, name),
        into: %{},
        do: {column, reference(table, primary_key_without_scopes(table), limited)}
  end

  defp compile_action_execution(_action, unsupported) when unsupported != nil, do: {nil, nil}

  defp compile_action_execution(action, nil) do
    scope = if Map.get(action, "rows") == "many", do: "bulk", else: "row"

    cond do
      is_map(Map.get(action, "update")) ->
        {%{"kind" => "updato", "operation" => "update", "set" => Map.get(action, "update")},
         scope}

      is_map(Map.get(action, "insert")) ->
        {%{"kind" => "updato", "operation" => "insert", "set" => Map.get(action, "insert")},
         "collection"}

      is_map(Map.get(action, "upsert")) ->
        exec =
          %{"kind" => "updato", "operation" => "upsert", "set" => Map.get(action, "upsert")}
          |> maybe_put("conflict_target", Map.get(action, "conflict_target"))

        {exec, scope}

      Map.get(action, "delete") == true ->
        {%{"kind" => "updato", "operation" => "delete"}, scope}

      true ->
        {nil, nil}
    end
  end

  defp compile_action_guards(action, execution, transitions) do
    if_list = to_list(Map.get(action, "if"))
    set_map = if is_map(execution), do: to_map(Map.get(execution, "set")), else: %{}

    {transition, remaining} =
      Enum.reduce(if_list, {nil, []}, fn pred, {found_tr, acc} ->
        case {found_tr, pred} do
          {nil, ["eq", field, from_val]}
          when is_binary(field) and is_binary(from_val) ->
            to_val = Map.get(set_map, field)
            allowed = get_in(transitions, [field, from_val])

            if is_binary(to_val) and is_list(allowed) and to_val in allowed do
              {%{"field" => field, "from" => from_val, "to" => to_val}, acc}
            else
              {nil, [pred | acc]}
            end

          _ ->
            {found_tr, [pred | acc]}
        end
      end)

    {transition, remaining |> Enum.reverse() |> Enum.map(&%{"filter" => &1})}
  end

  # The source is refused for a filter that the engine cannot keep. In its place stands one
  # that no row meets.
  defp compile_filters(filters, key) do
    Enum.map(filters, fn filter ->
      if Ordinary.required_filters([filter]) == nil,
        do: filter |> Ordinary.portable() |> ComputedPredicates.to_filter(),
        else: {:and, [{key, nil}, {key, :not_null}]}
    end)
  end

  defp compile_orders(orders) do
    Enum.map(orders, fn
      [field, dir] = entry when is_binary(dir) ->
        case Map.fetch(@direction_atoms, dir) do
          {:ok, atom_dir} -> {field, atom_dir}
          :error -> entry
        end

      other ->
        other
    end)
  end

  defp compile_query_library(nil), do: nil

  defp compile_query_library(%{"orderings" => orderings} = library) when is_map(orderings) do
    compiled =
      Map.new(orderings, fn
        {id, %{"order_by" => orders} = spec} when is_list(orders) ->
          {id, Map.put(spec, "order_by", compile_orders(orders))}

        entry ->
          entry
      end)

    library
    |> Map.delete("orderings")
    |> compile_query_library()
    |> Map.put("orderings", compiled)
  end

  defp compile_query_library(library) when is_map(library) do
    case Map.get(library, "segments") do
      segments when is_map(segments) ->
        compiled_segments =
          Map.new(segments, fn {id, seg} ->
            seg = portable_segment(seg)

            if is_map(seg) and is_map(Map.get(seg, "parameters")) do
              params =
                Map.new(seg["parameters"], fn {pname, pspec} ->
                  if is_map(pspec) do
                    {pname, Map.put(pspec, "required", not Map.has_key?(pspec, "default"))}
                  else
                    {pname, pspec}
                  end
                end)

              {id, Map.put(seg, "parameters", params)}
            else
              {id, seg}
            end
          end)

        Map.put(library, "segments", compiled_segments)

      _ ->
        library
    end
  end

  defp compile_query_library(other), do: other

  defp portable_segment(%{"filters" => filters} = segment) when is_list(filters),
    do: Map.put(segment, "filters", Enum.map(filters, &Ordinary.portable/1))

  defp portable_segment(segment), do: segment

  defp compile_retarget(nil), do: nil

  defp compile_retarget(retarget) when is_map(retarget),
    do: Map.delete(retarget, "default_target")

  defp compile_retarget(other), do: other

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
  defp to_map(v) when is_map(v) and not is_struct(v), do: v
  defp to_map(_), do: %{}
  defp to_list(v) when is_list(v), do: v
  defp to_list(_), do: []
  defp sorted_keys(map), do: map |> Map.keys() |> Enum.sort()
end
