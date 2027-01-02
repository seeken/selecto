defmodule Selecto.Domain.V3.Lookup do
  @moduledoc """
  SQL-backed Domain v3 Remote Lookup Profile v1 (`remote_lookup.v1`) runtime.

  Executes parameterized SQL against any `Selecto.DB.Adapter` (SQLite, PostgreSQL,
  etc.) and enforces every refusal order, authorization check, warrant narrowing,
  polymorphic `this` disambiguation, `cases` selection, `may_leave` / `required_filters`
  interaction, and cross-domain `lookup.domain` rule specified by `remote-lookup-v1.md`
  and `domain-v3.md`.
  """

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Decode
  alias Selecto.Domain.V3.JSONSchema
  alias Selecto.Domain.V3.SQL

  @type refusal :: %{
          status: pos_integer(),
          code: String.t(),
          message: String.t(),
          details: map()
        }

  @doc """
  Executes a `remote_lookup.v1` request against a configured `%Selecto{}` whose
  domain is Domain v3.

  Options:
  - `:tenant` - caller tenant value
  - `:scopes` - map of secondary caller scopes (e.g. `%{"site" => 1}`)
  - `:capabilities` - list of caller capability strings
  - `:read_only` - boolean (default `false`)
  - `:max_rows` - optional integer cap
  - `:fields` - optional list of allowed field paths (warrant narrowing)
  - `:filters` - optional list of caller filter ASTs (warrant filters)
  - `:domains` - list or map of other registered Domain v3 documents / `%Selecto{}` structs
  - `:others` - map of other domain name => caller context map
  """
  @spec execute(Selecto.t(), map(), keyword()) :: {:ok, map()} | {:error, refusal()}
  def execute(%Selecto{domain: domain, adapter: adapter, connection: connection}, ask, opts \\ []) do
    v3 = v3_document!(domain)
    d = v3 |> Check.new_state() |> Check.read()
    fp = Map.get(domain, :domain_fingerprint) || Decode.fingerprint(v3)
    caller = build_caller(opts)

    with :ok <- validate_request(ask),
         :ok <- validate_fingerprint(ask, fp),
         :ok <- check_root_tenant(d, caller),
         {:ok, place} <- resolve_place(d, v3, ask, caller),
         {:ok, target_id, by_paths, limits} <- resolve_target(d, v3, ask, caller, place),
         {:ok, plan} <- resolve_lookup_plan(d, v3, target_id, by_paths, limits, ask, caller, opts),
         {:ok, req_keys} <- validate_keys(ask, plan.key_type) do
      SQL.refusing(%{status: 501, details: %{}}, fn ->
        run_lookup_sql(adapter, connection, fp, d, caller, ask, plan, req_keys)
      end)
    end
  end

  @doc """
  Describes the lookup metadata exposed for a column or action input for this
  caller (`remote_lookup.v1` "How a caller learns of it").

  Returns `nil` when no lookup is available for the caller,
  `%{"lookup_source" => name}` for a host-owned lookup source, or
  `%{"lookup" => %{"search" => boolean(), ...}}`.
  """
  @spec describe(Selecto.t() | map(), map(), keyword()) :: map() | nil
  def describe(selecto_or_doc, for_spec, opts \\ [])

  def describe(selecto_or_doc, for_spec, opts) when is_map(for_spec) do
    v3 =
      case selecto_or_doc do
        %Selecto{domain: domain} -> v3_document!(domain)
        %{v3_document: doc} -> doc
        doc when is_map(doc) -> doc
      end

    d = v3 |> Check.new_state() |> Check.read()
    caller = build_caller(opts)
    with_map = Keyword.get(opts, :with, %{})

    case describe_place_and_targets(d, v3, for_spec, with_map, caller) do
      nil ->
        nil

      {:lookup_source, name} ->
        %{"lookup_source" => name}

      {needs, targets} ->
        evaluate_describe_targets(d, v3, needs, targets, caller, opts)
    end
  end

  def describe(_selecto_or_doc, _for_spec, _opts), do: nil

  # ------------------------------------------------------------------ Request & Fingerprint Validation

  defp validate_request(ask) when not is_map(ask) or is_struct(ask) do
    refuse(400, "malformed_request", "lookup request must be a JSON object")
  end

  defp validate_request(ask) do
    with :ok <- check_protocol_version(ask),
         :ok <- validate_request_schema(ask) do
      :ok
    end
  end

  defp check_protocol_version(%{"format_version" => fv}) do
    if Decode.json_number?(fv) and Decode.exact_rat(fv) == {1, 1} do
      :ok
    else
      refuse(400, "unsupported_protocol_version", "unsupported lookup protocol version")
    end
  end

  defp check_protocol_version(_), do: :ok

  defp validate_request_schema(ask) do
    case JSONSchema.validate("remote-lookup-request.v1.schema.json", ask) do
      :ok ->
        :ok

      {:error, err} ->
        refuse(400, "malformed_request", err.message, %{"pointer" => err.pointer})
    end
  end

  defp validate_fingerprint(%{"domain" => %{"fingerprint" => want}}, fp) when is_binary(want) do
    want_bare = String.replace_prefix(want, "sha256:", "")
    got_bare = String.replace_prefix(fp, "sha256:", "")

    if want_bare == got_bare do
      :ok
    else
      refuse(409, "stale_domain_fingerprint", "domain fingerprint mismatch")
    end
  end

  defp validate_fingerprint(_ask, _fp), do: :ok

  defp check_root_tenant(d, caller) do
    all_tenants? = SQL.all_tenants?(d)
    has_tenant? = Map.has_key?(Check.scopes(d, "source"), "tenant")

    cond do
      all_tenants? and Map.get(caller, "tenant") != nil ->
        refuse(403, "operation_forbidden", "a report over all tenants takes no tenant")

      not all_tenants? and has_tenant? and Map.get(caller, "tenant") in [nil, ""] ->
        refuse(403, "missing_tenant_scope", "tenant scope is required")

      true ->
        :ok
    end
  end

  # ------------------------------------------------------------------ Place Resolution

  defp resolve_place(d, v3, ask, caller) do
    for_spec = to_map(Map.get(ask, "for"))
    with_map = to_map(Map.get(ask, "with"))

    case text(Map.get(for_spec, "column")) do
      "" ->
        resolve_action_place(d, v3, for_spec, with_map, caller)

      path ->
        resolve_column_place(d, v3, caller, "source", "", path, true)
    end
  end

  defp resolve_action_place(d, v3, for_spec, with_map, caller) do
    act_name = text(Map.get(for_spec, "action"))
    action = to_map_or_nil(Map.get(to_map(Map.get(v3, "actions")), act_name))

    if action == nil do
      refuse(422, "invalid_field", "unknown action")
    else
      check_runs = fn ->
        if not may?(caller, Map.get(action, "capability")) or Map.get(caller, "read_only") == true do
          forbidden()
        else
          :ok
        end
      end

      raw_in =
        if Map.has_key?(for_spec, "group_input") and Map.get(for_spec, "group_input") != nil,
          do: text(Map.get(for_spec, "group_input")),
          else: text(Map.get(for_spec, "input"))

      {name, further} = split_dot_once(raw_in)

      if Map.get(for_spec, "group_input") != nil do
        g_inputs = to_map(Map.get(to_map(Map.get(action, "groups")), "inputs"))
        inp = to_map_or_nil(Map.get(g_inputs, name))

        inp =
          if further != "" and inp != nil,
            do: entry(inp, further),
            else: inp

        if inp == nil do
          refuse(422, "invalid_field", "unknown group input")
        else
          with :ok <- check_runs.() do
            {:ok,
             %{
               table: "",
               path: "",
               columns: [],
               input: inp,
               action: action,
               sets: nil,
               given: %{},
               sources: %{},
               selected: MapSet.new()
             }}
          end
        end
      else
        base_inputs = to_map(Map.get(action, "inputs"))
        cases = to_list(Map.get(action, "cases"))

        with {:ok, inputs, sets, selected} <-
               resolve_action_case(action, base_inputs, cases, name, with_map, check_runs) do
          case to_map_or_nil(Map.get(inputs, name)) do
            nil ->
              refuse(422, "invalid_field", "unknown action input")

            inp ->
              with :ok <- check_runs.() do
                if further != "" do
                  resolve_nested_action_input(d, v3, caller, action, inp, name, further, selected)
                else
                  build_action_input_place(action, sets, inp, name, selected)
                end
              end
          end
        end
      end
    end
  end

  defp resolve_action_case(action, base_inputs, [], _name, _with_map, _check_runs) do
    {:ok, base_inputs, action, MapSet.new()}
  end

  defp resolve_action_case(_action, base_inputs, cases, name, with_map, check_runs) do
    exists? =
      Map.has_key?(base_inputs, name) or
        Enum.any?(cases, fn c -> Map.has_key?(to_map(Map.get(to_map(c), "inputs")), name) end)

    if not exists? do
      refuse(422, "invalid_field", "unknown action input")
    else
      with :ok <- check_runs.() do
        result =
          Enum.reduce_while(cases, {:ok, nil, MapSet.new()}, fn c_raw, {:ok, chosen, sel} ->
            c = to_map(c_raw)
            when_map = to_map(Map.get(c, "when"))

            case check_case_when(when_map, with_map, base_inputs, sel) do
              {:ok, true, next_sel} -> {:cont, {:ok, c, next_sel}}
              {:ok, false, next_sel} -> {:cont, {:ok, chosen, next_sel}}
              {:error, _} = err -> {:halt, err}
            end
          end)

        with {:ok, chosen, selected} <- result do
          if chosen == nil or
               (not Map.has_key?(base_inputs, name) and
                  not Map.has_key?(to_map(Map.get(chosen, "inputs")), name)) do
            refuse(
              422,
              "invalid_parameter",
              "with values do not select a valid case for this input"
            )
          else
            merged_inputs = Map.merge(base_inputs, to_map(Map.get(chosen, "inputs")))
            {:ok, merged_inputs, chosen, selected}
          end
        end
      end
    end
  end

  defp check_case_when(when_map, with_map, base_inputs, selected) do
    when_map
    |> sorted_keys()
    |> Enum.reduce_while({:ok, true, selected}, fn in_k, {:ok, fits?, sel} ->
      sel = MapSet.put(sel, in_k)
      wanted = Map.get(when_map, in_k)

      given_res =
        cond do
          Map.has_key?(with_map, in_k) ->
            {:ok, Map.get(with_map, in_k)}

          Map.has_key?(to_map(Map.get(base_inputs, in_k)), "default") ->
            {:ok, Map.get(to_map(Map.get(base_inputs, in_k)), "default")}

          true ->
            :missing
        end

      case given_res do
        :missing ->
          {:halt, needs_refusal([in_k])}

        {:ok, given} ->
          match? = scalar_same?(given, wanted)
          {:cont, {:ok, fits? and match?, sel}}
      end
    end)
  end

  defp entry(input, path) do
    Enum.reduce(String.split(path, "."), input, fn step, cur ->
      case to_map_or_nil(cur) do
        nil -> nil
        m -> to_map_or_nil(Map.get(to_map(Map.get(m, "item")), step))
      end
    end)
  end

  defp resolve_nested_action_input(d, v3, caller, action, inp, name, further, selected) do
    case entry(inp, further) do
      item when is_map(item) ->
        {:ok,
         %{
           table: "",
           path: "",
           columns: [],
           input: item,
           action: action,
           sets: nil,
           given: %{},
           sources: %{},
           selected: selected
         }}

      nil ->
        patches = to_map(Map.get(action, "collection_patches"))

        patch_match =
          patches
          |> sorted_keys()
          |> Enum.find_value(fn pk ->
            patch = to_map(Map.get(patches, pk))
            if Map.get(patch, "from_input") == name, do: patch, else: nil
          end)

        case patch_match do
          nil ->
            refuse(422, "invalid_field", "unknown nested action input")

          patch ->
            with {:ok, sub} <-
                   resolve_column_place(
                     d,
                     v3,
                     caller,
                     "source",
                     "",
                     text(Map.get(patch, "target")) <> "." <> further,
                     false
                   ) do
              {:ok, %{sub | action: action, selected: selected}}
            end
        end
    end
  end

  defp build_action_input_place(action, sets, inp, name, selected) do
    {cols, sources, given} =
      Enum.reduce(~w(update insert upsert), {[], %{}, %{}}, fn word, {c_acc, s_acc, g_acc} ->
        smap = to_map(Map.get(sets, word))

        smap
        |> sorted_keys()
        |> Enum.reduce({c_acc, s_acc, g_acc}, fn col, {c, s, g} ->
          case Map.get(smap, col) do
            ["input", target_in] when is_binary(target_in) ->
              if target_in == name do
                {[col | c], s, g}
              else
                {c, Map.put(s, col, target_in), g}
              end

            val when is_list(val) ->
              {c, s, g}

            val ->
              {c, s, Map.put(g, col, val)}
          end
        end)
      end)

    both_update = Map.merge(to_map(Map.get(action, "update")), to_map(Map.get(sets, "update")))

    {:ok,
     %{
       table: "source",
       path: "",
       columns: Enum.sort(cols),
       input: inp,
       action: action,
       sets: %{"update" => both_update},
       given: given,
       sources: sources,
       selected: selected
     }}
  end

  defp resolve_column_place(d, v3, caller, tbl_id, path, name, check_writes?) do
    tbl = Map.get(d.tables, tbl_id, %{})

    case split_dot_once(name) do
      {first, rest} when rest != "" ->
        a = to_map_or_nil(Map.get(to_map(Map.get(tbl, "associations")), first))

        cond do
          a == nil or Map.get(a, "owned") != true ->
            refuse(422, "invalid_field", "unknown association in column path")

          Map.get(a, "write") == nil ->
            forbidden()

          true ->
            to_id = Check.leads_to(d, tbl_id, first)
            resolve_column_place(d, v3, caller, to_id, path <> first <> ".", rest, check_writes?)
        end

      {col_name, ""} ->
        col = to_map_or_nil(Map.get(to_map(Map.get(tbl, "columns")), col_name))

        cond do
          col == nil ->
            refuse(422, "invalid_field", "unknown column")

          check_writes? and
              (Map.get(col, "write") == nil or not is_map(Map.get(v3, "writes")) or
                 Map.get(caller, "read_only") == true or
                 not may?(caller, Map.get(col, "capability"))) ->
            forbidden()

          true ->
            sources =
              tbl
              |> Map.get("columns", %{})
              |> Map.keys()
              |> Map.new(fn k -> {k, k} end)

            {:ok,
             %{
               table: tbl_id,
               path: path,
               columns: [col_name],
               input: %{},
               action: nil,
               sets: nil,
               given: %{},
               sources: sources,
               selected: MapSet.new()
             }}
        end
    end
  end

  # ------------------------------------------------------------------ Target & Limit Resolution

  defp resolve_target(d, v3, ask, caller, p) do
    with_map = to_map(Map.get(ask, "with"))
    init_needed = p.selected || MapSet.new()

    {target, limits} = take_ref("", [], Map.get(p.input, "refers_to"))

    col_result =
      Enum.reduce_while(p.columns, {:ok, target, [], limits, init_needed}, fn cname,
                                                                              {:ok, tgt, ways_acc,
                                                                               lims, needed} ->
        col = to_map(Map.get(to_map(Map.get(Map.get(d.tables, p.table, %{}), "columns")), cname))
        {tgt, lims} = take_ref(tgt, lims, Map.get(col, "refers_to"))

        matching_guards =
          for g <- Check.guards(d, p.table),
              a = g.association,
              to_id = Check.leads_to(d, p.table, g.name),
              kp = Check.key_part(d, Map.get(a, "on"), to_id),
              kp != nil and map_size(kp) == 1 and Map.has_key?(kp, cname) do
            Map.put(g, :to_id, to_id)
          end

        several? = length(matching_guards) > 1

        chosen_res =
          if several? do
            disambiguate_polymorphic_guards(d, p, matching_guards, with_map, needed)
          else
            {:ok, matching_guards, needed}
          end

        case chosen_res do
          {:error, _} = err ->
            {:halt, err}

          {:ok, chosen_ways, next_needed} ->
            {next_tgt, new_ways} =
              if chosen_ways == [] do
                {tgt, [%{column: p.path <> cname, path: "", where: [], needs: false}]}
              else
                Enum.reduce(chosen_ways, {tgt, []}, fn w, {_t, acc_w} ->
                  w_where = to_list(Map.get(w.association, "where"))

                  w_where =
                    if several? do
                      Enum.reject(w_where, fn
                        ["eq", _f, ["this", _tcol]] -> true
                        _ -> false
                      end)
                    else
                      w_where
                    end

                  needs_this? =
                    Enum.any?(w_where, fn wf ->
                      Check.walk_filter(
                        wf,
                        false,
                        fn flag, _ -> flag end,
                        fn flag, kind, _ -> flag or kind == "this" end,
                        fn flag, _, _ -> flag end
                      )
                    end)

                  {w.to_id,
                   acc_w ++
                     [
                       %{
                         column: p.path <> cname,
                         path: p.path <> w.name <> ".",
                         where: w_where,
                         needs: needs_this?
                       }
                     ]}
                end)
              end

            {:cont, {:ok, next_tgt, ways_acc ++ new_ways, lims, next_needed}}
        end
      end)

    with {:ok, target, all_ways, limits, needed} <- col_result,
         :ok <- check_unneeded(with_map, needed),
         :ok <- check_lookup_source(p.input),
         :ok <- if(target == "", do: forbidden(), else: :ok),
         {:ok, limits} <-
           apply_domain_and_caller_filters(d, v3, caller, p, target, all_ways, limits) do
      paths =
        case Enum.map(all_ways, & &1.path) do
          [] -> [""]
          ps -> ps
        end

      {:ok, target, paths, limits}
    end
  end

  defp take_ref(target, limits, nil), do: {target, limits}

  defp take_ref(target, limits, val) do
    case Check.referred(val) do
      {"", _} ->
        {target, limits}

      {tname, more} ->
        extra =
          if is_map(more) do
            more
            |> Map.get("where")
            |> to_list()
            |> Enum.map(fn f -> %{filter: f, way: %{column: "", path: "", where: []}} end)
          else
            []
          end

        {tname, limits ++ extra}
    end
  end

  defp disambiguate_polymorphic_guards(d, p, ways, with_map, needed) do
    res =
      Enum.reduce_while(ways, {:ok, [], needed}, fn w, {:ok, fits, acc_needed} ->
        w_where = to_list(Map.get(w.association, "where"))

        where_res =
          Enum.reduce_while(w_where, {:ok, true, acc_needed}, fn
            ["eq", lhs_col, ["this", this_col]], {:ok, chosen?, n_set} ->
              given_res =
                cond do
                  Map.has_key?(p.given, this_col) ->
                    {:ok, Map.get(p.given, this_col), n_set}

                  Map.has_key?(p.sources, this_col) ->
                    from = Map.get(p.sources, this_col)
                    n_set = MapSet.put(n_set, from)

                    if not Map.has_key?(with_map, from) do
                      needs_refusal([from])
                    else
                      given = Map.get(with_map, from)

                      if not is_binary(given) and
                           Check.column_type(d, p.table, this_col) == "string" do
                        refuse(422, "invalid_parameter", "with value #{from} must be a string")
                      else
                        {:ok, given, n_set}
                      end
                    end

                  true ->
                    forbidden()
                end

              case given_res do
                {:error, _} = err ->
                  {:halt, err}

                {:ok, given, n_set2} ->
                  other_col =
                    d.tables
                    |> Map.get(w.to_id, %{})
                    |> Map.get("columns", %{})
                    |> Map.get(text(lhs_col))
                    |> to_map()

                  expr = Map.get(to_map(Map.get(other_col, "computed")), "expression")

                  case expr do
                    ["literal", lit_val] ->
                      {:cont, {:ok, chosen? and scalar_same?(lit_val, given), n_set2}}

                    _ ->
                      {:halt, forbidden()}
                  end
              end

            _other_filter, acc ->
              {:cont, acc}
          end)

        case where_res do
          {:error, _} = err -> {:halt, err}
          {:ok, true, n_set} -> {:cont, {:ok, fits ++ [w], n_set}}
          {:ok, false, n_set} -> {:cont, {:ok, fits, n_set}}
        end
      end)

    with {:ok, fits, next_needed} <- res do
      if length(fits) == 1 do
        {:ok, fits, next_needed}
      else
        refuse(422, "invalid_parameter", "with values do not uniquely select a target table")
      end
    end
  end

  defp check_unneeded(with_map, needed) do
    extra =
      with_map
      |> sorted_keys()
      |> Enum.reject(&MapSet.member?(needed, &1))

    if extra == [] do
      :ok
    else
      refuse(422, "invalid_parameter", "unneeded values in with", %{"unneeded" => extra})
    end
  end

  defp check_lookup_source(input) when is_map(input) do
    if Map.get(input, "lookup_source") != nil do
      refuse(501, "operation_unsupported", "host lookup_source is not served by core lookup")
    else
      :ok
    end
  end

  defp apply_domain_and_caller_filters(d, v3, caller, p, target, all_ways, limits) do
    leaves =
      if p.action != nil do
        Check.str_list(Map.get(p.action, "may_leave"))
      else
        Check.str_list(
          Map.get(to_map(Map.get(to_map(Map.get(v3, "writes")), "update")), "may_leave")
        )
      end

    sets =
      cond do
        p.action == nil and p.table != "source" ->
          %{p.table => p.columns}

        p.action != nil and is_map(p.sets) ->
          %{"source" => sorted_keys(to_map(Map.get(p.sets, "update")))}

        true ->
          %{"source" => p.columns}
      end

    required = Check.apart(Map.get(v3, "required_filters"))

    limits =
      Enum.reduce(required, limits, fn f, acc ->
        case alone(d, f, all_ways) do
          {:ok, way} ->
            if Check.lifted?(d, f, leaves, sets) do
              acc
            else
              acc ++ [%{filter: f, way: way}]
            end

          :none ->
            acc
        end
      end)

    caller
    |> Map.get("filters")
    |> Check.apart()
    |> Enum.reduce_while({:ok, limits}, fn f, {:ok, acc} ->
      case alone(d, f, all_ways) do
        {:ok, way} ->
          kept = %{filters: behind(way, required), asked: [f], steps: steps(way)}
          {:cont, {:ok, acc ++ [%{filter: f, way: way, kept: kept}]}}

        :none ->
          flds = filter_fields(f)

          touches? =
            Enum.any?(flds, fn fld ->
              Enum.any?(all_ways, fn w -> w.column == fld end) or
                passes?(d, Check.way_to(fld), target)
            end)

          if touches?, do: {:halt, forbidden()}, else: {:cont, {:ok, acc}}
      end
    end)
  end

  defp steps(way), do: String.split(way.path, ".", trim: true)

  # The filters that speak only of rows behind the association of this way.
  defp behind(%{path: ""}, _filters), do: []

  defp behind(way, filters) do
    Enum.filter(filters, fn f ->
      Enum.all?(filter_fields(f), &String.starts_with?(&1, way.path))
    end)
  end

  defp passes?(d, path, target) do
    target_src = text(Map.get(Map.get(d.tables, target, %{}), "source_table"))

    if path == "" do
      Check.same_table?(
        text(Map.get(Map.get(d.tables, "source", %{}), "source_table")),
        target_src
      )
    else
      path
      |> String.split(".")
      |> Enum.reduce_while("source", fn step, id ->
        next = Check.leads_to(d, id, step)

        cond do
          next == "" ->
            {:halt, false}

          Check.same_table?(
            text(Map.get(Map.get(d.tables, next, %{}), "source_table")),
            target_src
          ) ->
            {:halt, true}

          true ->
            {:cont, next}
        end
      end) == true
    end
  end

  defp filter_fields(f) do
    add_f = fn acc, fld -> acc ++ [fld] end

    Check.walk_filter(
      f,
      [],
      add_f,
      Check.fields_only(add_f),
      fn acc, path, inner ->
        acc = acc ++ [path <> "."]

        if inner != nil do
          acc ++ Enum.map(filter_fields(inner), fn sub -> path <> "." <> sub end)
        else
          acc
        end
      end
    )
  end

  defp reads_tables(d, id, filter) do
    Enum.flat_map(filter_fields(filter), fn fld ->
      way = Check.way_to(fld)

      way
      |> String.split(".")
      |> Enum.reject(&(&1 == ""))
      |> Enum.reduce_while({id, []}, fn step, {at, found} ->
        a = d.tables |> Map.get(at, %{}) |> Map.get("associations", %{}) |> Map.get(step, %{})
        where = to_list(Map.get(a, "where"))
        next = Check.leads_to(d, at, step)

        if next == "" do
          {:halt, {next, found}}
        else
          sub = Enum.flat_map(where, fn wf -> reads_tables(d, next, wf) end)
          {:cont, {next, found ++ [next | sub]}}
        end
      end)
      |> elem(1)
    end)
  end

  defp alone(d, filter, all_ways) do
    Enum.find_value(all_ways, :none, fn w ->
      if String.contains?(w.column, ".") do
        nil
      else
        field_cb = fn fits?, fld ->
          behind? =
            w.path != "" and not w.needs and String.starts_with?(fld, w.path) and
              all_one_hops?(
                d,
                Check.end_table(d, "source", w.path),
                Check.way_to(String.replace_prefix(fld, w.path, ""))
              )

          fits? and (fld == w.column or behind?)
        end

        fits? =
          Check.walk_filter(
            filter,
            true,
            field_cb,
            Check.fields_only(field_cb),
            fn f?, epath, _inner ->
              f? and w.path != "" and not w.needs and String.starts_with?(epath <> ".", w.path)
            end
          )

        if fits?, do: {:ok, w}, else: nil
      end
    end)
  end

  defp all_one_hops?(_d, _id, ""), do: true

  defp all_one_hops?(d, id, rest) do
    rest
    |> String.split(".")
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while(id, fn step, cur ->
      a = d.tables |> Map.get(cur, %{}) |> Map.get("associations", %{}) |> Map.get(step, %{})

      if Map.get(a, "cardinality") == "many" do
        {:halt, false}
      else
        {:cont, Check.end_table(d, cur, step)}
      end
    end) != false
  end

  # ------------------------------------------------------------------ Lookup Plan & Cross-Domain

  defp resolve_lookup_plan(d, v3, target_id, by_paths, limits, ask, caller, opts) do
    tbl = Map.get(d.tables, target_id, %{})
    lookup = to_map_or_nil(Map.get(tbl, "lookup"))

    if lookup == nil or not may?(caller, Map.get(lookup, "capability")) do
      forbidden()
    else
      key_col = Check.row_key_only(d, target_id)
      label_col = text(Map.get(tbl, "label_field"))
      hidden_paths = Check.str_list(Map.get(v3, "hidden_paths"))

      base_allowed? = fn col ->
        not Enum.any?(by_paths, fn p -> (p <> col) in hidden_paths end) and
          may?(
            caller,
            Map.get(to_map(Map.get(to_map(Map.get(tbl, "columns")), col)), "capability")
          ) and
          (not Map.has_key?(caller, "fields") or
             not Enum.any?(by_paths, fn p ->
               p == "" or (p <> col) not in Check.str_list(Map.get(caller, "fields"))
             end))
      end

      other_name = text(Map.get(lookup, "domain"))

      with {:ok, plan_base} <-
             maybe_switch_domain(
               d,
               target_id,
               tbl,
               lookup,
               key_col,
               label_col,
               base_allowed?,
               limits,
               caller,
               other_name,
               opts
             ) do
        if not plan_base.allowed?.(key_col) or not plan_base.allowed?.(plan_base.label_col) do
          forbidden()
        else
          raw_search =
            if Map.get(plan_base.lookup, "search") != nil,
              do: Check.str_list(Map.get(plan_base.lookup, "search")),
              else: [plan_base.label_col]

          raw_show = Check.str_list(Map.get(plan_base.lookup, "show"))
          search_cols = Enum.filter(raw_search, plan_base.allowed?)
          show_cols = Enum.filter(raw_show, plan_base.allowed?)

          words =
            ask
            |> Map.get("search")
            |> text()
            |> String.downcase()
            |> String.split(~r/\s+/, trim: true)

          if words != [] and search_cols == [] do
            forbidden()
          else
            with :ok <-
                   check_all_scopes(
                     d,
                     target_id,
                     plan_base.both_callers,
                     plan_base.limits,
                     caller
                   ) do
              key_type = d |> Check.column_type(target_id, key_col) |> String.downcase()

              {:ok,
               Map.merge(plan_base, %{
                 target_id: target_id,
                 key_col: key_col,
                 key_type: key_type,
                 search_cols: search_cols,
                 show_cols: show_cols,
                 words: words
               })}
            end
          end
        end
      end
    end
  end

  defp maybe_switch_domain(
         d,
         target_id,
         tbl,
         lookup,
         _key_col,
         label_col,
         allowed?,
         limits,
         caller,
         "",
         _opts
       ) do
    {:ok,
     %{
       tbl: tbl,
       lookup: lookup,
       label_col: label_col,
       allowed?: allowed?,
       limits: limits,
       both_callers: [caller],
       max_bounds: [Map.get(caller, "max_rows")],
       active_d: d,
       active_tbl: target_id
     }}
  end

  defp maybe_switch_domain(
         d,
         target_id,
         _tbl,
         _lookup,
         key_col,
         _label_col,
         base_allowed?,
         limits,
         caller,
         other_name,
         opts
       ) do
    known = index_other_domains(d, Keyword.get(opts, :domains), Map.get(caller, "others"))
    other = Check.searched_by_domain(d, target_id, known)
    raw_other_caller = to_map_or_nil(Map.get(to_map(Map.get(caller, "others")), other_name))

    if other == nil or raw_other_caller == nil or not base_allowed?.(key_col) do
      forbidden()
    else
      there_caller = normalize_other_caller(raw_other_caller)
      other_source = Map.get(other.tables, "source", %{})
      other_lookup = to_map_or_nil(Map.get(other_source, "lookup"))

      if other_lookup == nil or not may?(there_caller, Map.get(other_lookup, "capability")) do
        forbidden()
      else
        required = Check.apart(Map.get(other.raw, "required_filters"))
        asked = Check.apart(Map.get(there_caller, "filters"))

        extra_limits =
          Enum.map(required ++ asked, fn f ->
            %{
              filter: f,
              kept: %{filters: required, asked: asked, steps: []},
              way: %{column: "", path: "", where: []},
              check_d: other,
              caller: there_caller,
              from_table: "source"
            }
          end)

        other_hidden = Check.str_list(Map.get(other.raw, "hidden_paths"))

        other_allowed? = fn col ->
          cmeta = to_map(Map.get(to_map(Map.get(other_source, "columns")), col))

          col not in other_hidden and
            Map.get(cmeta, "hidden") != true and
            may?(there_caller, Map.get(cmeta, "capability")) and
            (not Map.has_key?(there_caller, "fields") or
               col in Check.str_list(Map.get(there_caller, "fields")))
        end

        {:ok,
         %{
           tbl: other_source,
           lookup: other_lookup,
           label_col: text(Map.get(other_source, "label_field")),
           allowed?: other_allowed?,
           limits: limits ++ extra_limits,
           both_callers: [caller, there_caller],
           max_bounds: [Map.get(caller, "max_rows"), Map.get(there_caller, "max_rows")],
           active_d: other,
           active_tbl: "source"
         }}
      end
    end
  end

  defp check_all_scopes(d, target_id, both_callers, limits, default_caller) do
    tgt_scopes = Check.scopes(d, target_id)

    missing_target =
      Enum.any?(both_callers, fn one_caller ->
        Enum.any?(Map.keys(tgt_scopes), fn sc -> SQL.scope_val(one_caller, sc) in [nil, ""] end)
      end)

    if missing_target do
      refuse(403, "missing_tenant_scope", "required scope is missing")
    else
      missing_limit =
        Enum.any?(limits, fn lim ->
          lim_d = Map.get(lim, :check_d, d)
          lim_caller = Map.get(lim, :caller, default_caller)
          way_path = Map.get(Map.get(lim, :way, %{}), :path, "")
          from_id = if way_path != "", do: "source", else: Map.get(lim, :from_table, target_id)

          Enum.any?(reads_tables(lim_d, from_id, lim.filter), fn rid ->
            Enum.any?(Map.keys(Check.scopes(lim_d, rid)), fn sc ->
              SQL.scope_val(lim_caller, sc) in [nil, ""]
            end)
          end)
        end)

      if missing_limit do
        refuse(403, "missing_tenant_scope", "required scope is missing for filter table")
      else
        :ok
      end
    end
  end

  defp validate_keys(ask, key_type) do
    case Map.get(ask, "keys") do
      keys when is_list(keys) and keys != [] ->
        Enum.reduce_while(keys, {:ok, [], MapSet.new()}, fn k, {:ok, acc, seen} ->
          case validate_key_type(k, key_type) do
            :ok ->
              sk = to_string(k)

              if MapSet.member?(seen, sk) do
                {:cont, {:ok, acc, seen}}
              else
                {:cont, {:ok, acc ++ [k], MapSet.put(seen, sk)}}
              end

            err ->
              {:halt, err}
          end
        end)
        |> case do
          {:ok, list, _} -> {:ok, list}
          err -> err
        end

      _ ->
        {:ok, []}
    end
  end

  defp validate_key_type(val, type) when type in ["integer", "bigint"] do
    cond do
      is_integer(val) ->
        :ok

      is_binary(val) and Regex.match?(~r/\A-?(?:0|[1-9][0-9]*)\z/, val) ->
        case Integer.parse(val) do
          {n, ""} when n >= -9_223_372_036_854_775_808 and n <= 9_223_372_036_854_775_807 -> :ok
          _ -> refuse(422, "invalid_parameter", "key out of int64 range")
        end

      true ->
        refuse(422, "invalid_parameter", "key has invalid integer type")
    end
  end

  defp validate_key_type(val, "uuid") do
    if is_binary(val) and
         Regex.match?(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i, val),
       do: :ok,
       else: refuse(422, "invalid_parameter", "key has invalid uuid type")
  end

  defp validate_key_type(val, "boolean") do
    if is_boolean(val),
      do: :ok,
      else: refuse(422, "invalid_parameter", "key has invalid boolean type")
  end

  defp validate_key_type(val, _type) do
    if is_binary(val),
      do: :ok,
      else: refuse(422, "invalid_parameter", "key has invalid string type")
  end

  # ------------------------------------------------------------------ SQL Execution

  defp run_lookup_sql(adapter, connection, fp, d, caller, ask, plan, req_keys) do
    alias_name = "__lkp"
    tbl_sql = SQL.table(adapter, plan.active_d, plan.active_tbl, %{})
    sel_cols = Enum.uniq([plan.key_col, plan.label_col | plan.show_cols])

    {where_parts, params} =
      Enum.flat_map_reduce(plan.both_callers, [], fn one_caller, params ->
        SQL.limits(adapter, d, one_caller, plan.target_id, alias_name, params)
      end)

    # Limits of one list stand beside each other. Together they mean one row of an association.
    {where_parts, params, _seq} =
      plan.limits
      |> Enum.chunk_by(&Map.delete(&1, :filter))
      |> Enum.reduce({where_parts, params, 0}, fn [lim | _] = list, {w_acc, p_acc, seq} ->
        row = {Map.get(lim, :from_table, plan.target_id), alias_name}
        way = Map.get(lim, :way, %{column: "", path: "", where: []})

        # An `exists` of the caller finds only rows that the domain has.
        way =
          case lim do
            %{kept: kept} ->
              Map.put(way, :required, SQL.required(kept.filters, kept.asked, kept.steps, row))

            _ ->
              way
          end

        {conds, p2, s2} =
          SQL.all_hold(
            adapter,
            Map.get(lim, :check_d, d),
            Map.get(lim, :caller, caller),
            Enum.map(list, & &1.filter),
            elem(row, 0),
            alias_name,
            [way: way, key_col: plan.key_col],
            p_acc,
            seq
          )

        {w_acc ++ conds, p2, s2}
      end)

    {where_parts, params} =
      Enum.reduce(plan.words, {where_parts, params}, fn word, {w_acc, p_acc} ->
        pattern = "%" <> SQL.escape_like(word) <> "%"

        {or_terms, p_acc2} =
          Enum.reduce(plan.search_cols, {[], p_acc}, fn scol, {o_acc, p2} ->
            {ph, p3} = SQL.bind(adapter, pattern, p2)
            {o_acc ++ [SQL.like_ci(adapter, SQL.qualified(adapter, alias_name, scol), ph)], p3}
          end)

        {w_acc ++ ["(" <> Enum.join(or_terms, " OR ") <> ")"], p_acc2}
      end)

    {where_parts, params} =
      if req_keys != [] do
        {phs, p2} =
          Enum.reduce(req_keys, {[], params}, fn k, {acc, p} ->
            {ph, p_next} = SQL.bind(adapter, k, p)
            {acc ++ [ph], p_next}
          end)

        cond_sql =
          SQL.qualified(adapter, alias_name, plan.key_col) <>
            " IN (" <> Enum.join(phs, ", ") <> ")"

        {where_parts ++ [cond_sql], p2}
      else
        {where_parts, params}
      end

    raw_order =
      case Map.get(plan.lookup, "order_by") do
        list when is_list(list) -> list
        _ -> [[plan.label_col, "asc"]]
      end

    order_sql =
      (raw_order ++ [[plan.key_col, "asc"]])
      |> Enum.filter(fn [col, _dir] -> plan.allowed?.(col) end)
      |> Enum.map(fn [col, dir] ->
        SQL.qualified(adapter, alias_name, col) <> " " <> SQL.order_direction_sql(dir)
      end)

    most = if req_keys != [], do: length(req_keys), else: 20

    most =
      case Map.get(ask, "limit") do
        n when is_integer(n) -> n
        _ -> most
      end

    most =
      Enum.reduce(plan.max_bounds, most, fn
        bound, acc when is_integer(bound) and bound < acc -> bound
        _, acc -> acc
      end)

    fetch_limit = most + 1

    sel_sql =
      Enum.map_join(sel_cols, ", ", fn col ->
        SQL.qualified(adapter, alias_name, col) <> " AS " <> SQL.quote_ident(adapter, col)
      end)

    sql =
      "SELECT #{sel_sql} FROM #{tbl_sql} AS #{SQL.quote_ident(adapter, alias_name)}" <>
        if(where_parts == [], do: "", else: " WHERE " <> Enum.join(where_parts, " AND ")) <>
        if(order_sql == [], do: "", else: " ORDER BY " <> Enum.join(order_sql, ", ")) <>
        " LIMIT #{fetch_limit}"

    case SQL.query(adapter, connection, sql, params) do
      {:ok, %{rows: fetched}} ->
        has_more? = length(fetched) > most
        rows_slice = Enum.take(fetched, most)
        col_idx = sel_cols |> Enum.with_index() |> Map.new()

        label_type =
          plan.active_d |> Check.column_type(plan.active_tbl, plan.label_col) |> String.downcase()

        out_rows =
          Enum.map(rows_slice, fn r ->
            kval = format_value(Enum.at(r, col_idx[plan.key_col]), plan.key_type)
            lval = format_value(Enum.at(r, col_idx[plan.label_col]), label_type)

            shown =
              Map.new(plan.show_cols, fn sc ->
                stype =
                  plan.active_d |> Check.column_type(plan.active_tbl, sc) |> String.downcase()

                {sc, format_value(Enum.at(r, col_idx[sc]), stype)}
              end)

            %{"key" => kval, "label" => lval, "show" => shown}
          end)

        cols_map = to_map(Map.get(plan.tbl, "columns"))

        out_cols =
          [
            column_desc("key", Map.get(cols_map, plan.key_col), false),
            column_desc("label", Map.get(cols_map, plan.label_col), false)
            | Enum.map(plan.show_cols, fn sc ->
                column_desc("show." <> sc, Map.get(cols_map, sc), true)
              end)
          ]

        {:ok,
         %{
           "format" => "selecto.lookup-result",
           "format_version" => 1,
           "domain" => %{"fingerprint" => "sha256:" <> String.replace_prefix(fp, "sha256:", "")},
           "columns" => out_cols,
           "rows" => out_rows,
           "has_more" => has_more?
         }}

      {:error, reason} ->
        refuse(500, "query_failed", "lookup query failed: #{inspect(reason)}")
    end
  end

  # ------------------------------------------------------------------ Describe

  defp describe_place_and_targets(d, v3, for_spec, with_map, caller) do
    {places, init_needs} =
      case text(Map.get(for_spec, "column")) do
        col when col != "" ->
          case resolve_column_place(d, v3, caller, "source", "", col, true) do
            {:ok, p} -> {[p], MapSet.new()}
            {:error, _} -> {[], MapSet.new()}
          end

        "" ->
          describe_action_places(d, v3, for_spec, with_map, caller)
      end

    if places == [] do
      nil
    else
      case Enum.find_value(places, fn p -> Map.get(p.input, "lookup_source") end) do
        ls when is_binary(ls) ->
          {:lookup_source, ls}

        _ ->
          {needs, targets} =
            Enum.reduce(places, {init_needs, []}, fn p, {n_acc, t_acc} ->
              t_acc =
                case Check.referred(Map.get(p.input, "refers_to")) do
                  {"", _} -> t_acc
                  {tname, _} -> t_acc ++ [%{target: tname, by_paths: [""], all_ways: []}]
                end

              Enum.reduce(p.columns, {n_acc, t_acc}, fn cname, {n2, t2} ->
                col =
                  to_map(
                    Map.get(to_map(Map.get(Map.get(d.tables, p.table, %{}), "columns")), cname)
                  )

                ways =
                  for g <- Check.guards(d, p.table),
                      a = g.association,
                      to_id = Check.leads_to(d, p.table, g.name),
                      kp = Check.key_part(d, Map.get(a, "on"), to_id),
                      kp != nil and map_size(kp) == 1 and Map.has_key?(kp, cname) do
                    Map.put(g, :to_id, to_id)
                  end

                case Check.referred(Map.get(col, "refers_to")) do
                  {tname, _} when tname != "" ->
                    entry =
                      case ways do
                        [w] when w.to_id == tname ->
                          %{
                            target: tname,
                            by_paths: [p.path <> w.name <> "."],
                            all_ways: [
                              %{
                                column: p.path <> cname,
                                path: p.path <> w.name <> ".",
                                where: [],
                                needs: false
                              }
                            ]
                          }

                        _ ->
                          %{
                            target: tname,
                            by_paths: [""],
                            all_ways: [
                              %{column: p.path <> cname, path: "", where: [], needs: false}
                            ]
                          }
                      end

                    {n2, t2 ++ [entry]}

                  _ ->
                    n2 =
                      if length(ways) > 1 do
                        Enum.reduce(ways, n2, fn w, na ->
                          Enum.reduce(to_list(Map.get(w.association, "where")), na, fn
                            ["eq", _, ["this", this_col]], na2 ->
                              if not Map.has_key?(p.given, this_col) and
                                   Map.has_key?(p.sources, this_col) do
                                MapSet.put(na2, Map.get(p.sources, this_col))
                              else
                                na2
                              end

                            _, na2 ->
                              na2
                          end)
                        end)
                      else
                        n2
                      end

                    extra =
                      Enum.map(ways, fn w ->
                        %{
                          target: w.to_id,
                          by_paths: [p.path <> w.name <> "."],
                          all_ways: [
                            %{
                              column: p.path <> cname,
                              path: p.path <> w.name <> ".",
                              where: [],
                              needs: false
                            }
                          ]
                        }
                      end)

                    {n2, t2 ++ extra}
                end
              end)
            end)

          if targets == [], do: nil, else: {Enum.sort(MapSet.to_list(needs)), targets}
      end
    end
  end

  defp describe_action_places(d, v3, for_spec, with_map, caller) do
    act_name = text(Map.get(for_spec, "action"))
    action = to_map_or_nil(Map.get(to_map(Map.get(v3, "actions")), act_name))

    if action == nil or not may?(caller, Map.get(action, "capability")) or
         Map.get(caller, "read_only") == true do
      {[], MapSet.new()}
    else
      cases = to_list(Map.get(action, "cases"))

      if cases != [] and Map.get(for_spec, "group_input") == nil do
        needs =
          Enum.reduce(cases, MapSet.new(), fn c, acc ->
            c |> to_map() |> Map.get("when") |> to_map() |> Map.keys() |> Enum.into(acc)
          end)

        {name, further} = split_dot_once(text(Map.get(for_spec, "input")))
        base_inputs = to_map(Map.get(action, "inputs"))

        places =
          Enum.flat_map(cases, fn c_raw ->
            c = to_map(c_raw)
            merged = Map.merge(base_inputs, to_map(Map.get(c, "inputs")))

            case to_map_or_nil(Map.get(merged, name)) do
              nil ->
                []

              inp ->
                if further != "" do
                  case entry(inp, further) do
                    nil ->
                      []

                    item ->
                      [
                        %{
                          table: "source",
                          path: "",
                          columns: [],
                          input: item,
                          action: action,
                          given: %{},
                          sources: %{},
                          selected: MapSet.new()
                        }
                      ]
                  end
                else
                  {:ok, p} = build_action_input_place(action, c, inp, name, MapSet.new())
                  [p]
                end
            end
          end)

        {places, needs}
      else
        case resolve_place(d, v3, %{"for" => for_spec, "with" => with_map}, caller) do
          {:ok, p} -> {[p], MapSet.new()}
          {:error, _} -> {[], MapSet.new()}
        end
      end
    end
  end

  defp evaluate_describe_targets(d, v3, needs, targets, caller, opts) do
    {any_open?, search_any?, other_domains} =
      Enum.reduce(targets, {false, false, MapSet.new()}, fn t, {open?, s_any?, odoms} ->
        case describe_one_target(d, v3, t, caller, opts) do
          {:ok, target_search?, other_dom} ->
            next_odoms = if other_dom != nil, do: MapSet.put(odoms, other_dom), else: odoms
            {true, s_any? or target_search?, next_odoms}

          :closed ->
            {open?, s_any?, odoms}
        end
      end)

    if not any_open? do
      nil
    else
      desc = %{"search" => search_any?}
      desc = if needs != [], do: Map.put(desc, "needs", needs), else: desc

      desc =
        if MapSet.size(other_domains) == 1 and length(targets) == 1 do
          Map.put(desc, "domain", other_domains |> MapSet.to_list() |> hd())
        else
          desc
        end

      %{"lookup" => desc}
    end
  end

  defp describe_one_target(d, v3, t, caller, opts) do
    tbl = to_map_or_nil(Map.get(d.tables, t.target))
    lookup = if tbl, do: to_map_or_nil(Map.get(tbl, "lookup")), else: nil

    closed_by_filter? =
      caller
      |> Map.get("filters")
      |> Check.apart()
      |> Enum.any?(fn f ->
        case alone(d, f, t.all_ways) do
          {:ok, _} ->
            false

          :none ->
            Enum.any?(filter_fields(f), fn fld ->
              Enum.any?(t.all_ways, fn w -> w.column == fld end) or
                passes?(d, Check.way_to(fld), t.target)
            end)
        end
      end)

    if tbl == nil or lookup == nil or not may?(caller, Map.get(lookup, "capability")) or
         closed_by_filter? do
      :closed
    else
      key_col = Check.row_key_only(d, t.target)
      label_col = text(Map.get(tbl, "label_field"))
      hidden_paths = Check.str_list(Map.get(v3, "hidden_paths"))

      base_allowed? = fn col ->
        not Enum.any?(t.by_paths, fn p -> (p <> col) in hidden_paths end) and
          may?(
            caller,
            Map.get(to_map(Map.get(to_map(Map.get(tbl, "columns")), col)), "capability")
          ) and
          (not Map.has_key?(caller, "fields") or
             not Enum.any?(t.by_paths, fn p ->
               p == "" or (p <> col) not in Check.str_list(Map.get(caller, "fields"))
             end))
      end

      other_name = text(Map.get(lookup, "domain"))

      if other_name != "" do
        known = index_other_domains(d, Keyword.get(opts, :domains), Map.get(caller, "others"))
        other = Check.searched_by_domain(d, t.target, known)
        raw_other_caller = to_map_or_nil(Map.get(to_map(Map.get(caller, "others")), other_name))

        if other == nil or raw_other_caller == nil or not base_allowed?.(key_col) do
          :closed
        else
          there_caller = normalize_other_caller(raw_other_caller)
          other_source = Map.get(other.tables, "source", %{})
          other_lookup = to_map_or_nil(Map.get(other_source, "lookup"))

          if other_lookup == nil or not may?(there_caller, Map.get(other_lookup, "capability")) do
            :closed
          else
            other_label = text(Map.get(other_source, "label_field"))
            other_hidden = Check.str_list(Map.get(other.raw, "hidden_paths"))

            other_allowed? = fn col ->
              cmeta = to_map(Map.get(to_map(Map.get(other_source, "columns")), col))

              col not in other_hidden and Map.get(cmeta, "hidden") != true and
                may?(there_caller, Map.get(cmeta, "capability")) and
                (not Map.has_key?(there_caller, "fields") or
                   col in Check.str_list(Map.get(there_caller, "fields")))
            end

            if not other_allowed?.(key_col) or not other_allowed?.(other_label) do
              :closed
            else
              search_cols =
                if Map.get(other_lookup, "search") != nil,
                  do: Check.str_list(Map.get(other_lookup, "search")),
                  else: [other_label]

              {:ok, Enum.any?(search_cols, other_allowed?), other_name}
            end
          end
        end
      else
        if not base_allowed?.(key_col) or not base_allowed?.(label_col) do
          :closed
        else
          search_cols =
            if Map.get(lookup, "search") != nil,
              do: Check.str_list(Map.get(lookup, "search")),
              else: [label_col]

          {:ok, Enum.any?(search_cols, base_allowed?), nil}
        end
      end
    end
  end

  # ------------------------------------------------------------------ Helpers

  defp v3_document!(%{v3_document: doc}) when is_map(doc), do: doc

  defp v3_document!(doc) when is_map(doc) do
    if Check.version_3?(doc),
      do: doc,
      else: raise(ArgumentError, "Selecto.Domain.V3.Lookup requires a Domain v3 document")
  end

  defp build_caller(opts) do
    base = %{
      "tenant" => Keyword.get(opts, :tenant),
      "scopes" => Keyword.get(opts, :scopes, %{}),
      "capabilities" => Keyword.get(opts, :capabilities, []),
      "read_only" => Keyword.get(opts, :read_only, false)
    }

    base
    |> maybe_opt(opts, :max_rows, "max_rows")
    |> maybe_opt(opts, :fields, "fields")
    |> maybe_opt(opts, :filters, "filters")
    |> maybe_opt(opts, :others, "others")
  end

  defp maybe_opt(map, opts, key, str_key) do
    if Keyword.has_key?(opts, key), do: Map.put(map, str_key, Keyword.get(opts, key)), else: map
  end

  defp index_other_domains(self_d, domains_opt, caller_others) do
    items =
      cond do
        is_list(domains_opt) -> domains_opt
        is_map(domains_opt) -> Map.values(domains_opt)
        true -> []
      end

    items =
      if is_map(caller_others) do
        extra =
          caller_others
          |> Map.values()
          |> Enum.flat_map(fn
            entry when is_map(entry) -> [Map.get(entry, "domain"), Map.get(entry, :domain)]
            _ -> []
          end)
          |> Enum.reject(&is_nil/1)

        items ++ extra
      else
        items
      end

    known =
      Enum.reduce(items, %{}, fn item, acc ->
        raw =
          case item do
            %Selecto{domain: %{v3_document: doc}} -> doc
            %{v3_document: doc} -> doc
            doc when is_map(doc) -> doc
            _ -> nil
          end

        case raw do
          %{"name" => name} when is_binary(name) and name != "" ->
            state = raw |> Check.new_state() |> Check.read()
            Map.put(acc, name, state)

          _ ->
            acc
        end
      end)

    self_name = text(Map.get(self_d.raw, "name"))
    if self_name != "", do: Map.put(known, self_name, self_d), else: known
  end

  defp normalize_other_caller(raw) do
    base = %{
      "tenant" => Map.get(raw, "tenant"),
      "scopes" => Map.get(raw, "scopes", %{}),
      "capabilities" => Map.get(raw, "capabilities", []),
      "read_only" => Map.get(raw, "read_only", false)
    }

    Enum.reduce(["max_rows", "fields", "filters"], base, fn k, acc ->
      if Map.has_key?(raw, k), do: Map.put(acc, k, Map.get(raw, k)), else: acc
    end)
  end

  defp may?(_caller, nil), do: true
  defp may?(_caller, ""), do: true

  defp may?(caller, cap) when is_binary(cap) do
    cap in Check.str_list(Map.get(caller, "capabilities"))
  end

  defp may?(_caller, _cap), do: true

  defp column_desc(id, col, nullable?) do
    col = to_map(col)
    type = col |> Map.get("type", "string") |> to_string() |> String.downcase()

    {out_type, enc} =
      case type do
        "bigint" ->
          {"integer", "string"}

        "integer" ->
          {"integer", "json"}

        "boolean" ->
          {"boolean", "json"}

        "decimal" ->
          {"decimal", "decimal-string"}

        "float" ->
          {"decimal", "json"}

        "date" ->
          {"date", "string"}

        "time" ->
          {"time", "string"}

        t when t in ["utc_datetime", "naive_datetime", "epoch_datetime"] ->
          {"datetime", "rfc3339"}

        "uuid" ->
          {"uuid", "string"}

        "binary" ->
          {"binary", "base64"}

        "json" ->
          {"json", "json"}

        "unknown" ->
          {"unknown", "string"}

        _ ->
          {"string", "string"}
      end

    %{
      "id" => id,
      "label" => Map.get(col, "label") || id,
      "type" => out_type,
      "encoding" => enc,
      "nullable" => nullable?
    }
  end

  defp format_value(nil, _type), do: nil

  defp format_value(val, type) when type in ["integer", "bigint"] do
    cond do
      is_integer(val) ->
        if abs(val) > 9_007_199_254_740_991, do: Integer.to_string(val), else: val

      is_binary(val) and Regex.match?(~r/\A-?[0-9]+\z/, val) ->
        n = String.to_integer(val)
        if abs(n) > 9_007_199_254_740_991, do: val, else: n

      true ->
        to_string(val)
    end
  end

  defp format_value(val, "boolean") do
    case val do
      true -> true
      false -> false
      1 -> true
      0 -> false
      "true" -> true
      "false" -> false
      _ -> true
    end
  end

  defp format_value(val, _type), do: to_string(val)

  defp scalar_same?(a, b) when is_boolean(a) or is_boolean(b), do: a === b
  defp scalar_same?(nil, _), do: false
  defp scalar_same?(_, nil), do: false
  defp scalar_same?(a, b), do: to_string(a) == to_string(b)

  defp split_dot_once(str) do
    case String.split(str, ".", parts: 2) do
      [a, b] -> {a, b}
      [a] -> {a, ""}
    end
  end

  defp refuse(status, code, message, details \\ %{}) do
    {:error, %{status: status, code: code, message: message, details: details}}
  end

  defp forbidden, do: refuse(403, "operation_forbidden", "lookup is forbidden")

  defp needs_refusal(names),
    do: refuse(422, "invalid_parameter", "missing required with value", %{"needs" => names})

  defp to_map(v) when is_map(v) and not is_struct(v), do: v
  defp to_map(_), do: %{}
  defp to_map_or_nil(v) when is_map(v) and not is_struct(v), do: v
  defp to_map_or_nil(_), do: nil
  defp to_list(v) when is_list(v), do: v
  defp to_list(_), do: []
  defp text(v) when is_binary(v), do: v
  defp text(_), do: ""
  defp sorted_keys(map), do: map |> Map.keys() |> Enum.sort()
end
