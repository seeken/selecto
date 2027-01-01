defmodule Selecto.Domain.V3.Check do
  @moduledoc """
  Domain v3 validator, warning generator, cross-domain lookup checker (`beside`),
  and Explorer settings checker (`check_explorer`).

  Exact port of `selecto-protocol/internal/domainv3/check.go` and `explorer.go`.
  """

  alias Selecto.Domain.V3.Decode
  alias Selecto.Domain.V3.Derived
  alias Selecto.Domain.V3.JSONSchema
  alias Selecto.Domain.V3.Rules
  alias Selecto.Domain.V3.Types
  alias Selecto.Domain.V3.Values

  @setting ~w(insert update upsert)
  @data_rule_ops MapSet.new(~w(
    presence.required presence.non_null presence.absent
    type.is text.nonblank text.length text.pattern
    text.prefix text.suffix text.contains
    number.gt number.gte number.lt number.lte
    number.range number.integer number.multiple_of
    membership.in membership.not_in collection.count
    collection.sum collection.unique_by value.eq value.neq
    all any not path.test value.compare_path
  ))

  @type finding :: %{code: String.t(), pointer: String.t(), message: String.t()}

  @doc "Reports whether a map declares `schema_version` 3."
  @spec version_3?(term()) :: boolean()
  def version_3?(doc) when is_map(doc) and not is_struct(doc) do
    case Map.fetch(doc, "schema_version") do
      {:ok, version} -> Decode.json_number?(version) and Decode.exact_rat(version) == {3, 1}
      :error -> false
    end
  end

  def version_3?(_), do: false

  @doc """
  Checks a decoded Domain v3 map and returns all findings sorted by `{pointer, code}`.
  Returns `[]` for a valid Domain v3 document.
  """
  @spec check(map()) :: [finding()]
  def check(document) when is_map(document) and not is_struct(document) do
    d = new_state(document) |> form()
    d = if d.findings == [], do: meaning(d), else: d
    tidy(d.findings)
  end

  def check(_), do: [%{code: "invalid_domain", pointer: "", message: "domain must be an object"}]

  @doc """
  Decodes and checks a Domain v3 JSON binary or map, returning a structured
  result map with `"valid"`, `"domain"`, `"schema_version"`, `"errors"`,
  `"warnings"`, and (when valid) `"fingerprint"`.
  """
  @spec check_json(binary() | map()) :: map()
  def check_json(input) do
    case Decode.decode(input) do
      {:error, finding} ->
        %{
          "valid" => false,
          "domain" => nil,
          "schema_version" => nil,
          "errors" => [finding_wire(finding)],
          "warnings" => []
        }

      {:ok, doc} ->
        errors = check(doc)

        if errors == [] do
          warns = warnings(doc)

          %{
            "valid" => true,
            "domain" => doc["name"],
            "schema_version" => 3,
            "errors" => [],
            "warnings" => Enum.map(warns, &finding_wire/1),
            "fingerprint" => Decode.fingerprint(doc)
          }
        else
          %{
            "valid" => false,
            "domain" => if(is_binary(doc["name"]), do: doc["name"]),
            "schema_version" => if(version_3?(doc), do: 3, else: doc["schema_version"]),
            "errors" => Enum.map(errors, &finding_wire/1),
            "warnings" => []
          }
        end
    end
  end

  @doc """
  Returns warnings for an accepted Domain v3 document (`hidden_disagree`).
  """
  @spec warnings(map()) :: [finding()]
  def warnings(document) when is_map(document) do
    d = document |> new_state() |> read()
    table_ids = Enum.reject(ids(d), &Derived.derived?(d, &1))

    d =
      Enum.reduce(table_ids, d, fn open_id, acc ->
        open_table = Map.get(acc.tables, open_id, %{})
        open_src = text(Map.get(open_table, "source_table"))
        open_cols = to_map(Map.get(open_table, "columns"))

        Enum.reduce(table_ids, acc, fn closed_id, acc2 ->
          closed_table = Map.get(acc2.tables, closed_id, %{})
          closed_src = text(Map.get(closed_table, "source_table"))

          if not same_table?(open_src, closed_src) do
            acc2
          else
            closed_cols = to_map(Map.get(closed_table, "columns"))

            open_cols
            |> sorted_keys()
            |> Enum.reduce(acc2, fn col_name, acc3 ->
              kept_open = unread?(Map.get(open_cols, col_name))
              kept_closed = unread?(Map.get(closed_cols, col_name))

              if stored?(acc3, open_id, col_name) and stored?(acc3, closed_id, col_name) and
                   not kept_open and kept_closed do
                add(
                  acc3,
                  "hidden_disagree",
                  table_pointer(open_id) <> "/columns/" <> col_name,
                  "#{closed_id} describes the same table and shows nobody #{col_name}, and this entry shows it"
                )
              else
                acc3
              end
            end)
          end
        end)
      end)

    d =
      Enum.reduce(ids(d), d, fn id, acc ->
        cols = to_map(Map.get(Map.get(acc.tables, id, %{}), "columns"))

        cols
        |> sorted_keys()
        |> Enum.reduce(acc, fn name, acc2 ->
          computed = to_map(Map.get(to_map(Map.get(cols, name)), "computed"))

          overlapping(
            acc2,
            to_list(Map.get(computed, "buckets")),
            table_pointer(id) <> "/columns/" <> Decode.escape_pointer(name) <> "/computed/buckets"
          )
        end)
      end)

    actions = to_map(Map.get(d.raw, "actions"))

    d =
      actions
      |> sorted_keys()
      |> Enum.reduce(d, fn name, acc ->
        unseen(
          acc,
          to_map(Map.get(actions, name)),
          "/actions/" <> Decode.escape_pointer(name) <> "/confirmation/show"
        )
      end)

    tidy(d.findings)
  end

  defp unseen(d, action, at) do
    confirmation = to_map(Map.get(action, "confirmation"))
    show = str_list(Map.get(confirmation, "show"))

    if Map.get(confirmation, "required") != true or show == [] do
      d
    else
      src_cols = to_map(Map.get(Map.get(d.tables, "source", %{}), "columns"))
      parts = [action | to_list(Map.get(action, "cases"))]

      missing =
        Enum.reduce(parts, [], fn value, acc ->
          part = to_map(value)

          Enum.reduce(~w(insert update upsert), acc, fn word, acc2 ->
            part
            |> Map.get(word)
            |> to_map()
            |> sorted_keys()
            |> Enum.reduce(acc2, fn name, acc3 ->
              col = to_map(Map.get(src_cols, name))

              if stored?(d, "source", name) and not unread?(col) and
                   Map.get(col, "selectable") != false and name not in show and
                   name not in acc3 do
                acc3 ++ [name]
              else
                acc3
              end
            end)
          end)
        end)

      if missing != [] do
        add(
          d,
          "change_not_shown",
          at,
          "the action sets #{Enum.join(missing, ", ")} too, and whoever confirms it is not told"
        )
      else
        d
      end
    end
  end

  defp overlapping(d, buckets, at) do
    buckets
    |> Enum.with_index()
    |> Enum.reduce(d, fn {value, i}, acc ->
      one = to_map(value)

      case Enum.find(Enum.take(buckets, i), fn prev ->
             first = to_map(prev)

             apart? =
               (Map.get(first, "max") != nil and Map.get(one, "min") != nil and
                  not Values.less?(Map.get(one, "min"), Map.get(first, "max"))) or
                 (Map.get(one, "max") != nil and Map.get(first, "min") != nil and
                    not Values.less?(Map.get(first, "min"), Map.get(one, "max")))

             not apart?
           end) do
        nil ->
          acc

        prev ->
          first = to_map(prev)

          add(
            acc,
            "buckets_overlap",
            "#{at}/#{i}",
            "#{Map.get(first, "label")} comes before #{Map.get(one, "label")} and gets the values that both hold"
          )
      end
    end)
  end

  @doc """
  Checks `lookup.domain` references of `document` against other registered domains `others`.
  Returns warnings sorted by `{pointer, code}`.
  """
  @spec beside(map(), [map()]) :: [finding()]
  def beside(document, others) when is_map(document) and is_list(others) do
    d = document |> new_state() |> read()

    known =
      Enum.reduce(others, %{}, fn other, acc ->
        one = other |> new_state() |> read()
        Map.put(acc, text(Map.get(other, "name")), one)
      end)
      |> Map.put(text(Map.get(document, "name")), d)

    d =
      Enum.reduce(ids(d), d, fn id, acc ->
        searched_by(acc, id, known)
      end)

    tidy(d.findings)
  end

  @doc false
  def searched_by_domain(d, id, known) do
    before_count = length(d.findings)
    after_d = searched_by(d, id, known)

    if length(after_d.findings) > before_count do
      nil
    else
      name = text(Map.get(to_map(Map.get(Map.get(d.tables, id, %{}), "lookup")), "domain"))
      Map.get(known, name)
    end
  end

  defp searched_by(d, id, known) do
    table = Map.get(d.tables, id, %{})
    name = text(Map.get(to_map(Map.get(table, "lookup")), "domain"))

    if name == "" do
      d
    else
      at = table_pointer(id) <> "/lookup/domain"

      case Map.get(known, name) do
        nil ->
          add(
            d,
            "lookup_domain_not_found",
            at,
            "no domain #{name} is registered, so #{id} offers nothing until it is"
          )

        other ->
          source = Map.get(other.tables, "source", %{})

          d =
            Enum.reduce(["source_table", "rows"], d, fn key, acc ->
              if not Decode.json_equal?(Map.get(table, key), Map.get(source, key)) do
                add(
                  acc,
                  "lookup_domain_differs",
                  at,
                  "#{name} says #{brief(Map.get(source, key))} in #{key}, and this table #{brief(Map.get(table, key))}"
                )
              else
                acc
              end
            end)

          key = table |> Map.get("primary_key") |> str_list() |> Enum.sort()
          theirs = source |> Map.get("primary_key") |> str_list() |> Enum.sort()

          d =
            cond do
              key != theirs ->
                add(d, "lookup_domain_differs", at, "#{name} has another primary key")

              (one = row_key_only(d, id)) != "" and
                  Types.key_kind(column_type(d, id, one)) !=
                    Types.key_kind(column_type(other, "source", one)) ->
                add(d, "lookup_domain_differs", at, "#{name} gives the key #{one} another type")

              true ->
                d
            end

          d =
            if Map.get(other.raw, "tenants") == "all" do
              add(d, "lookup_domain_differs", at, "#{name} is a report over all tenants")
            else
              d
            end

          lookup = Map.get(source, "lookup")

          if not is_map(lookup) or Map.get(lookup, "domain") != nil do
            add(
              d,
              "lookup_domain_without_lookup",
              at,
              "the starting table of #{name} does not say itself how it is searched"
            )
          else
            d
          end
      end
    end
  end

  @doc """
  Checks Explorer settings in `document["annotations"]["explorer"]`.
  Expects a domain that `check/1` accepts.
  """
  @spec check_explorer(map()) :: [finding()]
  def check_explorer(document) when is_map(document) do
    annotations = to_map(Map.get(document, "annotations"))

    if not Map.has_key?(annotations, "explorer") do
      []
    else
      settings = Map.get(annotations, "explorer")

      case JSONSchema.validate("explorer-settings.v1.schema.json", settings) do
        {:error, err} ->
          [
            %{
              code: err.code,
              pointer: "/annotations/explorer" <> err.pointer,
              message: err.message
            }
          ]

        :ok ->
          document
          |> new_state()
          |> read()
          |> check_explorer_settings(to_map(settings))
          |> Map.get(:findings)
          |> tidy()
      end
    end
  end

  defp check_explorer_settings(d, settings) do
    root = "/annotations/explorer"
    updates? = Map.get(to_map(Map.get(d.raw, "writes")), "update") != nil
    editors = to_map(Map.get(settings, "editors"))

    d =
      editors
      |> sorted_keys()
      |> Enum.reduce(d, fn id, acc ->
        editor = to_map(Map.get(editors, id))
        at = root <> "/editors/" <> Decode.escape_pointer(id)

        acc =
          editor
          |> Map.get("fields")
          |> to_list()
          |> Enum.with_index()
          |> Enum.reduce(acc, fn {val, i}, a ->
            f_at = "#{at}/fields/#{i}"
            field_obj = if is_map(val), do: val, else: nil
            path = if field_obj, do: text(Map.get(field_obj, "field")), else: text(val)
            readonly? = field_obj != nil and Map.get(field_obj, "readonly") == true
            col = resolve(a, "source", path)

            if col != nil and Map.get(col, "write_only") == true and not readonly? and updates? and
                 permits?(a, "update", path) do
              a
            else
              {a, ok?} = shown(a, path, f_at, "select")

              if ok? and not readonly? and not (updates? and permits?(a, "update", path)) do
                add(
                  a,
                  "editor_field_not_writable",
                  f_at,
                  "an update may not set #{path}; say readonly"
                )
              else
                a
              end
            end
          end)

        acc =
          editor
          |> Map.get("collections")
          |> to_list()
          |> Enum.with_index()
          |> Enum.reduce(acc, fn {val, i}, a ->
            c_at = "#{at}/collections/#{i}"
            collection = to_map(val)

            a =
              collection
              |> Map.get("fields")
              |> to_list()
              |> Enum.with_index()
              |> Enum.reduce(a, fn {fv, j}, a2 ->
                path = if is_map(fv), do: text(Map.get(fv, "field")), else: text(fv)
                {a2, _} = shown(a2, path, "#{c_at}/fields/#{j}", "select")
                a2
              end)

            collection
            |> Map.get("order_by")
            |> to_list()
            |> Enum.with_index()
            |> Enum.reduce(a, fn {ov, j}, a2 ->
              o_at = "#{c_at}/order_by/#{j}"
              first = ov |> to_list() |> Enum.at(0)

              if is_list(first) do
                call(a2, "source", first, "order", o_at, o_at <> "/2", fn a3, f, fp ->
                  {a3, _} = shown(a3, f, fp, "select")
                  a3
                end)
              else
                {a2, _} = shown(a2, text(first), o_at, "order")
                a2
              end
            end)
          end)

        editor
        |> Map.get("actions")
        |> str_list()
        |> Enum.with_index()
        |> Enum.reduce(acc, fn {action_name, i}, a ->
          check_known(
            a,
            to_map(Map.get(a.raw, "actions")),
            action_name,
            "action_not_found",
            "#{at}/actions/#{i}"
          )
        end)
      end)

    detail_actions = to_map(Map.get(settings, "detail_actions"))

    d =
      detail_actions
      |> sorted_keys()
      |> Enum.reduce(d, fn id, acc ->
        action = to_map(Map.get(detail_actions, id))
        at = root <> "/detail_actions/" <> Decode.escape_pointer(id)

        acc =
          action
          |> Map.get("required_fields")
          |> str_list()
          |> Enum.with_index()
          |> Enum.reduce(acc, fn {path, i}, a ->
            {a, _} = shown(a, path, "#{at}/required_fields/#{i}", "select")
            a
          end)

        payload = to_map(Map.get(action, "payload"))

        acc =
          case text(Map.get(payload, "target_field")) do
            "" ->
              acc

            path ->
              {acc, _} = shown(acc, path, at <> "/payload/target_field", "select")
              acc
          end

        acc =
          check_known(
            acc,
            editors,
            text(Map.get(payload, "editor")),
            "editor_not_found",
            at <> "/payload/editor"
          )

        check_known(
          acc,
          to_map(Map.get(acc.raw, "capabilities")),
          text(Map.get(action, "capability")),
          "capability_not_found",
          at <> "/capability"
        )
      end)

    components = to_map(Map.get(settings, "components"))

    d =
      components
      |> Map.get("filter_picker_hidden_paths")
      |> str_list()
      |> Enum.with_index()
      |> Enum.reduce(d, fn {path, i}, acc ->
        if resolve(acc, "source", path) == nil and reach(acc, "source", path) == "" do
          add(
            acc,
            "query_field_not_found",
            "#{root}/components/filter_picker_hidden_paths/#{i}",
            "#{path} names no field and no association"
          )
        else
          acc
        end
      end)

    d =
      components
      |> Map.get("picker_visible_id_paths")
      |> str_list()
      |> Enum.with_index()
      |> Enum.reduce(d, fn {path, i}, acc ->
        {acc, _} = shown(acc, path, "#{root}/components/picker_visible_id_paths/#{i}", "filter")
        acc
      end)

    choices = to_map(Map.get(components, "filter_choices"))

    d =
      choices
      |> sorted_keys()
      |> Enum.reduce(d, fn path, acc ->
        entry = to_map(Map.get(choices, path))
        c_at = root <> "/components/filter_choices/" <> Decode.escape_pointer(path)

        acc =
          if Map.get(entry, "conditional") == nil or resolve(acc, "source", path) != nil do
            {acc, _} = shown(acc, path, c_at, "filter")
            acc
          else
            acc
          end

        conditional = to_map(Map.get(entry, "conditional"))

        Enum.reduce(["when_field", "present_field", "absent_field"], acc, fn key, a ->
          case text(Map.get(conditional, key)) do
            "" ->
              a

            field ->
              {a, _} = shown(a, field, c_at <> "/conditional/" <> key, "filter")
              a
          end
        end)
      end)

    each_explorer_value(d, settings, fn acc, kind, value, at ->
      case Values.written(kind, value) do
        {:ok, _} -> acc
        {:error, wrong} -> add(acc, "value_form", at, wrong)
      end
    end)
  end

  defp check_known(d, section, name, code, at) do
    if name != "" and Map.get(section, name) == nil do
      add(d, code, at, "there is no entry #{name}")
    else
      d
    end
  end

  defp each_explorer_value(d, settings, visit) do
    root = "/annotations/explorer"

    visit_choices = fn acc, holder, path, at ->
      col = resolve(acc, "source", path)

      col =
        if col == nil and is_map(Map.get(holder, "conditional")) do
          resolve(acc, "source", text(Map.get(holder["conditional"], "present_field")))
        else
          col
        end

      kind = text(Map.get(col || %{}, "type"))

      holder
      |> Map.get("choices")
      |> to_list()
      |> Enum.with_index()
      |> Enum.reduce(acc, fn {choice, i}, a ->
        if is_map(choice) and Map.get(choice, "value") != nil do
          visit.(a, kind, Map.get(choice, "value"), "#{at}/choices/#{i}/value")
        else
          a
        end
      end)
    end

    filters = to_map(Map.get(to_map(Map.get(settings, "components")), "filter_choices"))

    d =
      filters
      |> sorted_keys()
      |> Enum.reduce(d, fn path, acc ->
        visit_choices.(
          acc,
          to_map(Map.get(filters, path)),
          path,
          root <> "/components/filter_choices/" <> Decode.escape_pointer(path)
        )
      end)

    editors = to_map(Map.get(settings, "editors"))

    editors
    |> sorted_keys()
    |> Enum.reduce(d, fn id, acc ->
      editors
      |> Map.get(id)
      |> to_map()
      |> Map.get("fields")
      |> to_list()
      |> Enum.with_index()
      |> Enum.reduce(acc, fn {val, i}, a ->
        if is_map(val) do
          visit_choices.(
            a,
            val,
            text(Map.get(val, "field")),
            "#{root}/editors/#{Decode.escape_pointer(id)}/fields/#{i}"
          )
        else
          a
        end
      end)
    end)
  end

  # ------------------------------------------------------------------ State & Table Indexing

  @doc false
  def new_state(document),
    do: %{raw: document, findings: [], tables: %{}, further: %{}, normalized: %{}}

  @doc false
  def add(d, code, pointer, message) do
    finding = %{code: code, pointer: pointer, message: message}

    if Enum.member?(d.findings, finding) do
      d
    else
      %{d | findings: [finding | d.findings]}
    end
  end

  @doc false
  def tidy(findings) do
    findings
    |> Enum.sort_by(fn f -> {f.pointer, f.code} end)
    |> Enum.uniq_by(fn f -> {f.pointer, f.code} end)
  end

  @doc false
  def read(d) do
    d = %{d | tables: %{}, further: %{}, normalized: %{}}
    d = enter(d, "source", to_map_or_nil(Map.get(d.raw, "source")))

    d =
      d.raw
      |> Map.get("schemas")
      |> to_map()
      |> sorted_keys()
      |> Enum.reduce(d, fn id, acc ->
        if id != "source" do
          enter(acc, id, to_map_or_nil(Map.get(acc.raw["schemas"], id)))
        else
          acc
        end
      end)

    lead(d)
  end

  defp enter(d, id, nil), do: %{d | tables: Map.put(d.tables, id, nil)}

  defp enter(d, id, table) when is_map(table) do
    if Map.get(table, "associations") != nil do
      {d, new_assocs} = enter_associations(d, id, Map.get(table, "associations"))
      table = Map.put(table, "associations", new_assocs)
      %{d | tables: Map.put(d.tables, id, table)}
    else
      %{d | tables: Map.put(d.tables, id, table)}
    end
  end

  defp enter_associations(d, at, assocs) when is_map(assocs) and not is_struct(assocs) do
    assocs
    |> sorted_keys()
    |> Enum.reduce({d, %{}}, fn name, {acc, out} ->
      assoc_at = at <> "/associations/" <> name

      case Map.get(assocs, name) do
        a when is_map(a) and not is_struct(a) ->
          {acc, a} =
            if Map.get(a, "associations") != nil do
              {acc, nested} = enter_associations(acc, assoc_at, Map.get(a, "associations"))
              {acc, Map.put(a, "associations", nested)}
            else
              {acc, a}
            end

          {acc, a} =
            case Map.get(a, "to") do
              inside when is_map(inside) and not is_struct(inside) ->
                to_id = assoc_at <> "/to"
                acc = enter(acc, to_id, inside)
                {acc, Map.put(a, "to", to_id)}

              _ ->
                {acc, a}
            end

          {acc, Map.put(out, name, a)}

        other ->
          {acc, Map.put(out, name, other)}
      end
    end)
  end

  defp enter_associations(d, _at, other), do: {d, other}

  defp lead(d) do
    d = %{d | further: %{}}

    d.tables
    |> sorted_keys()
    |> Enum.reduce(d, fn id, acc -> lead_visit(acc, id) end)
  end

  defp lead_visit(d, id) do
    st = standing(d, id)

    st
    |> sorted_keys()
    |> Enum.reduce(d, fn name, acc ->
      a = to_map(Map.get(st, name))
      own = to_map_or_nil(Map.get(a, "associations"))
      to = text(Map.get(a, "to"))

      if own == nil or Map.get(acc.tables, to) == nil do
        acc
      else
        target_table = Map.get(acc.tables, to)
        whole = Map.merge(to_map(Map.get(target_table, "associations")), own)
        merged_table = Map.put(target_table, "associations", whole)
        next_id = id <> "/associations/" <> name

        acc = %{
          acc
          | tables: Map.put(acc.tables, next_id, merged_table),
            further: Map.put(acc.further, next_id, %{schema: to, own: own})
        }

        lead_visit(acc, next_id)
      end
    end)
  end

  @doc false
  def ids(d) do
    d.tables
    |> sorted_keys()
    |> Enum.reject(&Map.has_key?(d.further, &1))
  end

  @doc false
  def schema(d, id) do
    case Map.get(d.further, id) do
      %{schema: s} -> s
      nil -> id
    end
  end

  @doc false
  def standing(d, id) do
    case Map.get(d.further, id) do
      %{own: own} -> own
      nil -> to_map(Map.get(Map.get(d.tables, id, %{}) || %{}, "associations"))
    end
  end

  @doc false
  def place(d, id, name) do
    holder = if Map.get(standing(d, id), name) == nil, do: schema(d, id), else: id
    holder <> "/associations/" <> name
  end

  @doc false
  def leads_to(d, id, assoc) do
    table = Map.get(d.tables, id) || %{}
    to = text(Map.get(to_map(Map.get(to_map(Map.get(table, "associations")), assoc)), "to"))

    if Map.get(d.tables, to) == nil do
      ""
    else
      p = place(d, id, assoc)
      if Map.has_key?(d.further, p), do: p, else: to
    end
  end

  # ------------------------------------------------------------------ Form & Meaning

  defp form(d) do
    if not version_3?(d.raw) do
      add(d, "invalid_schema_version", "/schema_version", "schema_version must be 3")
    else
      d = read(d)

      d =
        Enum.reduce(ids(d), d, fn id, acc ->
          table = Map.get(acc.tables, id)

          if is_map(table) and map_size(table) > 0 and not Map.has_key?(table, "rows") and
               not Derived.derived?(acc, id) do
            add(
              acc,
              "rows_undeclared",
              table_pointer(id) <> "/rows",
              "#{id} does not say whose rows it holds: a tenant's, shared, or owned"
            )
          else
            acc
          end
        end)

      if d.findings != [] do
        d
      else
        case JSONSchema.validate("domain.v3.schema.json", d.raw) do
          :ok -> d
          {:error, err} -> add(d, err.code, err.pointer, err.message)
        end
      end
    end
  end

  defp meaning(d) do
    d = check_tenants(d)

    d =
      Enum.reduce(ids(d), d, fn id, acc ->
        acc = check_table(acc, id)
        acc = check_columns(acc, id)

        acc.tables
        |> Map.get(id, %{})
        |> Map.get("associations")
        |> to_map()
        |> sorted_keys()
        |> Enum.reduce(acc, fn name, a -> check_association(a, id, name) end)
      end)

    d =
      d.further
      |> sorted_keys()
      |> Enum.reduce(d, fn id, acc -> check_leads_on(acc, id) end)

    d
    |> check_paths()
    |> check_writes()
    |> check_actions()
    |> check_functions()
    |> check_library()
    |> Derived.derived_tables()
    |> Derived.circles()
    |> Derived.limits_on_themselves()
    |> check_references()
    |> Values.fixed_values()
    |> check_doubles()
  end

  defp check_doubles(d) do
    d.raw
    |> sorted_keys()
    |> Enum.reduce(d, fn key, acc ->
      if key == "annotations" do
        acc
      else
        doubles(acc, Map.get(acc.raw, key), "/" <> Decode.escape_pointer(key))
      end
    end)
  end

  defp doubles(d, value, at) when is_map(value) and not is_struct(value) do
    value
    |> sorted_keys()
    |> Enum.reduce(d, fn key, acc ->
      doubles(acc, Map.get(value, key), at <> "/" <> Decode.escape_pointer(key))
    end)
  end

  defp doubles(d, value, at) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.reduce(d, fn {one, i}, acc ->
      doubles(acc, one, "#{at}/#{i}")
    end)
  end

  defp doubles(d, value, at) do
    if Decode.json_number?(value) and not Decode.exact_double?(value) do
      if Enum.any?(d.findings, fn one -> one.pointer == at end) do
        d
      else
        add(
          d,
          "invalid_domain",
          at,
          "#{Decode.number_raw(value)} is not exactly a double, and the fingerprint would hold another number; write it as a text"
        )
      end
    else
      d
    end
  end

  # ------------------------------------------------------------------ Whose rows

  @doc false
  def scopes(d, id), do: to_map(Derived.rows_of(d, id))

  @doc false
  def shared?(d, id), do: Derived.rows_of(d, id) == "shared"

  @doc false
  def owned_rows?(d, id), do: Derived.rows_of(d, id) == "owned"

  defp check_tenants(state) do
    {d, _seen} =
      Enum.reduce(ids(state), {state, []}, fn id, {d, seen} ->
        if Derived.derived?(d, id) do
          {d, seen}
        else
          at = table_pointer(id) <> "/rows"
          sc = scopes(d, id)

          d =
            if map_size(sc) > 0 and Map.get(sc, "tenant") == nil do
              add(
                d,
                "scope_without_tenant",
                at,
                "#{id} names a scope and not the tenant, so equal values of two tenants would meet"
              )
            else
              d
            end

          d =
            sc
            |> sorted_keys()
            |> Enum.reduce(d, fn scope, acc ->
              col = text(Map.get(sc, scope))

              acc =
                if column_type(acc, id, col) == "unknown" do
                  add(
                    acc,
                    "unknown_type_compared",
                    at <> "/" <> scope,
                    "nothing says how a scope of type unknown compares"
                  )
                else
                  acc
                end

              if not stored?(acc, id, col) do
                add(
                  acc,
                  "rows_column_not_found",
                  at <> "/" <> scope,
                  "#{id} has no stored column #{col}"
                )
              else
                acc
              end
            end)

          src = text(Map.get(Map.get(d.tables, id, %{}), "source_table"))
          my_rows = Map.get(Map.get(d.tables, id, %{}), "rows")

          d =
            case Enum.find(seen, fn other ->
                   other_src = text(Map.get(Map.get(d.tables, other, %{}), "source_table"))
                   other_rows = Map.get(Map.get(d.tables, other, %{}), "rows")
                   same_table?(src, other_src) and not Decode.json_equal?(my_rows, other_rows)
                 end) do
              nil ->
                d

              other ->
                add(
                  d,
                  "rows_disagree",
                  at,
                  "#{other} and #{id} describe one table and disagree about whose rows it holds"
                )
            end

          {d, seen ++ [id]}
        end
      end)

    d = d |> check_owners() |> check_own_circle()

    d =
      if owned_rows?(d, "source") do
        add(
          d,
          "owned_rows_without_owner",
          "/source/rows",
          "nothing stands above the starting table, so nothing owns its rows"
        )
      else
        d
      end

    if Map.get(d.raw, "tenants") == "all" do
      d =
        if map_size(scopes(d, "source")) == 0 do
          add(
            d,
            "tenants_all_without_tenant",
            "/tenants",
            "a domain over all tenants starts on a table that says which column holds the tenant"
          )
        else
          d
        end

      if Map.get(d.raw, "writes") != nil do
        add(
          d,
          "tenants_all_writes",
          "/writes",
          "a domain over all tenants is only read; write through the tenant's own domain"
        )
      else
        d
      end
    else
      d
    end
  end

  defp check_owners(state) do
    {d, _seen} =
      Enum.reduce(ids(state), {state, []}, fn parent, {d, seen} ->
        assocs = to_map(Map.get(Map.get(d.tables, parent, %{}), "associations"))

        assocs
        |> sorted_keys()
        |> Enum.reduce({d, seen}, fn name, {acc, acc_seen} ->
          a = to_map(Map.get(assocs, name))
          to = leads_to(acc, parent, name)

          if Map.get(a, "owned") != true or not owned_rows?(acc, to) or
               Derived.derived?(acc, parent) do
            {acc, acc_seen}
          else
            {held, on} = Derived.traced(acc, to, to_map(Map.get(a, "on")))
            held_tbl = Map.get(acc.tables, held, %{})
            parent_src = text(Map.get(Map.get(acc.tables, parent, %{}), "source_table"))
            one = %{table: text(Map.get(held_tbl, "source_table")), parent: parent_src, on: on}

            if Map.get(held_tbl, "entries") != nil do
              from_id = Derived.from(acc, held)
              from_src = text(Map.get(Map.get(acc.tables, from_id, %{}), "source_table"))
              same? = same_table?(one.parent, from_src) and Enum.all?(on, fn {l, r} -> l == r end)

              acc =
                if not same? do
                  add(
                    acc,
                    "owners_disagree",
                    table_pointer(parent) <> "/associations/" <> name <> "/owned",
                    "the entries of an array belong to the row of #{from_id} that has it"
                  )
                else
                  acc
                end

              {acc, acc_seen}
            else
              acc =
                if Enum.any?(acc_seen, fn other ->
                     same_table?(one.table, other.table) and
                       (not same_table?(one.parent, other.parent) or
                          not Decode.json_equal?(one.on, other.on))
                   end) do
                  add(
                    acc,
                    "owners_disagree",
                    table_pointer(parent) <> "/associations/" <> name <> "/owned",
                    "the rows of #{to} have another owner already"
                  )
                else
                  acc
                end

              {acc, acc_seen ++ [one]}
            end
          end
        end)
      end)

    d
  end

  defp check_own_circle(d) do
    edges =
      for id <- ids(d),
          assocs = to_map(Map.get(Map.get(d.tables, id, %{}), "associations")),
          name <- sorted_keys(assocs),
          a = to_map(Map.get(assocs, name)),
          to = leads_to(d, id, name),
          Map.get(a, "owned") == true,
          to != "",
          not Derived.derived?(d, id),
          not Derived.derived?(d, to),
          map_values(to_map(Map.get(a, "on"))) == whole_key(d, to, id) do
        %{
          from: text(Map.get(Map.get(d.tables, id, %{}), "source_table")),
          to: text(Map.get(Map.get(d.tables, to, %{}), "source_table")),
          at: table_pointer(id) <> "/associations/" <> name <> "/owned"
        }
      end

    Enum.reduce(edges, d, fn one, acc ->
      if reaches_table?(edges, one.to, one.from) do
        add(
          acc,
          "ownership_contradiction",
          one.at,
          "the rows of #{one.from} would own themselves in a circle, and none could be stored first"
        )
      else
        acc
      end
    end)
  end

  defp reaches_table?(edges, start, target) do
    do_reaches_table?(edges, [start], [start], target)
  end

  defp do_reaches_table?(_edges, [], _reached, _target), do: false

  defp do_reaches_table?(edges, [cur | rest], reached, target) do
    if same_table?(cur, target) do
      true
    else
      nexts =
        edges
        |> Enum.filter(fn e -> same_table?(e.from, cur) and e.to not in reached end)
        |> Enum.map(& &1.to)

      do_reaches_table?(edges, rest ++ nexts, reached ++ nexts, target)
    end
  end

  @doc false
  def same_table?(left, right) do
    l = String.downcase(left)
    r = String.downcase(right)
    l == r or String.ends_with?(l, "." <> r) or String.ends_with?(r, "." <> l)
  end

  defp check_step(d, from, to, at) do
    cond do
      shared?(d, from) and map_size(scopes(d, to)) > 0 ->
        {add(d, "shared_to_tenant", at, "#{from} is shared and #{to} holds rows of tenants"),
         false}

      Map.get(d.raw, "tenants") == "all" and owned_rows?(d, from) and map_size(scopes(d, to)) > 0 ->
        {add(
           d,
           "tenants_all_unpaired",
           at,
           "#{from} has no tenant column, so over all tenants nothing pairs it with #{to}"
         ), false}

      true ->
        {d, true}
    end
  end

  # ------------------------------------------------------------------ Tables & Columns

  defp check_table(d, id) do
    table = Map.get(d.tables, id, %{})
    at = table_pointer(id)

    d =
      table
      |> Map.get("primary_key")
      |> str_list()
      |> Enum.reduce(d, fn col, acc ->
        if not stored?(acc, id, col) do
          add(
            acc,
            "primary_key_not_found",
            at <> "/primary_key",
            "#{id} has no stored column #{col}"
          )
        else
          acc
        end
      end)

    cols = to_map(Map.get(table, "columns"))

    d =
      if Map.has_key?(table, "field_order") do
        names = str_list(Map.get(table, "field_order"))

        if length(names) != map_size(cols) or
             Enum.any?(names, fn n -> Map.get(cols, n) == nil end) do
          add(
            d,
            "invalid_field_order",
            at <> "/field_order",
            "field_order names every column once"
          )
        else
          d
        end
      else
        d
      end

    d =
      if Map.get(table, "row_revision") != nil and Map.get(cols, "row_revision") != nil do
        add(
          d,
          "invalid_domain",
          at <> "/columns/row_revision",
          "requests have the revision of a row under this name"
        )
      else
        d
      end

    d =
      table
      |> Map.get("row_revision")
      |> to_map()
      |> Map.get("columns")
      |> str_list()
      |> Enum.reduce(d, fn col, acc ->
        cond do
          not stored?(acc, id, col) ->
            add(
              acc,
              "write_field_not_found",
              at <> "/row_revision/columns",
              "#{id} has no stored column #{col}"
            )

          Map.get(to_map(Map.get(cols, col)), "write_only") == true ->
            add(
              acc,
              "hidden_field_used",
              at <> "/row_revision/columns",
              "a caller has to send #{col}, and nobody gets it back"
            )

          true ->
            acc
        end
      end)

    uk = to_map(Map.get(table, "unique_keys"))

    d =
      uk
      |> sorted_keys()
      |> Enum.reduce(d, fn key, acc ->
        uk
        |> Map.get(key)
        |> str_list()
        |> Enum.reduce(acc, fn col, a ->
          if not stored?(a, id, col) do
            add(
              a,
              "write_field_not_found",
              at <> "/unique_keys/" <> key,
              "#{id} has no stored column #{col}"
            )
          else
            a
          end
        end)
      end)

    d = Rules.check_table_rules(d, id)

    label = text(Map.get(table, "label_field"))

    d =
      if unread?(Map.get(cols, label)) do
        add(d, "hidden_field_used", at <> "/label_field", "nobody reads #{label}")
      else
        d
      end

    d =
      if Map.has_key?(table, "label_field") and Map.get(cols, label) == nil do
        add(
          d,
          "query_field_not_found",
          at <> "/label_field",
          "#{id} has no column #{Map.get(table, "label_field")}"
        )
      else
        d
      end

    d = check_lookup(d, id, table, at <> "/lookup")

    assocs = to_map(Map.get(table, "associations"))

    cols
    |> sorted_keys()
    |> Enum.reduce(d, fn name, acc ->
      if Map.get(cols, name) != nil and Map.get(assocs, name) != nil do
        add(
          acc,
          "name_used_twice",
          at <> "/associations/" <> name,
          "#{name} is a column and an association"
        )
      else
        acc
      end
    end)
  end

  defp own_filter(d, id, filter, at, code) do
    field_cb = fn acc, field ->
      col = Map.get(to_map(Map.get(Map.get(acc.tables, id, %{}), "columns")), field)

      cond do
        col == nil ->
          add(acc, code, at, "#{field} is no column of #{id}")

        Map.get(col, "computed") != nil and not computed_here?(acc, id, col) ->
          add(acc, code, at, "#{field} is not stored in #{id}")

        true ->
          acc
      end
    end

    d = Types.fits(d, id, "", filter, at)

    walk_filter(
      filter,
      d,
      field_cb,
      fn acc, kind, name ->
        if kind == "field" do
          field_cb.(acc, name)
        else
          add(acc, code, at, "#{kind} #{name} is no fixed value")
        end
      end,
      fn acc, _path, _inner -> add(acc, code, at, "exists asks about another table") end
    )
  end

  defp condition(d, filter, at) do
    code = "invalid_action_precondition"

    field_cb = fn acc, field ->
      if not stored?(acc, "source", field) do
        add(
          acc,
          code,
          at,
          "#{field} is no stored column of the row. exists asks about other rows"
        )
      else
        acc
      end
    end

    d = Types.fits(d, "source", "", filter, at)

    walk_filter(
      filter,
      d,
      field_cb,
      fn acc, kind, name ->
        cond do
          kind == "field" ->
            field_cb.(acc, name)

          kind != "context" ->
            add(acc, code, at, "#{kind} #{name} is no value that an action knows")

          true ->
            acc
        end
      end,
      fn acc, path, inner ->
        acc
        |> exists_check("source", path, inner, at)
        |> check_filter_values(inner, at, %{}, true)
      end
    )
  end

  defp computed_here?(d, id, column) do
    {here?, _seen} = only_here(d, id, column, MapSet.new([], & &1))
    here?
  end

  defp only_here(d, id, column, seen) do
    computed = to_map(Map.get(column, "computed"))
    init_here = Map.get(computed, "kind") != "association_aggregate"

    walk_computed(
      computed,
      {init_here, seen},
      fn {here?, s}, field ->
        next = Map.get(to_map(Map.get(Map.get(d.tables, id, %{}), "columns")), field)

        cond do
          next == nil ->
            {false, s}

          Map.get(next, "computed") != nil and not MapSet.member?(s, field) ->
            {sub?, s2} = only_here(d, id, next, MapSet.put(s, field))
            {here? and sub?, s2}

          true ->
            {here?, s}
        end
      end,
      fn {_here?, s}, _, _ -> {false, s} end
    )
  end

  @doc false
  def stored?(d, id, name) do
    col = Map.get(to_map(Map.get(Map.get(d.tables, id, %{}), "columns")), name)
    col != nil and Map.get(col, "computed") == nil
  end

  @doc false
  def whole_key(d, to, from) do
    to_scopes = scopes(d, to)
    from_scopes = scopes(d, from)

    d.tables
    |> Map.get(to, %{})
    |> Map.get("primary_key")
    |> str_list()
    |> Enum.reject(fn col ->
      Enum.any?(to_scopes, fn {scope, name} ->
        name == col and Map.get(from_scopes, scope) != nil
      end)
    end)
    |> Enum.sort()
  end

  @doc false
  def row_key(d, id), do: whole_key(d, id, id)

  @doc false
  def key_part(d, on, to) do
    to_scope_vals = map_values(scopes(d, to))

    part =
      Enum.reduce(to_map(on), %{}, fn {here, there}, acc ->
        if text(there) not in to_scope_vals do
          Map.put(acc, here, there)
        else
          acc
        end
      end)

    if map_size(part) == 0 or map_values(part) != row_key(d, to) do
      nil
    else
      part
    end
  end

  @doc false
  def row_key_only(d, id) do
    case row_key(d, id) do
      [one] -> one
      _ -> ""
    end
  end

  defp check_columns(d, id) do
    at = table_pointer(id) <> "/columns/"
    cols = to_map(Map.get(Map.get(d.tables, id, %{}), "columns"))
    sc_vals = scopes(d, id) |> Map.values()
    pk = str_list(Map.get(Map.get(d.tables, id, %{}), "primary_key"))

    cols
    |> sorted_keys()
    |> Enum.reduce(d, fn name, acc ->
      col = to_map(Map.get(cols, name))

      acc =
        Types.suited(
          acc,
          Map.get(col, "comparators"),
          Types.kind_of(col),
          name,
          at <> name <> "/comparators"
        )

      link_id_field = text(Map.get(to_map(Map.get(col, "link")), "id_field"))

      acc =
        if link_id_field != "" and
             Map.get(resolve(acc, id, link_id_field) || %{}, "write_only") == true do
          add(
            acc,
            "hidden_field_used",
            at <> name <> "/link/id_field",
            "#{link_id_field} is only written, so no link shows it"
          )
        else
          acc
        end

      acc =
        if Map.get(col, "write_only") == true and Map.get(col, "write") == nil and
             Map.get(col, "computed") == nil and
             not (id == "source" and set_by_action?(acc, name)) do
          add(
            acc,
            "invalid_domain",
            at <> name,
            "nobody sets #{name}: write_only needs write, or an action that sets the column"
          )
        else
          acc
        end

      acc =
        case to_map_or_nil(Map.get(col, "computed")) do
          nil ->
            acc

          computed ->
            acc = check_computed(acc, id, computed, at <> name <> "/computed")
            acc = Types.computed_type(acc, id, col, at <> name <> "/computed")

            if Derived.leans_on_itself?(acc, "column " <> id <> "." <> name, ["table", "where"]) do
              add(
                acc,
                "computed_cycle",
                at <> name <> "/computed",
                "#{name} is computed from itself"
              )
            else
              acc
            end
        end

      is_scope? = name in sc_vals

      acc =
        if is_scope? and (Map.get(col, "write") != nil or Map.get(col, "value_from") != nil) do
          add(
            acc,
            "scope_column_written",
            at <> name,
            "Selecto writes #{name} itself: it says whose the row is"
          )
        else
          acc
        end

      writers = str_list(Map.get(col, "write")) ++ host_writes(col)
      changes? = "update" in writers or "fill" in writers

      acc =
        cond do
          name in pk and changes? ->
            add(
              acc,
              "key_column_written",
              at <> name,
              "#{name} is in the primary key, and a row keeps its key"
            )

          writers != [] and owner_key?(acc, id, name) ->
            add(
              acc,
              "key_column_written",
              at <> name,
              "a row gets #{name} from the row that owns it"
            )

          changes? and owner_key_elsewhere?(acc, id, name) ->
            add(
              acc,
              "key_column_written",
              at <> name,
              "another entry for this table says that #{name} shows which row owns a row, and that never changes"
            )

          true ->
            acc
        end

      acc =
        if Map.has_key?(col, "refers_to") do
          ref_at = at <> name <> "/refers_to"
          target = Map.get(col, "refers_to")

          acc
          |> check_reference(id, name, target, ref_at)
          |> check_names(Types.kind_of(col), target, ref_at)
        else
          acc
        end

      if Map.get(col, "required") == true and not is_scope? and never_filled?(acc, id, name, col) do
        add(
          acc,
          "required_never_filled",
          at <> name <> "/required",
          "an insert needs #{name}, and neither the caller, the host, the row above nor a default gives it"
        )
      else
        acc
      end
    end)
  end

  defp set_by_action?(d, name) do
    d.raw
    |> Map.get("actions")
    |> to_map()
    |> Map.values()
    |> Enum.any?(fn value ->
      action = to_map(value)
      parts = [action | Enum.map(to_list(Map.get(action, "cases")), &to_map/1)]

      Enum.any?(parts, fn one ->
        Enum.any?(@setting, fn word -> Map.has_key?(to_map(Map.get(one, word)), name) end)
      end)
    end)
  end

  defp check_reference(d, id, name, value, at) do
    {target, limited} = referred(value)
    {d, ok?} = check_refers_to(d, id, name, target, at, limited != nil)

    if ok? and limited != nil do
      limited
      |> Map.get("where")
      |> to_list()
      |> Enum.with_index()
      |> Enum.reduce(d, fn {filter, i}, acc ->
        own_filter(acc, target, filter, "#{at}/where/#{i}", "invalid_reference_filter")
      end)
    else
      d
    end
  end

  defp check_names(d, kind, value, at) do
    {target, _} = referred(value)

    if Map.get(d.tables, target) != nil and not Derived.derived?(d, target) and
         length(row_key(d, target)) == 1 do
      check_pair(d, kind, Types.kind_at(d, target, row_key_only(d, target)), at)
    else
      d
    end
  end

  @doc false
  def referred(value) when is_map(value) and not is_struct(value),
    do: {text(Map.get(value, "schema")), value}

  def referred(value), do: {text(value), nil}

  defp held(d, id, name) do
    table = Map.get(d.tables, id, %{})
    col = to_map(Map.get(to_map(Map.get(table, "columns")), name))

    found =
      case referred(Map.get(col, "refers_to")) do
        {"", _} -> []
        {target, _} -> [target]
      end

    Enum.reduce(guards(d, id), found, fn %{association: a}, acc ->
      to = text(Map.get(a, "to"))
      on = key_part(d, Map.get(a, "on"), to)

      if on != nil and map_size(on) == 1 and Map.get(on, name) != nil do
        acc ++ [to]
      else
        acc
      end
    end)
  end

  defp check_input_reference(d, input, columns, at) do
    item_map = to_map(Map.get(input, "item"))

    d =
      item_map
      |> sorted_keys()
      |> Enum.reduce(d, fn name, acc ->
        check_input_reference(
          acc,
          to_map(Map.get(item_map, name)),
          [],
          at <> "/item/" <> Decode.escape_pointer(name)
        )
      end)

    if not Map.has_key?(input, "refers_to") do
      d
    else
      value = Map.get(input, "refers_to")
      {target, limited} = referred(value)
      d = check_reference(d, "source", "", value, at <> "/refers_to")

      kind =
        case Types.kind_of(input) do
          "" ->
            case columns do
              [first | _] -> Types.kind_at(d, "source", first)
              [] -> ""
            end

          k ->
            k
        end

      d = check_names(d, kind, value, at <> "/refers_to")

      d =
        if Map.get(d.raw, "tenants") == "all" and map_size(scopes(d, target)) > 0 do
          add(
            d,
            "tenants_all_unpaired",
            at <> "/refers_to",
            "over all tenants nothing says whose row of #{target} is meant"
          )
        else
          d
        end

      Enum.reduce(columns, d, fn column, acc ->
        h = held(acc, "source", column)

        cond do
          h != [] and target not in h ->
            add(
              acc,
              "reference_contradicted",
              at <> "/refers_to",
              "the input goes to #{column}, which refers to #{hd(h)}"
            )

          h != [] and limited == nil ->
            add(
              acc,
              "reference_declared_twice",
              at <> "/refers_to",
              "#{column} refers to #{target} already"
            )

          true ->
            acc
        end
      end)
    end
  end

  defp check_lookup(d, id, table, at) do
    case to_map_or_nil(Map.get(table, "lookup")) do
      nil ->
        d

      lookup ->
        cols = to_map(Map.get(table, "columns"))

        d =
          if owned_rows?(d, id) do
            add(
              d,
              "owned_rows_without_owner",
              at,
              "the rows of #{id} belong to the row above them, so nothing refers to one"
            )
          else
            d
          end

        d =
          case row_key(d, id) do
            [key_col] ->
              {d, _} = shows_in(d, id, key_col, at, "select")
              d

            _ ->
              add(
                d,
                "reference_key_not_single",
                at,
                "the primary key of #{id} has several columns, and a lookup gives one value"
              )
          end

        if Map.get(lookup, "domain") != nil do
          d
        else
          label = text(Map.get(table, "label_field"))
          label_col = Map.get(cols, label)
          named? = is_map(label_col) and not unread?(label_col)

          d =
            if named? do
              {d, _} = shows_in(d, id, label, at, "select")
              d
            else
              d
            end

          searched = fn acc, col_name, ptr ->
            col = to_map(Map.get(cols, col_name))
            only = str_list(Map.get(col, "comparators"))

            if Map.get(col, "filterable") == false or
                 (only != [] and "text_contains_ci" not in only) or
                 Map.get(col, "type") not in ["string", "citext"] do
              add(
                acc,
                "invalid_lookup_search",
                ptr,
                "#{col_name} is no text that callers may search with text_contains_ci"
              )
            else
              acc
            end
          end

          d =
            if Map.get(lookup, "order_by") == nil and named? do
              {d, _} = shows_in(d, id, label, at, "order")
              d
            else
              d
            end

          d =
            if Map.get(lookup, "search") == nil and named? do
              searched.(d, label, at)
            else
              d
            end

          d =
            lookup
            |> Map.get("search")
            |> str_list()
            |> Enum.with_index()
            |> Enum.reduce(d, fn {name, i}, acc ->
              ptr = "#{at}/search/#{i}"
              {acc, ok?} = shows_in(acc, id, name, ptr, "filter")
              if ok?, do: searched.(acc, name, ptr), else: acc
            end)

          d =
            lookup
            |> Map.get("show")
            |> str_list()
            |> Enum.with_index()
            |> Enum.reduce(d, fn {name, i}, acc ->
              {acc, _} = shows_in(acc, id, name, "#{at}/show/#{i}", "select")
              acc
            end)

          lookup
          |> Map.get("order_by")
          |> to_list()
          |> Enum.with_index()
          |> Enum.reduce(d, fn {entry, i}, acc ->
            first = text(Enum.at(to_list(entry), 0))
            {acc, _} = shows_in(acc, id, first, "#{at}/order_by/#{i}", "order")
            acc
          end)
        end
    end
  end

  defp check_refers_to(d, id, column, target, at, limited?) do
    cond do
      Map.get(d.tables, target) == nil ->
        {add(d, "association_target_not_found", at, "there is no schema #{target}"), false}

      Derived.derived?(d, target) ->
        {add(
           d,
           "derived_table_read_only",
           at,
           "the rows of #{target} are made by the domain, so no write can hold on to one"
         ), false}

      owned_rows?(d, target) ->
        {add(
           d,
           "owned_rows_without_owner",
           at,
           "the rows of #{target} belong to the row above them, so nothing shows whose row #{column} names"
         ), false}

      true ->
        d =
          if length(row_key(d, target)) != 1 do
            add(
              d,
              "reference_key_not_single",
              at,
              "the primary key of #{target} has several columns; declare an association"
            )
          else
            d
          end

        {d, _} = check_step(d, id, target, at)

        d =
          if column != "" and belongs?(d, id, target, %{column => row_key_only(d, target)}) do
            add(
              d,
              "ownership_contradiction",
              at,
              "the row of #{target} belongs to the one that this column identifies, so it cannot be there first"
            )
          else
            d
          end

        if limited? do
          {d, true}
        else
          d =
            if column_type(d, target, row_key_only(d, target)) == "unknown" or
                 (column != "" and column_type(d, id, column) == "unknown") do
              add(
                d,
                "unknown_type_compared",
                at,
                "nothing says how a column of type unknown compares"
              )
            else
              d
            end

          d =
            Enum.reduce(guards(d, id), d, fn %{name: gname, association: a}, acc ->
              on = key_part(acc, Map.get(a, "on"), target)

              if Map.get(a, "to") == target and on != nil and map_size(on) == 1 and
                   Map.get(on, column) != nil do
                add(
                  acc,
                  "reference_declared_twice",
                  at,
                  "the association #{gname} guards #{column} already"
                )
              else
                acc
              end
            end)

          {d, true}
        end
    end
  end

  @doc false
  def guards(d, id) do
    assocs = to_map(Map.get(to_map(Map.get(d.tables, id)), "associations"))

    for name <- sorted_keys(assocs),
        a = to_map(Map.get(assocs, name)),
        not Derived.derived?(d, text(Map.get(a, "to"))),
        Map.get(a, "owned") != true do
      %{name: name, association: a}
    end
  end

  @doc false
  def between(d, id, association) do
    through = to_map(Map.get(association, "through"))
    to = text(Map.get(through, "schema"))
    from = to_map(Map.get(through, "from"))
    on = key_part(d, from, to)

    if on == nil or Derived.derived?(d, to) or sorted_keys(on) == row_key(d, id) or
         belongs?(d, id, to, on) do
      nil
    else
      from
    end
  end

  defp belongs?(d, id, to, on) do
    if on == nil or map_size(on) == 0 do
      false
    else
      table_src = fn tid -> text(Map.get(Map.get(d.tables, tid, %{}), "source_table")) end

      Enum.any?(ids(d), fn holder ->
        d.tables
        |> Map.get(holder, %{})
        |> Map.get("associations")
        |> to_map()
        |> Map.values()
        |> Enum.any?(fn assoc ->
          a = to_map(assoc)
          a_to = text(Map.get(a, "to"))

          Map.get(a, "owned") == true and
            Decode.json_equal?(key_part(d, Map.get(a, "on"), a_to), on) and
            same_table?(table_src.(holder), table_src.(id)) and
            same_table?(table_src.(a_to), table_src.(to))
        end)
      end)
    end
  end

  defp owner_key?(d, id, column) do
    Enum.any?(ids(d), fn parent ->
      d.tables
      |> Map.get(parent, %{})
      |> Map.get("associations")
      |> to_map()
      |> Map.values()
      |> Enum.any?(fn assoc ->
        a = to_map(assoc)

        Map.get(a, "to") == id and Map.get(a, "owned") == true and
          column in map_values(to_map(Map.get(a, "on")))
      end)
    end)
  end

  defp owner_key_elsewhere?(d, id, column) do
    table = text(Map.get(Map.get(d.tables, id, %{}), "source_table"))

    table != "" and
      Enum.any?(ids(d), fn other ->
        name = text(Map.get(Map.get(d.tables, other, %{}), "source_table"))
        other != id and name != "" and same_table?(table, name) and owner_key?(d, other, column)
      end)
  end

  defp never_filled?(d, id, name, column) do
    if Map.get(d.raw, "writes") == nil do
      false
    else
      writes = to_map(Map.get(d.raw, "writes"))

      init_inserted =
        id == "source" and (Map.get(writes, "insert") != nil or Map.get(writes, "upsert") != nil)

      result =
        Enum.reduce_while(ids(d), init_inserted, fn parent, ins ->
          assocs = to_map(Map.get(Map.get(d.tables, parent, %{}), "associations"))

          Enum.reduce_while(Map.values(assocs), {:cont, ins}, fn assoc, {:cont, cur_ins} ->
            a = to_map(assoc)

            if Map.get(a, "to") == id and Map.get(a, "owned") == true and
                 "insert" in str_list(Map.get(a, "write")) do
              if name in map_values(to_map(Map.get(a, "on"))) do
                {:halt, {:halt, :owner_filled}}
              else
                {:cont, {:cont, true}}
              end
            else
              {:cont, {:cont, cur_ins}}
            end
          end)
        end)

      case result do
        :owner_filled ->
          false

        inserted? ->
          inserted? and
            "insert" not in str_list(Map.get(column, "write")) and
            Map.get(column, "default") == nil and
            (Map.get(column, "value_from") == nil or "insert" not in host_writes(column))
      end
    end
  end

  @doc false
  def host_writes(column) do
    case Map.get(column, "value_from") do
      nil ->
        []

      vf ->
        case str_list(Map.get(to_map(vf), "on")) do
          [] -> ["insert"]
          on -> on
        end
    end
  end

  defp check_computed(d, id, computed, at) do
    field_cb = fn from ->
      fn acc, path ->
        if resolve(acc, from, path) == nil do
          add(acc, "query_field_not_found", at, "#{path} is no field that #{from} reaches")
        else
          acc
        end
      end
    end

    d =
      computed
      |> Map.get("buckets")
      |> to_list()
      |> Enum.with_index()
      |> Enum.reduce(d, fn {bucket, i}, acc ->
        b = to_map(bucket)

        if Values.less?(Map.get(b, "max"), Map.get(b, "min")) do
          add(acc, "invalid_bucket", "#{at}/buckets/#{i}", "max is less than min")
        else
          acc
        end
      end)

    case Map.get(computed, "kind") do
      "association_aggregate" ->
        name = text(Map.get(computed, "association"))
        to = leads_to(d, id, name)

        if to == "" do
          add(
            d,
            "association_target_not_found",
            at <> "/association",
            "#{id} has no association #{name}"
          )
        else
          d = field_cb.(to).(d, text(Map.get(computed, "field")))

          computed
          |> Map.get("where")
          |> to_list()
          |> Enum.with_index()
          |> Enum.reduce(d, fn {filter, i}, acc ->
            fixed_filter(acc, to, filter, "#{at}/where/#{i}")
          end)
        end

      "predicate" ->
        fixed_filter(d, id, Map.get(computed, "expression"), at <> "/expression")

      _ ->
        d =
          walk_computed(
            computed,
            d,
            field_cb.(id),
            fn acc, path, filter -> exists_check(acc, id, path, filter, at) end
          )

        single = value_fields(Map.get(computed, "expression"))

        {d, single} =
          if Map.get(computed, "kind") == "call" do
            d = check_called(d, id, computed, at)

            arg_fields =
              computed
              |> Map.get("args")
              |> to_list()
              |> Enum.flat_map(&value_fields/1)

            {d, single ++ arg_fields}
          else
            {d, single}
          end

        single =
          single ++ Enum.map(["from", "to", "field"], fn k -> text(Map.get(computed, k)) end)

        d =
          Enum.reduce(single, d, fn path, acc ->
            if many?(acc, id, path) do
              add(acc, "value_along_many", at, "#{path} may have several values for one row")
            else
              acc
            end
          end)

        d = no_values(d, id, Map.get(computed, "expression"), at)
        else_last(d, Map.get(computed, "expression"), at)
    end
  end

  defp check_called(d, id, computed, at) do
    fn_name = text(Map.get(computed, "function"))
    function = to_map_or_nil(Map.get(to_map(Map.get(d.raw, "functions")), fn_name))
    allowed = str_list(Map.get(function || %{}, "allowed_in"))

    disallowed =
      if allowed != [] do
        Enum.find(["select", "filter", "order", "group"], fn place -> place not in allowed end)
      else
        nil
      end

    if disallowed != nil do
      add(
        d,
        "invalid_function_call",
        at,
        "a column stands in #{disallowed} too, and #{fn_name} may not"
      )
    else
      d =
        if Map.get(function || %{}, "reads") == "tenanted" and shared?(d, id) do
          add(
            d,
            "shared_to_tenant",
            at,
            "#{id} is shared by all tenants, and #{fn_name} reads rows of one"
          )
        else
          d
        end

      given =
        computed
        |> Map.get("args")
        |> to_list()
        |> Enum.map(fn argument -> Enum.at(to_list(argument), 1) end)

      if function != nil and Map.get(function, "kind") != "table" and
           form_of(d, id, computed) == nil do
        add(d, "invalid_function_call", at, "#{fn_name} does not take these arguments")
      else
        call(
          d,
          id,
          ["udf", Map.get(computed, "function"), given],
          "select",
          at,
          at <> "/args",
          fn acc, _, _ -> acc end
        )
      end
    end
  end

  @doc false
  def form_of(d, id, computed) do
    given = to_list(Map.get(computed, "args"))
    fn_name = text(Map.get(computed, "function"))
    function = to_map_or_nil(Map.get(to_map(Map.get(d.raw, "functions")), fn_name))

    if function == nil do
      nil
    else
      Enum.reduce(function_forms(function), nil, fn form, found ->
        args = to_list(Map.get(to_map(form), "args"))

        {i, fits?, wanted_rev, values_rev} =
          Enum.reduce(args, {0, true, [], []}, fn argument, {idx, ok?, w_acc, v_acc} ->
            arg_map = to_map(argument)
            source = text(Map.get(arg_map, "source"))

            if source == "tenant" or source == "" do
              {idx, ok?, w_acc, v_acc}
            else
              g_list = to_list(Enum.at(given, idx))
              selector? = source == "selector"
              field? = Enum.at(g_list, 0) == "field"
              next_ok? = ok? and idx < length(given) and selector? == field?

              if next_ok? do
                {idx + 1, true, [{source, text(Map.get(arg_map, "type"))} | w_acc],
                 [Enum.at(g_list, 1) | v_acc]}
              else
                {idx + 1, false, w_acc, v_acc}
              end
            end
          end)

        if fits? and i == length(given) and
             (found == nil or typed?(d, id, Enum.reverse(wanted_rev), Enum.reverse(values_rev))) do
          to_map_or_nil(form)
        else
          found
        end
      end)
    end
  end

  defp value_fields(value) when is_list(value) and length(value) >= 1 do
    case Enum.at(value, 0) do
      "literal" ->
        []

      op when op in ["field", "json_text"] ->
        [text(Enum.at(value, 1))]

      "case" ->
        value
        |> Enum.drop(1)
        |> Enum.flat_map(fn entry -> value_fields(Enum.at(to_list(entry), 1)) end)

      _ ->
        value
        |> Enum.drop(1)
        |> Enum.flat_map(&value_fields/1)
    end
  end

  defp value_fields(_), do: []

  @doc false
  def else_last(d, value, at) do
    if ends_with_else?(value) do
      d
    else
      add(d, "invalid_domain", at, "a case has a condition, and else is its last branch")
    end
  end

  defp ends_with_else?(value) when is_list(value) and length(value) >= 1 do
    op = Enum.at(value, 0)

    if op in ["literal", "json_text"] do
      true
    else
      entries = Enum.drop(value, 1)
      total = length(value)

      entries
      |> Enum.with_index()
      |> Enum.all?(fn {entry, i} ->
        if op == "case" do
          pair = to_list(entry)

          if Enum.at(pair, 0) == "else" and (i == 0 or i + 2 < total) do
            false
          else
            ends_with_else?(Enum.at(pair, 1))
          end
        else
          ends_with_else?(entry)
        end
      end)
    end
  end

  defp ends_with_else?(_), do: true

  @doc false
  def no_values(d, id, expression, at) when is_list(expression) and length(expression) >= 1 do
    case Enum.at(expression, 0) do
      op when op in ["literal", "json_text"] ->
        d

      "case" ->
        expression
        |> Enum.drop(1)
        |> Enum.reduce(d, fn branch, acc ->
          pair = to_list(branch)

          if Enum.at(pair, 0) == "else" do
            no_values(acc, id, Enum.at(pair, 1), at)
          else
            acc = Types.fits(acc, id, "", Enum.at(pair, 0), at)
            acc = check_filter_values(acc, Enum.at(pair, 0), at, %{}, false)
            no_values(acc, id, Enum.at(pair, 1), at)
          end
        end)

      _ ->
        expression
        |> Enum.drop(1)
        |> Enum.reduce(d, fn entry, acc -> no_values(acc, id, entry, at) end)
    end
  end

  def no_values(d, _id, _expression, _at), do: d

  @doc false
  def walk_computed(computed, acc, field_cb, exists_cb) do
    acc =
      Enum.reduce(["from", "to", "field"], acc, fn key, a ->
        name = text(Map.get(computed, key))

        if name != "" and not (key != "field" and name == "now") do
          field_cb.(a, name)
        else
          a
        end
      end)

    acc =
      computed
      |> Map.get("args")
      |> to_list()
      |> Enum.reduce(acc, fn argument, a ->
        walk_value(argument, a, field_cb, exists_cb)
      end)

    if Map.get(computed, "kind") == "predicate" do
      walk_filter(
        Map.get(computed, "expression"),
        acc,
        field_cb,
        fields_only(field_cb),
        exists_cb
      )
    else
      walk_value(Map.get(computed, "expression"), acc, field_cb, exists_cb)
    end
  end

  @doc false
  def fields_only(field_cb) do
    fn acc, kind, name ->
      if kind == "field", do: field_cb.(acc, name), else: acc
    end
  end

  # ------------------------------------------------------------------ Associations

  defp check_leads_on(d, id) do
    sch = schema(d, id)
    st = standing(d, id)
    sch_cols = to_map(Map.get(Map.get(d.tables, sch, %{}), "columns"))
    sch_assocs = to_map(Map.get(Map.get(d.tables, sch, %{}), "associations"))

    st
    |> sorted_keys()
    |> Enum.reduce(d, fn name, acc ->
      same = sch <> "/associations/" <> name
      taken? = id == same or String.starts_with?(id, same <> "/")

      acc =
        if Map.get(sch_cols, name) != nil or (not taken? and Map.get(sch_assocs, name) != nil) do
          add(
            acc,
            "name_used_twice",
            table_pointer(id) <> "/associations/" <> name,
            "#{sch} has #{name} already"
          )
        else
          acc
        end

      check_association(acc, id, name)
    end)
  end

  defp check_association(d, id, name) do
    a = to_map(Map.get(to_map(Map.get(Map.get(d.tables, id, %{}), "associations")), name))
    at = table_pointer(id) <> "/associations/" <> name
    to = leads_to(d, id, name)

    if to == "" do
      add(
        d,
        "association_target_not_found",
        at <> "/to",
        "there is no schema #{Map.get(a, "to")}"
      )
    else
      d =
        if Map.get(a, "write") != nil and Derived.derived?(d, to) do
          add(
            d,
            "derived_table_read_only",
            at <> "/write",
            "nobody writes to #{to}: its rows are made by the domain"
          )
        else
          d
        end

      d =
        case to_map_or_nil(Map.get(a, "through")) do
          nil ->
            check_direct(d, id, to, a, at)

          through ->
            d = check_through(d, id, to, through, at <> "/through")

            if not owned_rows?(d, to) do
              check_outer(d, text(Map.get(through, "schema")), Map.get(a, "join"), at <> "/join")
            else
              d
            end
        end

      d = check_outer(d, to, Map.get(a, "join"), at <> "/join")

      d =
        if Map.get(a, "owned") != true and schema(d, id) == id and not Derived.derived?(d, id) and
             not Derived.derived?(d, to) and not owned_rows?(d, to) and
             belongs?(d, id, to, key_part(d, Map.get(a, "on"), to)) do
          add(
            d,
            "ownership_contradiction",
            at,
            "another association by this key says owned, and this one would be a reference; write owned here too"
          )
        else
          d
        end

      d =
        a
        |> Map.get("where")
        |> to_list()
        |> Enum.with_index()
        |> Enum.reduce(d, fn {filter, i}, acc ->
          check_meets(acc, id, to, filter, "#{at}/where/#{i}")
        end)

      identity = str_list(Map.get(a, "identity"))

      d =
        Enum.reduce(identity, d, fn col, acc ->
          key_check(acc, to, col, at <> "/identity")
        end)

      d = check_sought(d, to, identity, at <> "/identity")

      d =
        a
        |> Map.get("unique_by")
        |> to_list()
        |> Enum.with_index()
        |> Enum.reduce(d, fn {set, i}, acc ->
          Enum.reduce(str_list(set), acc, fn col, a2 ->
            key_check(a2, to, col, "#{at}/unique_by/#{i}")
          end)
        end)

      cond do
        Values.less?(Map.get(a, "max_items"), Map.get(a, "min_items")) ->
          add(
            d,
            "invalid_relationship_bounds",
            at <> "/max_items",
            "max_items is less than min_items"
          )

        Map.get(a, "cardinality") == "one" and Values.less?(1, Map.get(a, "min_items")) ->
          add(
            d,
            "invalid_relationship_bounds",
            at <> "/min_items",
            "the association leads to one row at most"
          )

        true ->
          d
      end
    end
  end

  defp check_meets(d, id, to, filter, at) do
    d = check_filter(d, to, filter, at)
    d = Types.fits(d, to, id, filter, at)
    d = check_filter_values(d, filter, at, %{}, true)

    walk_filter(
      filter,
      d,
      fn acc, _ -> acc end,
      fn acc, kind, name ->
        if kind == "this", do: key_check(acc, id, name, at), else: acc
      end,
      fn acc, _, _ -> acc end
    )
  end

  @doc false
  def key_check(d, id, column, at) do
    if not stored?(d, id, column) do
      add(d, "association_key_not_found", at, "#{id} has no stored column #{column}")
    else
      d
    end
  end

  defp check_direct(d, id, to, a, at) do
    on = to_map(Map.get(a, "on"))
    known = length(d.findings)

    d =
      on
      |> sorted_keys()
      |> Enum.reduce(d, fn left, acc ->
        right = text(Map.get(on, left))
        ptr = at <> "/on/" <> left
        id_cols = to_map(Map.get(Map.get(acc.tables, id, %{}), "columns"))

        acc =
          if Map.get(id_cols, left) == nil do
            add(acc, "association_key_not_found", ptr, "#{id} has no column #{left}")
          else
            acc
          end

        acc = key_check(acc, to, right, ptr)

        cond do
          column_type(acc, id, left) == "unknown" or column_type(acc, to, right) == "unknown" ->
            add(
              acc,
              "unknown_type_compared",
              ptr,
              "nothing says how a column of type unknown compares"
            )

          not owned_rows?(acc, to) ->
            # The key of an owned row is held to more, below.
            check_pair(acc, Types.kind_at(acc, id, left), Types.kind_at(acc, to, right), ptr)

          true ->
            acc
        end
      end)

    if length(d.findings) > known do
      d
    else
      {d, ok?} = check_step(d, id, to, at)

      if not ok? do
        d
      else
        owned? = Map.get(a, "owned") == true

        d =
          cond do
            owned? and Derived.derived?(d, id) ->
              add(
                d,
                "ownership_contradiction",
                at <> "/owned",
                "the rows of #{id} are made by the domain and own none; start from the table that has them"
              )

            owned_rows?(d, to) and not owned? and
                not (schema(d, id) != id and owns?(d, id, schema(d, to), on)) ->
              add(
                d,
                "owned_rows_without_owner",
                at,
                "the rows of #{to} belong to the row above them, and #{pointer_name(at)} does not say that it owns them"
              )

            owned? and owned_rows?(d, to) and shared?(d, id) ->
              add(
                d,
                "ownership_contradiction",
                at <> "/owned",
                "#{id} is shared, so the rows that it owns are shared too: say so in #{to}"
              )

            owned? and shared?(d, to) and not shared?(d, id) ->
              add(
                d,
                "ownership_contradiction",
                at <> "/owned",
                "#{to} says that everybody shares its rows, so no row of #{id} owns them"
              )

            owned? and sorted_keys(on) != whole_key(d, id, to) ->
              add(
                d,
                "owned_key_not_primary",
                at <> "/on",
                "rows are owned by the whole primary key of #{id}"
              )

            owned? and owned_rows?(d, to) ->
              d = check_compared(d, id, to, a, at)

              Enum.reduce(map_values(on), d, fn col, acc ->
                Derived.owner_kept(acc, to, col, at)
              end)

            true ->
              d
          end

        if Map.get(a, "key_compare") != nil and not owned_rows?(d, to) do
          add(
            d,
            "invalid_domain",
            at <> "/key_compare",
            "#{to} says itself whose its rows are, so nothing hangs on how the key compares"
          )
        else
          d
        end
      end
    end
  end

  defp check_compared(d, id, to, a, at) do
    on = to_map(Map.get(a, "on"))

    result =
      on
      |> sorted_keys()
      |> Enum.reduce_while({d, false}, fn left, {acc, words?} ->
        here = Types.key_kind(column_type(acc, id, left))
        there = Types.key_kind(column_type(acc, to, text(Map.get(on, left))))

        if here != there do
          {:halt,
           {:mismatch,
            add(
              acc,
              "owner_key_types_differ",
              at <> "/on/" <> left,
              "the two columns are a #{here} and a #{there}, and the database would convert one"
            )}}
        else
          {:cont, {acc, words? or here in ["string", "citext"]}}
        end
      end)

    case result do
      {:mismatch, d} ->
        d

      {d, words?} ->
        to_tbl = Map.get(d.tables, to, %{})

        if words? and Map.get(a, "key_compare") != "same" and Map.get(to_tbl, "entries") == nil do
          add(
            d,
            "owner_key_compare_undeclared",
            at,
            "a text key may take a for A in one column only; say key_compare, or name the tenant column of #{to}"
          )
        else
          d
        end
    end
  end

  @doc false
  def column_type(d, id, column) do
    d.tables
    |> Map.get(id, %{})
    |> Map.get("columns")
    |> to_map()
    |> Map.get(column)
    |> to_map()
    |> Map.get("type")
    |> text()
  end

  defp check_pair(d, here, there, at) do
    if here == "unknown" or there == "unknown" or Types.stands_for?(here, there) or
         Types.stands_for?(there, here) or (Types.is_moment?(here) and Types.is_moment?(there)) do
      d
    else
      add(d, "value_type_mismatch", at, "a value of type #{here} is never one of type #{there}")
    end
  end

  defp cast_to(cast, kind) do
    if cast == "string" or
         (cast == "integer" and (Types.is_text?(kind) or Types.key_kind(kind) == "integer")) do
      text(cast)
    else
      kind
    end
  end

  defp check_through(d, id, to, through, at) do
    table = text(Map.get(through, "schema"))

    if Map.get(d.tables, table) == nil or table == "source" do
      add(d, "association_target_not_found", at <> "/schema", "there is no schema #{table}")
    else
      known = length(d.findings)
      from_map = to_map(Map.get(through, "from"))
      rest_map = to_map(Map.get(through, "to"))

      pair = fn acc, left_id, right_id, col, other, ptr, cast ->
        acc = key_check(acc, left_id, col, ptr)
        acc = key_check(acc, right_id, other, ptr)

        if column_type(acc, left_id, col) == "unknown" or
             column_type(acc, right_id, other) == "unknown" do
          add(
            acc,
            "unknown_type_compared",
            ptr,
            "nothing says how a column of type unknown compares"
          )
        else
          check_pair(
            acc,
            cast_to(cast, Types.kind_at(acc, left_id, col)),
            cast_to(cast, Types.kind_at(acc, right_id, other)),
            ptr
          )
        end
      end

      d =
        from_map
        |> sorted_keys()
        |> Enum.reduce(d, fn left, acc ->
          pair.(acc, id, table, left, text(Map.get(from_map, left)), at <> "/from/" <> left, nil)
        end)

      d =
        rest_map
        |> sorted_keys()
        |> Enum.reduce(d, fn left, acc ->
          pair.(
            acc,
            table,
            to,
            left,
            text(Map.get(rest_map, left)),
            at <> "/to/" <> left,
            Map.get(through, "target_key_cast")
          )
        end)

      d =
        through
        |> Map.get("where")
        |> to_list()
        |> Enum.with_index()
        |> Enum.reduce(d, fn {filter, i}, acc ->
          check_meets(acc, id, table, filter, "#{at}/where/#{i}")
        end)

      if length(d.findings) > known do
        d
      else
        {d, ok1?} = check_step(d, id, table, at)

        if not ok1? do
          d
        else
          {d, ok2?} = check_step(d, table, to, at)

          if not ok2? do
            d
          else
            d =
              if owned_rows?(d, table) and not owns?(d, id, table, from_map) do
                add(
                  d,
                  "owned_rows_without_owner",
                  at,
                  "the rows of #{table} belong to the row above them; declare an owned association from #{id} with the same key"
                )
              else
                d
              end

            if owned_rows?(d, to) do
              add(
                d,
                "owned_rows_without_owner",
                at,
                "the rows of #{to} belong to the row above them, and a join table owns nothing"
              )
            else
              d
            end
          end
        end
      end
    end
  end

  defp owns?(d, id, to, on) do
    d.tables
    |> Map.get(id, %{})
    |> Map.get("associations")
    |> to_map()
    |> Map.values()
    |> Enum.any?(fn assoc ->
      a = to_map(assoc)

      Map.get(a, "to") == to and Map.get(a, "owned") == true and
        Decode.json_equal?(Map.get(a, "on"), on)
    end)
  end

  # ------------------------------------------------------------------ Paths

  @doc false
  def way_to(path) do
    case String.split(path, ".") do
      [_] -> ""
      parts -> parts |> Enum.slice(0..-2//1) |> Enum.join(".")
    end
  end

  @doc false
  def resolve(d, id, path) do
    if path == "" do
      nil
    else
      table = reach(d, id, way_to(path))

      if table == "" do
        nil
      else
        col_name = path |> String.split(".") |> List.last()

        to_map_or_nil(
          Map.get(to_map(Map.get(Map.get(d.tables, table, %{}), "columns")), col_name)
        )
      end
    end
  end

  @doc false
  def reach(_d, id, ""), do: id

  def reach(d, id, way) do
    Enum.reduce_while(String.split(way, "."), {id, MapSet.new()}, fn step, {cur, taken} ->
      one = place(d, cur, step)
      next = leads_to(d, cur, step)

      if next == "" or MapSet.member?(taken, one) do
        {:halt, ""}
      else
        {:cont, {next, MapSet.put(taken, one)}}
      end
    end)
    |> case do
      {final_id, _} -> final_id
      "" -> ""
    end
  end

  @doc false
  def end_table(d, id, way) do
    Enum.reduce(String.split(way, "."), id, fn step, cur ->
      if step != "" and cur != "", do: leads_to(d, cur, step), else: cur
    end)
  end

  @doc false
  def closed?(_d, _id, ""), do: false

  def closed?(d, id, way) do
    Enum.reduce_while(String.split(way, "."), id, fn step, cur ->
      a = to_map(Map.get(to_map(Map.get(Map.get(d.tables, cur, %{}), "associations")), step))

      if Map.get(a, "hidden") == true do
        {:halt, true}
      else
        {:cont, leads_to(d, cur, step)}
      end
    end) == true
  end

  @doc false
  def many?(d, id, path) do
    if resolve(d, id, path) == nil do
      false
    else
      way = way_to(path)

      if way == "" do
        false
      else
        Enum.reduce_while(String.split(way, "."), id, fn step, cur ->
          a = to_map(Map.get(to_map(Map.get(Map.get(d.tables, cur, %{}), "associations")), step))

          if Map.get(a, "cardinality") == "many" do
            {:halt, true}
          else
            {:cont, leads_to(d, cur, step)}
          end
        end) == true
      end
    end
  end

  @doc false
  def shown(d, path, at, place), do: shows_on(d, "", path, at, place)

  @doc false
  def shows_on(d, way, path, at, place) do
    {d, ok?} = shows_in(d, reach(d, "source", way), path, at, place)

    if not ok? do
      {d, false}
    else
      if hidden_path?(d, way, path) do
        {add(d, "hidden_field_used", at, "#{path} is hidden on this path"), false}
      else
        {d, true}
      end
    end
  end

  defp written_by?(d, path) do
    way = way_to(path)

    case Enum.reduce_while(String.split(way, "."), {"source", ["insert", "update"]}, fn step,
                                                                                        {cur, may} ->
           write =
             d.tables
             |> Map.get(cur, %{})
             |> Map.get("associations")
             |> to_map()
             |> Map.get(step)
             |> to_map()
             |> Map.get("write")
             |> str_list()

           write =
             if "update" in may do
               write
             else
               Enum.filter(write, fn one -> one == "insert" and "insert" in may end)
             end

           if write == [] do
             {:halt, :none}
           else
             {:cont, {leads_to(d, cur, step), write}}
           end
         end) do
      :none ->
        false

      {_id, may} ->
        col_write = str_list(Map.get(resolve(d, "source", path) || %{}, "write"))

        Enum.any?(col_write, fn one ->
          one in may or (one == "fill" and "update" in may)
        end)
    end
  end

  @doc false
  def hidden_path?(d, way, path) do
    full = if way == "", do: path, else: way <> "." <> path
    full in str_list(Map.get(d.raw, "hidden_paths"))
  end

  @doc false
  def unread?(nil), do: false

  def unread?(col) when is_map(col),
    do: Map.get(col, "hidden") == true or Map.get(col, "write_only") == true

  def unread?(_), do: false

  @doc false
  def shows_in(d, id, path, at, place) do
    col = resolve(d, id, path)

    cond do
      col == nil ->
        {add(d, "query_field_not_found", at, "#{path} is no field that #{id} reaches"), false}

      Map.get(col, "hidden") == true ->
        {add(d, "hidden_field_used", at, "#{path} is hidden"), false}

      unread?(col) ->
        {add(d, "hidden_field_used", at, "callers only write #{path}, and nobody reads it"),
         false}

      closed?(d, id, way_to(path)) ->
        {add(d, "hidden_field_used", at, "an association on the way to #{path} is hidden"), false}

      place == "select" and Map.get(col, "selectable") == false ->
        {add(d, "field_not_selectable", at, "#{path} is not selectable"), false}

      (place in ["order", "group"] and not Types.has_order?(Types.kind_of(col))) or
          (place == "aggregate" and Map.get(col, "type") == "unknown") ->
        {Types.unordered(d, Types.kind_of(col), path, at), false}

      true ->
        {d, true}
    end
  end

  defp check_imports(d) do
    case to_map_or_nil(Map.get(d.raw, "imports")) do
      nil ->
        d

      imports ->
        writes = to_map(Map.get(d.raw, "writes"))

        if Map.get(writes, "insert") == nil and Map.get(writes, "update") == nil and
             Map.get(writes, "upsert") == nil do
          add(d, "import_not_writable", "/imports", "writes opens neither insert nor update")
        else
          scope_cols = map_values(scopes(d, "source"))
          fields = to_map(Map.get(imports, "fields"))

          d =
            fields
            |> sorted_keys()
            |> Enum.reduce(d, fn field, acc ->
              matches? = Map.get(to_map(Map.get(fields, field)), "match_only") == true

              cond do
                matches? and not stored?(acc, "source", field) ->
                  add(
                    acc,
                    "write_field_not_found",
                    "/imports/fields/" <> field,
                    "the starting table has no stored column #{field}"
                  )

                field in scope_cols or
                    (not matches? and not permits?(acc, "insert", field) and
                       not permits?(acc, "update", field)) ->
                  add(
                    acc,
                    "import_not_writable",
                    "/imports/fields/" <> field,
                    "#{field} does not say write"
                  )

                true ->
                  acc
              end
            end)

          d =
            imports
            |> Map.get("key_sets")
            |> to_list()
            |> Enum.with_index()
            |> Enum.reduce(d, fn {set, i}, acc ->
              key = to_map(set)
              at = "/imports/key_sets/#{i}/fields"
              key_fields = str_list(Map.get(key, "fields"))
              acc = check_sought(acc, "source", key_fields, at)

              acc =
                key_fields
                |> Enum.with_index()
                |> Enum.reduce(acc, fn {field, j}, a ->
                  cond do
                    not stored?(a, "source", field) ->
                      add(
                        a,
                        "write_field_not_found",
                        "#{at}/#{j}",
                        "the starting table has no stored column #{field}"
                      )

                    Map.get(fields, field) == nil ->
                      add(
                        a,
                        "invalid_import",
                        "#{at}/#{j}",
                        "#{field} is not among the fields of the import, so nothing gives its value"
                      )

                    true ->
                      a
                  end
                end)

              Enum.reduce(
                [
                  {"allowed_on_match", "default_on_match"},
                  {"allowed_on_missing", "default_on_missing"}
                ],
                acc,
                fn {allowed, chosen}, a ->
                  if Map.get(key, allowed) != nil and Map.get(key, chosen) != nil and
                       text(Map.get(key, chosen)) not in str_list(Map.get(key, allowed)) do
                    add(
                      a,
                      "invalid_import",
                      "/imports/key_sets/#{i}/#{chosen}",
                      "#{Map.get(key, chosen)} is not in #{allowed}"
                    )
                  else
                    a
                  end
                end
              )
            end)

          imp_actions = to_map(Map.get(imports, "actions"))
          declared_actions = to_map(Map.get(d.raw, "actions"))

          imp_actions
          |> sorted_keys()
          |> Enum.reduce(d, fn name, acc ->
            at = "/imports/actions/" <> Decode.escape_pointer(name)

            if Map.get(declared_actions, name) == nil do
              add(acc, "import_not_writable", at, "there is no action #{name}")
            else
              {inputs, _goes} = Rules.inputs_of(acc, name)
              imp_inputs = to_map(Map.get(to_map(Map.get(imp_actions, name)), "inputs"))

              acc =
                imp_inputs
                |> sorted_keys()
                |> Enum.reduce(acc, fn input, a ->
                  if Map.get(inputs, input) == nil do
                    add(
                      a,
                      "action_input_not_found",
                      at <> "/inputs/" <> Decode.escape_pointer(input),
                      "the action #{name} has no input #{input}"
                    )
                  else
                    a
                  end
                end)

              action_inputs = to_map(Map.get(to_map(Map.get(declared_actions, name)), "inputs"))

              action_inputs
              |> sorted_keys()
              |> Enum.reduce(acc, fn input, a ->
                one = to_map(Map.get(action_inputs, input))

                if Map.get(one, "required") == true and Map.get(one, "default") == nil and
                     Map.get(imp_inputs, input) == nil do
                  add(
                    a,
                    "invalid_import",
                    at <> "/inputs",
                    "the action #{name} needs the input #{input}, and nothing fills it"
                  )
                else
                  a
                end
              end)
            end
          end)
        end
    end
  end

  defp check_outer(d, id, kind, at) do
    if owned_rows?(d, id) and kind in ["right", "full"] do
      add(
        d,
        "owned_rows_unmatched",
        at,
        "a #{kind} join keeps rows of #{id} that belong to no row of the tenant"
      )
    else
      d
    end
  end

  defp elsewhere?(d, alias_name, target) do
    do_elsewhere?(d, alias_name, target, "source", MapSet.new([], & &1))
  end

  defp do_elsewhere?(_d, _alias, [], _table, _taken), do: false

  defp do_elsewhere?(d, alias_name, [step | rest], table, taken) do
    assocs = to_map(Map.get(Map.get(d.tables, table, %{}), "associations"))

    found? =
      assocs
      |> sorted_keys()
      |> Enum.any?(fn name ->
        p = place(d, table, name)

        if name == step or MapSet.member?(taken, p) do
          false
        else
          without = MapSet.put(taken, p)
          name == alias_name or finds_assoc?(d, alias_name, leads_to(d, table, name), without)
        end
      end)

    if found? do
      true
    else
      do_elsewhere?(
        d,
        alias_name,
        rest,
        leads_to(d, table, step),
        MapSet.put(taken, place(d, table, step))
      )
    end
  end

  defp finds_assoc?(d, alias_name, start_table, taken) do
    do_finds_assoc?(d, alias_name, [start_table], MapSet.new([], & &1), taken)
  end

  defp do_finds_assoc?(_d, _alias, [], _seen, _taken), do: false

  defp do_finds_assoc?(d, alias_name, [table | rest], seen, taken) do
    if MapSet.member?(seen, table) do
      do_finds_assoc?(d, alias_name, rest, seen, taken)
    else
      seen = MapSet.put(seen, table)
      assocs = to_map(Map.get(Map.get(d.tables, table, %{}), "associations"))

      case Enum.reduce_while(Map.keys(assocs), {:cont, []}, fn name, {:cont, nexts} ->
             if MapSet.member?(taken, place(d, table, name)) do
               {:cont, {:cont, nexts}}
             else
               if name == alias_name do
                 {:halt, :found}
               else
                 {:cont, {:cont, [leads_to(d, table, name) | nexts]}}
               end
             end
           end) do
        :found -> true
        {:cont, nexts} -> do_finds_assoc?(d, alias_name, rest ++ nexts, seen, taken)
      end
    end
  end

  defp check_paths(d) do
    source = Map.get(d.tables, "source", %{})
    source_cols = to_map(Map.get(source, "columns"))
    aliases = to_map(Map.get(d.raw, "path_aliases"))

    d =
      aliases
      |> sorted_keys()
      |> Enum.reduce(d, fn alias_name, acc ->
        at = "/path_aliases/" <> alias_name
        path = String.split(text(Map.get(aliases, alias_name)), ".")
        to = reach(acc, "source", Enum.join(path, "."))

        cond do
          to == "" or length(path) < 2 ->
            add(
              acc,
              "join_path_not_found",
              at,
              "an alias names a path of two associations or more"
            )

          Map.get(source_cols, alias_name) != nil or
            (alias_name != schema(acc, to) and Map.get(acc.tables, alias_name) != nil) or
              elsewhere?(acc, alias_name, path) ->
            add(
              acc,
              "name_used_twice",
              at,
              "#{alias_name} names a column, a schema or another association already"
            )

          true ->
            acc
        end
      end)

    d =
      d.raw
      |> Map.get("hidden_paths")
      |> str_list()
      |> Enum.with_index()
      |> Enum.reduce(d, fn {path, i}, acc ->
        at = "/hidden_paths/#{i}"

        cond do
          not String.contains?(path, ".") ->
            add(acc, "invalid_hidden_path", at, "#{path} is no path; write hidden in the column")

          resolve(acc, "source", path) == nil ->
            add(acc, "query_field_not_found", at, "#{path} names no field")

          written_by?(acc, path) ->
            add(
              acc,
              "invalid_hidden_path",
              at,
              "callers write #{path} in the rows below; take the write away, or say write_only in the column"
            )

          true ->
            acc
        end
      end)

    d = check_selected(d, Map.get(d.raw, "default_selected"), "/default_selected", "select")
    d = check_selected(d, Map.get(d.raw, "required_selected"), "/required_selected", "select")
    d = check_selected(d, Map.get(d.raw, "required_group_by"), "/required_group_by", "group")

    d =
      d.raw
      |> Map.get("required_group_by")
      |> to_list()
      |> Enum.with_index()
      |> Enum.reduce(d, fn {field, i}, acc ->
        col = resolve(acc, "source", text(field))

        if col != nil and Map.get(col, "selectable") == false and not unread?(col) do
          add(
            acc,
            "field_not_selectable",
            "/required_group_by/#{i}",
            "a group shows its value, and #{field} is not selectable"
          )
        else
          acc
        end
      end)

    page = to_map(Map.get(d.raw, "pagination"))

    d =
      if Values.less?(Map.get(page, "max_limit"), Map.get(page, "default_limit")) do
        add(
          d,
          "invalid_pagination",
          "/pagination/default_limit",
          "default_limit is more than max_limit"
        )
      else
        d
      end

    d = check_ordered(d, Map.get(d.raw, "required_order_by"), "/required_order_by")

    d =
      d.raw
      |> Map.get("required_filters")
      |> to_list()
      |> Enum.with_index()
      |> Enum.reduce(d, fn {filter, i}, acc ->
        at = "/required_filters/#{i}"
        acc = check_filter(acc, "source", filter, at)
        check_filter_values(acc, filter, at, %{}, true)
      end)

    filters_map = to_map(Map.get(d.raw, "filters"))

    d =
      filters_map
      |> sorted_keys()
      |> Enum.reduce(d, fn id, acc ->
        entry = to_map(Map.get(filters_map, id))
        at = "/filters/" <> id
        field = text(Map.get(entry, "field"))
        {acc, _} = shown(acc, field, at <> "/field", "filter")
        col = resolve(acc, "source", field) || %{}
        allowed = str_list(Map.get(col, "comparators"))

        wider? =
          allowed != [] and
            Enum.any?(str_list(Map.get(entry, "comparators")), fn one -> one not in allowed end)

        acc =
          if wider? or Map.get(col, "filterable") == false do
            add(acc, "filter_widens_column", at, "the column allows less than this entry offers")
          else
            acc
          end

        Types.suited(
          acc,
          Map.get(entry, "comparators"),
          Types.kind_of(col),
          field,
          at <> "/comparators"
        )
      end)

    d = check_imports(d)

    retarget = to_map(Map.get(d.raw, "retarget"))
    targets = to_map(Map.get(retarget, "targets"))

    d =
      targets
      |> sorted_keys()
      |> Enum.reduce(d, fn path, acc ->
        at = "/retarget/targets/" <> path
        to = reach(acc, "source", path)

        if to == "" do
          add(acc, "join_path_not_found", at, "#{path} is no path of associations")
        else
          acc =
            if closed?(acc, "source", path) do
              add(acc, "hidden_field_used", at, "an association on the path #{path} is hidden")
            else
              acc
            end

          targets
          |> Map.get(path)
          |> to_map()
          |> Map.get("default_selected")
          |> to_list()
          |> Enum.with_index()
          |> Enum.reduce(acc, fn {entry, i}, a ->
            e_at = "#{at}/default_selected/#{i}"

            show_fn = fn a2, field, f_at ->
              {a2, _} = shows_on(a2, path, field, f_at, "select")
              a2
            end

            if is_list(entry) do
              call(a, to, entry, "select", e_at, e_at <> "/2", show_fn)
            else
              show_fn.(a, text(entry), e_at)
            end
          end)
        end
      end)

    ratios = to_map(Map.get(d.raw, "ratio_measures"))

    ratios
    |> sorted_keys()
    |> Enum.reduce(d, fn id, acc ->
      ratio = to_map(Map.get(ratios, id))

      Enum.reduce(["numerator", "denominator"], acc, fn part, a ->
        field = text(Map.get(to_map(Map.get(ratio, part)), "field"))
        {a, _} = shown(a, field, "/ratio_measures/#{id}/#{part}", "aggregate")
        a
      end)
    end)
  end

  defp check_selected(d, entries, at, place) do
    entries
    |> to_list()
    |> Enum.with_index()
    |> Enum.reduce(d, fn {entry, i}, acc ->
      ptr = "#{at}/#{i}"

      if is_list(entry) do
        call(acc, "source", entry, place, ptr, ptr <> "/2", fn a, field, f_at ->
          {a, _} = shown(a, field, f_at, "select")
          a
        end)
      else
        {acc, _} = shown(acc, text(entry), ptr, place)
        acc
      end
    end)
  end

  defp check_ordered(d, entries, at) do
    entries
    |> to_list()
    |> Enum.with_index()
    |> Enum.reduce(d, fn {entry, i}, acc ->
      check_selected(acc, [Enum.at(to_list(entry), 0)], "#{at}/#{i}", "order")
    end)
  end

  @doc false
  def call(d, from, call_ast, place, at, arguments, show_fn) do
    fn_name = text(Enum.at(call_ast, 1))
    function = to_map_or_nil(Map.get(to_map(Map.get(d.raw, "functions")), fn_name))

    if function == nil do
      add(d, "function_not_found", at, "#{fn_name} is not declared under functions")
    else
      allowed = str_list(Map.get(function, "allowed_in"))

      d =
        if (allowed != [] and place not in allowed) or Map.get(function, "kind") == "table" do
          add(d, "invalid_function_call", at, "#{fn_name} may not stand in #{place}")
        else
          d
        end

      given = to_list(Enum.at(call_ast, 2))

      fits =
        for form <- function_forms(function) do
          for arg <- to_list(Map.get(to_map(form), "args")),
              src = text(Map.get(to_map(arg), "source")),
              src != "tenant" and src != "" do
            {src, text(Map.get(to_map(arg), "type"))}
          end
        end
        |> Enum.filter(fn wanted -> length(wanted) == length(given) end)

      if fits == [] do
        add(d, "invalid_function_call", at, "#{fn_name} does not take #{length(given)} arguments")
      else
        meant = Enum.filter(fits, fn wanted -> typed?(d, from, wanted, given) end)

        if length(meant) > 1 do
          add(
            d,
            "invalid_function_call",
            at,
            "several forms of #{fn_name} fit these arguments, so nothing says which one is meant"
          )
        else
          chosen = List.first(meant) || hd(fits)

          chosen
          |> Enum.with_index()
          |> Enum.reduce(d, fn {{source, kind}, i}, acc ->
            arg_val = Enum.at(given, i)
            arg_at = "#{arguments}/#{i}"

            cond do
              source == "selector" ->
                acc = show_fn.(acc, text(arg_val), arg_at)
                col_type = text(Map.get(resolve(acc, from, text(arg_val)) || %{}, "type"))

                if col_type != "" and not taken_as?(col_type, kind) do
                  add(
                    acc,
                    "value_type_mismatch",
                    arg_at,
                    "#{fn_name} takes #{kind} here, and #{arg_val} is of type #{col_type}"
                  )
                else
                  acc
                end

              arg_val != nil and not (is_list(arg_val) and kind == "array") ->
                case Values.written(kind, arg_val) do
                  {:ok, _} ->
                    acc

                  {:error, wrong} ->
                    add(
                      acc,
                      "value_form",
                      arg_at,
                      "#{arg_val} is no value of type #{kind}: #{wrong}"
                    )
                end

              true ->
                acc
            end
          end)
        end
      end
    end
  end

  defp taken_as?(column, kind) do
    kind == "unknown" or Types.key_kind(column) == Types.key_kind(kind) or
      (Types.is_text?(column) and Types.is_text?(kind))
  end

  defp typed?(d, from, wanted, given) do
    wanted
    |> Enum.zip(given)
    |> Enum.all?(fn {{source, kind}, arg_val} ->
      cond do
        source == "selector" ->
          col_type = text(Map.get(resolve(d, from, text(arg_val)) || %{}, "type"))
          col_type != "" and taken_as?(col_type, kind)

        arg_val != nil and not (is_list(arg_val) and kind == "array") ->
          match?({:ok, _}, Values.written(kind, arg_val))

        true ->
          true
      end
    end)
  end

  @doc false
  def selectors(d, call_ast) when is_list(call_ast) and length(call_ast) == 3 do
    fn_name = text(Enum.at(call_ast, 1))
    given = to_list(Enum.at(call_ast, 2))
    function = to_map(Map.get(to_map(Map.get(d.raw, "functions")), fn_name))

    Enum.flat_map(function_forms(function), fn form ->
      {found, _i} =
        form
        |> to_map()
        |> Map.get("args")
        |> to_list()
        |> Enum.reduce({[], 0}, fn arg, {acc, i} ->
          source = Map.get(to_map(arg), "source")
          acc = if source == "selector", do: acc ++ [text(Enum.at(given, i))], else: acc
          next_i = if source not in ["tenant", "", nil], do: i + 1, else: i
          {acc, next_i}
        end)

      found
    end)
  end

  def selectors(_d, _), do: []

  defp function_forms(function) do
    case to_list(Map.get(function, "overloads")) do
      [] -> [function]
      overloads -> overloads
    end
  end

  # ------------------------------------------------------------------ Filters

  defp check_filter(d, id, filter, at) do
    field_cb = fn acc, path ->
      if resolve(acc, id, path) == nil do
        add(acc, "query_field_not_found", at, "#{path} is no field of this domain")
      else
        acc
      end
    end

    d = Types.fits(d, id, "", filter, at)

    walk_filter(filter, d, field_cb, fields_only(field_cb), fn acc, path, inner ->
      exists_check(acc, id, path, inner, at)
    end)
  end

  defp check_probes(d, way, filter, at) when is_list(filter) and length(filter) >= 2 do
    case Enum.at(filter, 0) do
      op when op in ["and", "or"] ->
        filter
        |> Enum.at(1)
        |> to_list()
        |> Enum.reduce(d, fn child, acc -> check_probes(acc, way, child, at) end)

      "not" ->
        check_probes(d, way, Enum.at(filter, 1), at)

      "exists" ->
        if length(filter) == 3 do
          next_way =
            if way == "",
              do: text(Enum.at(filter, 1)),
              else: way <> "." <> text(Enum.at(filter, 1))

          check_probes(d, next_way, Enum.at(filter, 2), at)
        else
          d
        end

      _ ->
        init_secret = closed?(d, "source", way)
        id = end_table(d, "source", way)

        is_secret = fn path ->
          unread?(resolve(d, id, path)) or closed?(d, id, way_to(path)) or
            hidden_path?(d, way, path)
        end

        {secret?, asked?} =
          walk_filter(
            filter,
            {init_secret, false},
            fn {s, a}, path -> {s or is_secret.(path), a} end,
            fn {s, a}, kind, name ->
              a = a or kind == "param"
              s = if kind == "field", do: s or is_secret.(name), else: s
              {s, a}
            end,
            fn acc, _, _ -> acc end
          )

        if secret? and asked? do
          add(
            d,
            "hidden_field_used",
            at,
            "a caller could find out a hidden field by trying values of the parameter"
          )
        else
          d
        end
    end
  end

  defp check_probes(d, _way, _filter, _at), do: d

  @doc false
  def fixed_filter(d, id, filter, at) do
    d
    |> check_filter(id, filter, at)
    |> check_filter_values(filter, at, %{}, false)
  end

  @doc false
  def exists_check(d, id, path, inner, at) do
    to = reach(d, id, path)

    cond do
      to == "" -> add(d, "join_path_not_found", at, "#{path} is no path of associations")
      inner != nil -> check_filter(d, to, inner, at)
      true -> d
    end
  end

  defp check_filter_values(d, filter, at, parameters, context?) do
    walk_filter(
      filter,
      d,
      fn acc, _ -> acc end,
      fn acc, kind, name ->
        acc =
          if kind == "param" and Map.get(parameters, name) == nil do
            add(acc, "unknown_parameter", at, "#{name} is no parameter here")
          else
            acc
          end

        if kind == "context" and not context? do
          add(
            acc,
            "context_not_allowed",
            at,
            "only required_filters, the where of an association and the if of an action take a value of the host"
          )
        else
          acc
        end
      end,
      fn acc, _path, inner ->
        if inner != nil, do: check_filter_values(acc, inner, at, parameters, context?), else: acc
      end
    )
  end

  # ------------------------------------------------------------------ Writes & Actions

  defp check_sought(d, id, names, at) do
    cols = to_map(Map.get(Map.get(d.tables, id, %{}), "columns"))

    names
    |> Enum.with_index()
    |> Enum.reduce(d, fn {name, i}, acc ->
      if Map.get(to_map(Map.get(cols, name)), "write_only") == true do
        add(
          acc,
          "hidden_field_used",
          "#{at}/#{i}",
          "a caller could find a row by the value of #{name}"
        )
      else
        acc
      end
    end)
  end

  defp check_offers(d, form, at) do
    ask = fn acc, field, ptr ->
      if Map.get(resolve(acc, "source", text(field)) || %{}, "write_only") == true do
        add(acc, "hidden_field_used", ptr, "#{field} is only written, so no page shows it")
      else
        acc
      end
    end

    d = ask.(d, Map.get(form, "offer_if"), at <> "/offer_if")
    d = ask.(d, Map.get(form, "target_field"), at <> "/target_field")

    form
    |> Map.get("row_details")
    |> to_list()
    |> Enum.with_index()
    |> Enum.reduce(d, fn {detail, i}, acc ->
      ask.(acc, Map.get(to_map(detail), "field"), "#{at}/row_details/#{i}/field")
    end)
  end

  defp check_returned(d, "all", _at), do: d

  defp check_returned(d, fields, at) do
    src_cols = to_map(Map.get(Map.get(d.tables, "source", %{}), "columns"))

    fields
    |> str_list()
    |> Enum.with_index()
    |> Enum.reduce(d, fn {field, i}, acc ->
      ptr = "#{at}/#{i}"

      if Map.get(src_cols, field) == nil do
        add(acc, "write_field_not_found", ptr, "the starting table has no column #{field}")
      else
        {acc, _} = shown(acc, field, ptr, "select")
        acc
      end
    end)
  end

  defp check_writes(d) do
    writes = to_map(Map.get(d.raw, "writes"))

    own = fn acc, names, at ->
      Enum.reduce(names, acc, fn name, a ->
        if not stored?(a, "source", name) do
          add(a, "write_field_not_found", at, "the starting table has no stored column #{name}")
        else
          a
        end
      end)
    end

    d =
      Enum.reduce(~w(insert update delete upsert), d, fn operation, acc ->
        settings = to_map(Map.get(writes, operation))
        at = "/writes/" <> operation
        acc = check_returned(acc, Map.get(settings, "returning"), at <> "/returning")

        acc =
          settings
          |> Map.get("conflict_targets")
          |> to_list()
          |> Enum.with_index()
          |> Enum.reduce(acc, fn {target, i}, a ->
            names = str_list(target)
            ptr = "#{at}/conflict_targets/#{i}"
            a = own.(a, names, ptr)
            check_sought(a, "source", names, ptr)
          end)

        case Map.get(settings, "expected_cardinality") do
          [_kind, min_c, max_c] ->
            if Values.less?(max_c, min_c) do
              add(
                acc,
                "invalid_expected_cardinality",
                at <> "/expected_cardinality",
                "the second number is less than the first"
              )
            else
              acc
            end

          _ ->
            acc
        end
      end)

    check_may_leave(
      d,
      Map.get(to_map(Map.get(writes, "update")), "may_leave"),
      "/writes/update/may_leave",
      nil
    )
  end

  defp check_may_leave(d, fields, at, by) do
    limited =
      d.raw
      |> Map.get("required_filters")
      |> to_list()
      |> Enum.reduce(MapSet.new(), fn filter, acc ->
        add_field = fn s, f -> MapSet.put(s, f) end
        walk_filter(filter, acc, add_field, fields_only(add_field), fn s, _, _ -> s end)
      end)

    fields
    |> str_list()
    |> Enum.with_index()
    |> Enum.reduce(d, fn {field, i}, acc ->
      ptr = "#{at}/#{i}"

      cond do
        not MapSet.member?(limited, field) ->
          add(
            acc,
            "may_leave_not_limited",
            ptr,
            "no required filter names #{field} outside an exists"
          )

        by != nil and not sets?(acc, by, "source", field) ->
          add(acc, "may_leave_not_limited", ptr, "the action sets nothing that changes #{field}")

        true ->
          acc
      end
    end)
  end

  @doc false
  def apart(filters) do
    filters
    |> to_list()
    |> Enum.flat_map(fn
      ["and", children] when is_list(children) -> apart(children)
      other -> [other]
    end)
  end

  @doc false
  def given_by(d, action) do
    src_cols =
      d.tables
      |> Map.get("source", %{})
      |> Map.get("columns")
      |> to_map()
      |> Enum.filter(fn {_name, val} -> "update" in host_writes(to_map(val)) end)
      |> Enum.map(&elem(&1, 0))

    parts = [action | Enum.map(to_list(Map.get(action, "cases")), &to_map/1)]

    Enum.reduce(parts, %{"source" => src_cols}, fn one, by ->
      upd_cols = sorted_keys(to_map(Map.get(one, "update")))
      by = Map.update(by, "source", upd_cols, &(&1 ++ upd_cols))

      one
      |> Map.get("collection_patches")
      |> to_map()
      |> Map.values()
      |> Enum.reduce(by, fn patch, acc ->
        target = leads_to(d, "source", text(Map.get(to_map(patch), "target")))
        Map.put(acc, target, ["*"])
      end)
    end)
  end

  @doc false
  def sets?(d, by, id, path) do
    {found?, _asked} = changes?(d, by, id, path, id == "source", MapSet.new())
    found?
  end

  defp changes?(d, by, id, path, own?, asked) do
    key = {id, path, own?}

    if MapSet.member?(asked, key) do
      {false, asked}
    else
      asked = MapSet.put(asked, key)

      case String.split(path, ".", parts: 2) do
        [step, rest] ->
          a = to_map(Map.get(to_map(Map.get(Map.get(d.tables, id, %{}), "associations")), step))
          to = leads_to(d, id, step)

          check_key = fn {found?, ask}, from_id, from_own?, on_map, to_id ->
            Enum.reduce(to_map(on_map), {found?, ask}, fn {here, there}, {f, a_set} ->
              {f1, a_set} =
                if from_id != "" do
                  changes?(d, by, from_id, here, from_own?, a_set)
                else
                  {false, a_set}
                end

              {f2, a_set} = changes?(d, by, to_id, text(there), false, a_set)
              {f or f1 or f2, a_set}
            end)
          end

          check_limit = fn {found?, ask}, to_id, where_list ->
            Enum.reduce(to_list(where_list), {found?, ask}, fn filter, {f, a_set} ->
              {f, a_set} =
                Enum.reduce(fields_of(filter), {f, a_set}, fn field, {f2, as2} ->
                  {f3, as3} = changes?(d, by, to_id, field, false, as2)
                  {f2 or f3, as3}
                end)

              walk_filter(
                filter,
                {f, a_set},
                fn acc, _ -> acc end,
                fn {f2, as2}, kind, name ->
                  if kind == "this" do
                    {f3, as3} = changes?(d, by, id, name, own?, as2)
                    {f2 or f3, as3}
                  else
                    {f2, as2}
                  end
                end,
                fn acc, _, _ -> acc end
              )
            end)
          end

          state = check_key.({false, asked}, id, own?, Map.get(a, "on"), to)

          state =
            case to_map_or_nil(Map.get(a, "through")) do
              nil ->
                state

              through ->
                between = text(Map.get(through, "schema"))

                state
                |> then(&check_key.(&1, id, own?, Map.get(through, "from"), between))
                |> then(&check_key.(&1, between, false, Map.get(through, "to"), to))
                |> then(&check_limit.(&1, between, Map.get(through, "where")))
            end

          {found?, asked} = check_limit.(state, to, Map.get(a, "where"))
          {rest_found?, asked} = changes?(d, by, to, rest, false, asked)
          {found? or rest_found?, asked}

        [_] ->
          computed =
            d.tables
            |> Map.get(id, %{})
            |> Map.get("columns")
            |> to_map()
            |> Map.get(path)
            |> to_map()
            |> Map.get("computed")
            |> to_map_or_nil()

          if computed == nil do
            {path != "" and gives?(d, by, id, path, own?), asked}
          else
            reads = fn {f, a_set}, field ->
              {f2, a_set2} = changes?(d, by, id, field, own?, a_set)
              {f or f2, a_set2}
            end

            if Map.get(computed, "kind") == "association_aggregate" do
              behind = text(Map.get(computed, "association")) <> "."
              state = reads.({false, asked}, behind <> text(Map.get(computed, "field")))

              computed
              |> Map.get("where")
              |> to_list()
              |> Enum.reduce(state, fn filter, st ->
                Enum.reduce(fields_of(filter), st, fn field, st2 ->
                  reads.(st2, behind <> field)
                end)
              end)
            else
              walk_computed(
                computed,
                {false, asked},
                reads,
                fn st, ex_path, inner ->
                  Enum.reduce(fields_of(["exists", ex_path, inner]), st, fn field, st2 ->
                    reads.(st2, field)
                  end)
                end
              )
            end
          end
      end
    end
  end

  defp gives?(_d, by, "source", column, own?) do
    own? and column in Map.get(by, "source", [])
  end

  defp gives?(d, by, id, column, _own?) do
    target_src = text(Map.get(Map.get(d.tables, id, %{}), "source_table"))

    Enum.any?(by, fn {below, cols} ->
      below != "source" and cols != [] and
        same_table?(text(Map.get(Map.get(d.tables, below, %{}), "source_table")), target_src) and
        (hd(cols) == "*" or column in cols)
    end)
  end

  @doc false
  def fields_of(filter) do
    add_field = fn acc, field -> acc ++ [field] end

    walk_filter(
      filter,
      [],
      add_field,
      fields_only(add_field),
      fn acc, path, inner ->
        if inner == nil do
          acc ++ [path <> "."]
        else
          acc ++ Enum.map(fields_of(inner), fn f -> path <> "." <> f end)
        end
      end
    )
  end

  @doc false
  def lifted?(d, filter, leaves, by) do
    check_name = fn named?, field ->
      named? or (field in leaves and sets?(d, by, "source", field))
    end

    named? = walk_filter(filter, false, check_name, fields_only(check_name), fn n, _, _ -> n end)

    named? and
      not Enum.any?(fields_of(filter), fn field ->
        field not in leaves and sets?(d, by, "source", field)
      end)
  end

  defp check_actions(state) do
    actions = to_map(Map.get(state.raw, "actions"))

    actions
    |> sorted_keys()
    |> Enum.reduce(state, fn id, d ->
      action = to_map(Map.get(actions, id))
      at = "/actions/" <> Decode.escape_pointer(id)
      cases = to_list(Map.get(action, "cases"))

      commands =
        if cases == [] do
          [
            %{
              word: "",
              action: action,
              one: nil,
              at: at,
              place: at,
              inputs: to_map(Map.get(action, "inputs"))
            }
          ]
        else
          cases
          |> Enum.with_index()
          |> Enum.map(fn {val, i} ->
            one = to_map(val)
            inputs = Map.merge(to_map(Map.get(action, "inputs")), to_map(Map.get(one, "inputs")))

            %{
              word: "",
              action: action,
              one: one,
              at: at,
              place: "#{at}/cases/#{i}",
              inputs: inputs
            }
          end)
        end

      {commands, word, clear?} =
        Enum.reduce(commands, {[], "", true}, fn cmd, {acc_cmds, cur_word, cur_clear} ->
          base_done = done_words(action)
          own_done = done_words(cmd.one)
          all = base_done ++ own_done
          c = cur_clear and length(base_done) < 2 and length(own_done) < 2 and all != []

          if c do
            first = hd(all)
            last = List.last(all)

            c =
              first == last and (length(all) == 1 or first in @setting) and
                (cur_word == "" or cur_word == first)

            {acc_cmds ++ [%{cmd | word: first}], first, c}
          else
            {acc_cmds ++ [cmd], cur_word, false}
          end
        end)

      if not clear? do
        add(
          d,
          "action_write_unclear",
          at,
          "an action does exactly one of insert, update, upsert, delete, host and events, and its cases do the same one"
        )
      else
        init_existing = word in ["update", "delete", "host"]

        {d, goes, existing?} =
          Enum.reduce(commands, {d, %{}, init_existing}, fn one, {acc, acc_goes, acc_existing} ->
            {acc, own} = check_command(acc, one)

            operation =
              case word do
                "host" ->
                  {host, _} = cmd_part(one, "host")
                  text(Map.get(to_map(host), "counts_as"))

                "events" ->
                  ""

                other ->
                  other
              end

            acc =
              acc
              |> Rules.input_rules(
                id,
                to_map(Map.get(action, "inputs")),
                one.inputs,
                own,
                operation,
                at <> "/inputs"
              )
              |> Rules.input_rules(
                id,
                to_map(Map.get(one.one || %{}, "inputs")),
                one.inputs,
                own,
                operation,
                one.place <> "/inputs"
              )

            case_inputs = to_map(Map.get(one.one || %{}, "inputs"))

            acc_goes =
              Enum.reduce(own, acc_goes, fn {name, cols}, g ->
                if Map.get(case_inputs, name) == nil do
                  Map.update(g, name, cols, &(&1 ++ cols))
                else
                  g
                end
              end)

            acc =
              case_inputs
              |> sorted_keys()
              |> Enum.reduce(acc, fn name, a ->
                ptr = one.place <> "/inputs/" <> Decode.escape_pointer(name)
                inp = to_map(Map.get(one.inputs, name))
                a = check_input_type(a, inp, Map.get(own, name, []), ptr)
                check_input_reference(a, inp, Map.get(own, name, []), ptr)
              end)

            acc_existing =
              case cmd_part(one, "host") do
                {host, _} when host != nil ->
                  counts = Map.get(to_map(host), "counts_as")
                  acc_existing and counts in ["update", "delete"]

                _ ->
                  acc_existing
              end

            {acc, acc_goes, acc_existing}
          end)

        action_inputs = to_map(Map.get(action, "inputs"))

        d =
          action_inputs
          |> sorted_keys()
          |> Enum.reduce(d, fn name, acc ->
            ptr = at <> "/inputs/" <> Decode.escape_pointer(name)
            inp = to_map(Map.get(action_inputs, name))
            acc = check_input_type(acc, inp, Map.get(goes, name, []), ptr)
            check_input_reference(acc, inp, Map.get(goes, name, []), ptr)
          end)

        d = check_offers(d, to_map(Map.get(action, "form")), at <> "/form")

        d =
          if Map.get(action, "groups") != nil and
               (word != "host" or Map.get(action, "targets") == nil) do
            add(
              d,
              "invalid_action_groups",
              at <> "/groups",
              "only a command of the host takes groups, and it needs targets to divide"
            )
          else
            d
          end

        groups_raw = Map.get(to_map(Map.get(action, "groups")), "inputs")
        groups_inputs = to_map(groups_raw)

        d =
          if is_plain_map?(groups_raw) do
            first_cmd = hd(commands)
            all_in = Map.merge(to_map(first_cmd.inputs), groups_inputs)
            {host_part, _} = cmd_part(first_cmd, "host")

            Rules.input_rules(
              d,
              "",
              groups_inputs,
              all_in,
              goes,
              text(Map.get(to_map(host_part), "counts_as")),
              at <> "/groups/inputs"
            )
          else
            d
          end

        d =
          groups_inputs
          |> sorted_keys()
          |> Enum.reduce(d, fn name, acc ->
            check_input_reference(
              acc,
              to_map(Map.get(groups_inputs, name)),
              [],
              at <> "/groups/inputs/" <> Decode.escape_pointer(name)
            )
          end)

        if_list = to_list(Map.get(action, "if"))

        d =
          if_list
          |> Enum.with_index()
          |> Enum.reduce(d, fn {filter, i}, acc ->
            condition(acc, filter, "#{at}/if/#{i}")
          end)

        d =
          if if_list != [] and not existing? do
            add(
              d,
              "action_preconditions_unsupported_operation",
              at <> "/if",
              "if asks about a row that exists, so the action updates or deletes"
            )
          else
            d
          end

        d =
          if Map.get(action, "may_leave") != nil and word != "update" do
            add(
              d,
              "may_leave_not_limited",
              at <> "/may_leave",
              "only an update takes a row out of a required filter"
            )
          else
            check_may_leave(
              d,
              Map.get(action, "may_leave"),
              at <> "/may_leave",
              given_by(d, action)
            )
          end

        targets = to_map(Map.get(action, "targets"))

        d =
          if Map.get(targets, "min") != nil and
               Values.less?(Map.get(targets, "max"), Map.get(targets, "min")) do
            add(d, "invalid_action_targets", at <> "/targets", "max is less than min")
          else
            d
          end

        d =
          if Map.get(action, "targets") != nil and word in ["insert", "upsert"] do
            add(
              d,
              "invalid_action_targets",
              at <> "/targets",
              "an insert or upsert starts from no row"
            )
          else
            d
          end

        src_cols = to_map(Map.get(Map.get(d.tables, "source", %{}), "columns"))

        action
        |> Map.get("confirmation")
        |> to_map()
        |> Map.get("show")
        |> str_list()
        |> Enum.with_index()
        |> Enum.reduce(d, fn {field, i}, acc ->
          col = to_map_or_nil(Map.get(src_cols, field))

          if col == nil or unread?(col) or Map.get(col, "selectable") == false do
            add(
              acc,
              "invalid_action_confirmation",
              "#{at}/confirmation/show/#{i}",
              "#{field} is no field of the starting table that the domain shows"
            )
          else
            acc
          end
        end)
      end
    end)
  end

  defp cmd_part(c, key) do
    if c.one != nil and Map.get(c.one, key) != nil do
      {Map.get(c.one, key), c.place <> "/" <> key}
    else
      {Map.get(c.action, key), c.at <> "/" <> key}
    end
  end

  defp done_words(nil), do: []

  defp done_words(one) do
    Enum.filter(~w(insert update upsert delete host events), fn w -> Map.get(one, w) != nil end)
  end

  defp check_input_type(d, input, columns, at) do
    if Map.get(input, "type") != nil do
      d
    else
      uniform =
        case columns do
          [] ->
            []

          [first | rest] ->
            first_type = column_type(d, "source", first)

            if Enum.all?(rest, fn c -> column_type(d, "source", c) == first_type end),
              do: columns,
              else: []
        end

      if uniform == [] do
        add(
          d,
          "action_input_type_undeclared",
          at,
          "the input goes to no column, or to columns of different types, so it says its type"
        )
      else
        d
      end
    end
  end

  defp check_command(d, c) do
    d = check_inputs(d, to_map(Map.get(c.one || %{}, "when")), c.inputs, c.place <> "/when")

    {host, _} = cmd_part(c, "host")

    d =
      if Map.get(d.raw, "tenants") == "all" and
           (c.word != "host" or Map.get(to_map(host), "counts_as") != nil) do
        add(
          d,
          "tenants_all_writes",
          c.place,
          "a domain over all tenants is only read; write through the tenant's own domain"
        )
      else
        d
      end

    {returning, ret_at} = cmd_part(c, "returning")
    d = check_returned(d, returning, ret_at)

    {target, target_at} = cmd_part(c, "conflict_target")

    d =
      if target != nil != (c.word == "upsert") do
        add(
          d,
          "conflict_target_not_declared",
          c.place,
          "an upsert says by which columns it recognises an existing row, and nothing else has a conflict_target"
        )
      else
        d
      end

    d =
      target
      |> str_list()
      |> Enum.with_index()
      |> Enum.reduce(d, fn {col, i}, acc ->
        if not stored?(acc, "source", col) do
          add(
            acc,
            "write_field_not_found",
            "#{target_at}/#{i}",
            "the starting table has no stored column #{col}"
          )
        else
          acc
        end
      end)

    {patches, patches_at} = cmd_part(c, "collection_patches")

    d =
      if patches != nil and c.word not in @setting do
        add(
          d,
          "action_write_unclear",
          c.place,
          "the rows below are written with an insert, update or upsert"
        )
      else
        d
      end

    patches_map = to_map(patches)
    src_assocs = to_map(Map.get(Map.get(d.tables, "source", %{}), "associations"))

    d =
      patches_map
      |> sorted_keys()
      |> Enum.reduce(d, fn name, acc ->
        patch = to_map(Map.get(patches_map, name))
        p_at = patches_at <> "/" <> Decode.escape_pointer(name)
        target_name = text(Map.get(patch, "target"))

        below = to_map(Map.get(src_assocs, target_name))

        acc =
          cond do
            Map.get(below, "write") == nil ->
              add(
                acc,
                "association_not_writable",
                p_at <> "/target",
                "#{target_name} is no association that may be written"
              )

            Map.get(below, "left_out") == nil and c.word != "insert" ->
              add(
                acc,
                "left_out_undeclared",
                p_at <> "/target",
                "the list may leave out rows below, and left_out of #{target_name} does not say what happens to them"
              )

            true ->
              acc
          end

        from_input = text(Map.get(patch, "from_input"))
        acc = check_inputs(acc, %{from_input => nil}, c.inputs, p_at <> "/from_input")

        place =
          if to_map_or_nil(Map.get(to_map(Map.get(c.one || %{}, "inputs")), from_input)) != nil,
            do: c.place,
            else: c.at

        changes? = c.word != "insert" and "update" in str_list(Map.get(below, "write"))

        check_entries(
          acc,
          leads_to(acc, "source", target_name),
          to_map(Map.get(to_map(Map.get(c.inputs, from_input)), "item")),
          changes?,
          place <> "/inputs/" <> Decode.escape_pointer(from_input) <> "/item"
        )
      end)

    d =
      if c.word == "host" do
        {host_val, _} = cmd_part(c, "host")

        case Map.get(to_map(host_val), "counts_as") do
          counts when counts in ["insert", "upsert"] ->
            if Map.get(c.action, "targets") != nil do
              add(
                d,
                "invalid_action_targets",
                c.at <> "/targets",
                "the command makes rows and says which, so the action has no targets"
              )
            else
              d
            end

          counts when counts in ["update", "delete"] ->
            if Map.get(c.action, "targets") == nil do
              add(
                d,
                "invalid_action_targets",
                c.at,
                "the command writes rows that are there, so the action has targets"
              )
            else
              d
            end

          _ ->
            d
        end
      else
        d
      end

    d =
      if c.word == "events" do
        {events, ev_at} = cmd_part(c, "events")
        events_map = to_map(events)
        declared_events = to_map(Map.get(d.raw, "events"))

        d =
          events_map
          |> Map.get("possible_events")
          |> str_list()
          |> Enum.reduce(d, fn ev, acc ->
            if Map.get(declared_events, ev) == nil do
              add(
                acc,
                "event_not_found",
                ev_at <> "/possible_events",
                "#{ev} is not declared under events"
              )
            else
              acc
            end
          end)

        stream_name = text(Map.get(events_map, "stream_id"))

        d =
          if byte_size(stream_name) > 500 do
            add(
              d,
              "value_form",
              ev_at <> "/stream_id",
              "a stream has a name of at most 500 bytes, and this one has #{byte_size(stream_name)}"
            )
          else
            d
          end

        case Map.get(events_map, "stream_id") do
          ["input", input_name] ->
            check_inputs(d, %{text(input_name) => nil}, c.inputs, ev_at <> "/stream_id")

          ["target" | _] ->
            cond do
              Map.get(c.action, "targets") == nil ->
                add(
                  d,
                  "invalid_action_targets",
                  c.at,
                  "the stream is that of a row, so the action has targets"
                )

              Values.less?(1, Map.get(to_map(Map.get(c.action, "targets")), "max")) ->
                add(
                  d,
                  "invalid_action_targets",
                  c.at <> "/targets",
                  "the stream is that of one row, so max of targets is 1"
                )

              true ->
                d
            end

          _ ->
            d
        end
      else
        d
      end

    if c.word not in @setting do
      {d, %{}}
    else
      action_set = to_map(Map.get(c.action, c.word))

      {set, places} =
        Enum.reduce(action_set, {%{}, %{}}, fn {name, val}, {s, p} ->
          {Map.put(s, name, val),
           Map.put(p, name, c.at <> "/" <> c.word <> "/" <> Decode.escape_pointer(name))}
        end)

      case_set = to_map(Map.get(c.one || %{}, c.word))

      {d, set, places} =
        case_set
        |> sorted_keys()
        |> Enum.reduce({d, set, places}, fn name, {acc, s, p} ->
          ptr = c.place <> "/" <> c.word <> "/" <> Decode.escape_pointer(name)

          acc =
            if Map.get(s, name) != nil do
              add(
                acc,
                "action_write_unclear",
                ptr,
                "the action sets #{name} already, and a case only adds"
              )
            else
              acc
            end

          {acc, Map.put(s, name, Map.get(case_set, name)), Map.put(p, name, ptr)}
        end)

      d =
        if map_size(set) == 0 and c.word != "insert" and patches == nil do
          add(d, "action_write_unclear", c.place, "it sets nothing")
        else
          d
        end

      cols = to_map(Map.get(Map.get(d.tables, "source", %{}), "columns"))
      sc_vals = map_values(scopes(d, "source"))
      pk = str_list(Map.get(Map.get(d.tables, "source", %{}), "primary_key"))

      {d, goes, fixed, empties} =
        set
        |> sorted_keys()
        |> Enum.reduce({d, %{}, %{}, MapSet.new()}, fn name, {acc, g, f, emp} ->
          ptr = Map.get(places, name)
          val = Map.get(set, name)

          if not stored?(acc, "source", name) do
            {add(
               acc,
               "write_field_not_found",
               ptr,
               "the starting table has no stored column #{name}"
             ), g, f, emp}
          else
            acc =
              cond do
                name in sc_vals ->
                  add(
                    acc,
                    "scope_column_written",
                    ptr,
                    "Selecto writes #{name} itself: it says whose the row is"
                  )

                c.word == "update" and name in pk ->
                  add(acc, "primary_key_written", ptr, "a primary key never changes")

                c.word == "update" and
                    (owner_key?(acc, "source", name) or owner_key_elsewhere?(acc, "source", name)) ->
                  add(
                    acc,
                    "scope_column_written",
                    ptr,
                    "#{name} shows which row owns this one, and never changes"
                  )

                true ->
                  acc
              end

            if is_list(val) do
              case val do
                ["null" | _] ->
                  acc =
                    if Map.get(to_map(Map.get(cols, name)), "required") == true do
                      add(
                        acc,
                        "required_never_filled",
                        ptr,
                        "#{name} is required, and the action empties it"
                      )
                    else
                      acc
                    end

                  {acc, g, f, MapSet.put(emp, name)}

                ["input", input_raw | _] ->
                  inp_name = text(input_raw)
                  acc = check_inputs(acc, %{inp_name => nil}, c.inputs, ptr)
                  g = Map.update(g, inp_name, [name], &(&1 ++ [name]))
                  chosen = Map.get(to_map(Map.get(c.one || %{}, "when")), inp_name)
                  f = if chosen != nil, do: Map.put(f, name, chosen), else: f
                  {acc, g, f, emp}

                _ ->
                  {acc, g, f, emp}
              end
            else
              {acc, g, Map.put(f, name, val), emp}
            end
          end
        end)

      d =
        cols
        |> sorted_keys()
        |> Enum.reduce(d, fn name, acc ->
          col = to_map(Map.get(cols, name))

          acc =
            if c.word != "update" and Map.get(col, "required") == true and
                 Map.get(set, name) == nil and
                 Map.get(col, "default") == nil and name not in sc_vals and
                 "insert" not in host_writes(col) do
              add(
                acc,
                "required_never_filled",
                c.place,
                "#{name} is required, and the action inserts a row without it"
              )
            else
              acc
            end

          if c.word == "update" and Map.get(col, "transitions") != nil and
               Map.get(fixed, name) != nil do
            check_transition(
              acc,
              c,
              name,
              to_map(Map.get(col, "transitions")),
              Map.get(fixed, name)
            )
          else
            acc
          end
        end)

      leaves = str_list(Map.get(c.action, "may_leave"))

      d =
        d.raw
        |> Map.get("required_filters")
        |> apart()
        |> Enum.reduce(d, fn filter, acc ->
          if is_list(filter) and length(filter) >= 2 do
            name = text(Enum.at(filter, 1))

            if (Map.get(fixed, name) != nil or MapSet.member?(empties, name)) and
                 excludes?(column_type(acc, "source", name), filter, Map.get(fixed, name)) and
                 (c.word != "update" or name not in leaves) do
              add(
                acc,
                "action_leaves_filter",
                Map.get(places, name),
                "a required filter excludes this value of #{name}, and may_leave does not name it"
              )
            else
              acc
            end
          else
            acc
          end
        end)

      {d, goes}
    end
  end

  defp check_entries(d, id, item, changes?, at) do
    assocs = to_map(Map.get(Map.get(d.tables, id, %{}), "associations"))
    cols = to_map(Map.get(Map.get(d.tables, id, %{}), "columns"))

    item
    |> sorted_keys()
    |> Enum.reduce(d, fn name, acc ->
      field = to_map(Map.get(item, name))
      f_at = at <> "/" <> Decode.escape_pointer(name)

      case to_map_or_nil(Map.get(assocs, name)) do
        nil ->
          if Map.get(field, "type") == nil and Map.get(field, "refers_to") != nil do
            col = to_map_or_nil(Map.get(cols, name))

            check_names(
              acc,
              Types.kind_of(col),
              Map.get(field, "refers_to"),
              f_at <> "/refers_to"
            )
          else
            acc
          end

        below ->
          cond do
            Map.get(below, "write") == nil ->
              add(
                acc,
                "association_not_writable",
                f_at,
                "#{name} is no association that may be written"
              )

            Map.get(field, "type") != "collection" ->
              add(
                acc,
                "action_input_type_undeclared",
                f_at,
                "#{name} holds rows below the entry, so it is a collection"
              )

            true ->
              acc =
                if changes? and Map.get(below, "left_out") == nil do
                  add(
                    acc,
                    "left_out_undeclared",
                    f_at,
                    "the list may leave out rows below, and left_out of #{name} does not say what happens to them"
                  )
                else
                  acc
                end

              check_entries(
                acc,
                leads_to(acc, id, name),
                to_map(Map.get(field, "item")),
                changes? and "update" in str_list(Map.get(below, "write")),
                f_at <> "/item"
              )
          end
      end
    end)
  end

  defp excludes?(kind, filter, value) do
    same = fn other -> Values.alike?(kind, value, other) end

    case Enum.at(filter, 0) do
      "is_null" ->
        value != nil

      "not_null" ->
        value == nil

      op when op in ["eq", "in"] ->
        {states, known?} = allows(filter)
        value == nil or (known? and not Enum.any?(states, same))

      op when op in ["ne", "not_in"] ->
        third = Enum.at(filter, 2)
        is_l = is_list(third)

        states =
          cond do
            op == "ne" and not is_l -> Enum.drop(filter, 2)
            op == "ne" and is_l -> []
            is_l and length(third) == 2 and Enum.at(third, 0) in ["context", "param"] -> []
            is_l -> third
            true -> []
          end

        value == nil or Enum.any?(states, same)

      _ ->
        value == nil
    end
  end

  defp allows(filter) do
    third = Enum.at(filter, 2)
    is_l = is_list(third)

    cond do
      Enum.at(filter, 0) == "eq" and not is_l ->
        {Enum.drop(filter, 2), true}

      Enum.at(filter, 0) == "in" and is_l and
        not (length(third) == 2 and Enum.at(third, 0) in ["context", "param"]) and
          not Enum.any?(third, &is_list/1) ->
        {third, true}

      true ->
        {[], false}
    end
  end

  defp check_transition(d, c, name, steps, to) do
    kind = column_type(d, "source", name)

    leads? = fn state ->
      if Values.alike?(kind, Values.keyed(kind, state), to) do
        true
      else
        steps
        |> sorted_keys()
        |> Enum.any?(fn from_key ->
          Values.alike?(kind, Values.keyed(kind, from_key), Values.keyed(kind, state)) and
            Enum.any?(to_list(Map.get(steps, from_key)), fn next ->
              Values.alike?(kind, next, to)
            end)
        end)
      end
    end

    {named?, from_states} =
      c.action
      |> Map.get("if")
      |> to_list()
      |> Enum.reduce({false, []}, fn filter, {n?, cur} ->
        if is_list(filter) and length(filter) == 3 and Enum.at(filter, 1) == name do
          case allows(filter) do
            {states, true} ->
              next =
                if n? do
                  Enum.filter(states, fn st ->
                    Enum.any?(cur, fn one -> Values.alike?(kind, one, st) end)
                  end)
                else
                  states
                end

              {true, next}

            _ ->
              {n?, cur}
          end
        else
          {n?, cur}
        end
      end)

    d =
      Enum.reduce(from_states, d, fn st, acc ->
        if not leads?.(format_scalar(st)) do
          add(acc, "transition_not_declared", c.place, "#{name} has no step from #{st} to #{to}")
        else
          acc
        end
      end)

    if not named? and not Enum.any?(sorted_keys(steps), leads?) do
      add(d, "transition_not_declared", c.place, "#{name} has no step to #{to}")
    else
      d
    end
  end

  defp permits?(d, operation, column) do
    write =
      d.tables
      |> Map.get("source", %{})
      |> Map.get("columns")
      |> to_map()
      |> Map.get(column)
      |> to_map()
      |> Map.get("write")
      |> str_list()

    insert? = "insert" in write
    update? = "update" in write or "fill" in write

    (operation == "insert" and insert?) or (operation == "update" and update?) or
      (operation == "upsert" and insert?)
  end

  defp check_inputs(d, used, declared, at) do
    used
    |> sorted_keys()
    |> Enum.reduce(d, fn name, acc ->
      if Map.get(declared, name) == nil do
        add(acc, "action_input_not_found", at, "#{name} is no input of the action")
      else
        acc
      end
    end)
  end

  # ------------------------------------------------------------------ Functions, Library, References

  defp check_functions(state) do
    functions = to_map(Map.get(state.raw, "functions"))
    all_sc = all_scopes(state)

    functions
    |> sorted_keys()
    |> Enum.reduce(state, fn id, d ->
      function = to_map(Map.get(functions, id))
      at = "/functions/" <> id
      forms_list = function_forms(function)

      d =
        Enum.reduce_while(forms_list, d, fn form, acc ->
          given =
            form
            |> to_map()
            |> Map.get("args")
            |> to_list()
            |> Enum.reduce(%{}, fn arg, g ->
              src = Map.get(to_map(arg), "source")

              cond do
                is_map(src) and text(Map.get(src, "scope")) != "" ->
                  Map.update(g, text(Map.get(src, "scope")), 1, &(&1 + 1))

                src == "tenant" ->
                  Map.update(g, "tenant", 1, &(&1 + 1))

                true ->
                  g
              end
            end)

          cond do
            Map.get(function, "reads") != "tenanted" ->
              acc =
                if map_size(given) > 0 do
                  add(
                    acc,
                    "function_tenant_undeclared",
                    at,
                    "only a function that reads tenants' tables is given the tenant or a scope"
                  )
                else
                  acc
                end

              {:cont, acc}

            Map.get(acc.raw, "tenants") == "all" ->
              {:halt,
               add(
                 acc,
                 "tenants_all_unpaired",
                 at,
                 "over all tenants there is no tenant to give to the function"
               )}

            shared?(acc, "source") ->
              {:halt,
               add(
                 acc,
                 "shared_to_tenant",
                 at,
                 "the domain starts on a table that all tenants share, and the function reads those of one"
               )}

            true ->
              acc =
                given
                |> sorted_keys()
                |> Enum.reduce(acc, fn scope, a ->
                  a =
                    if Map.get(given, scope) > 1 do
                      add(
                        a,
                        "function_tenant_undeclared",
                        at,
                        "the function takes the scope #{scope} twice"
                      )
                    else
                      a
                    end

                  if scope not in all_sc do
                    add(a, "function_tenant_undeclared", at, "no table names a scope #{scope}")
                  else
                    a
                  end
                end)

              acc =
                Enum.reduce(all_sc, acc, fn scope, a ->
                  if Map.get(given, scope, 0) == 0 do
                    add(
                      a,
                      "function_tenant_undeclared",
                      at,
                      "a function that reads tenants' tables takes each scope of the domain once, and nothing gives this one #{scope}"
                    )
                  else
                    a
                  end
                end)

              {:cont, acc}
          end
        end)

      {d, _taken} =
        Enum.reduce(forms_list, {d, MapSet.new()}, fn form, {acc, taken} ->
          types =
            for arg <- to_list(Map.get(to_map(form), "args")),
                src = text(Map.get(to_map(arg), "source")),
                src != "tenant" and src != "" do
              inspect(Map.get(to_map(arg), "type"))
            end

          key = Enum.join(types, " ")

          if MapSet.member?(taken, key) do
            {add(
               acc,
               "function_forms_alike",
               "/functions/" <> id <> "/overloads",
               "two forms take arguments of the same types, so a call fits both"
             ), taken}
          else
            {acc, MapSet.put(taken, key)}
          end
        end)

      d
    end)
  end

  defp all_scopes(d) do
    names =
      Enum.reduce(ids(d), ["tenant"], fn id, acc ->
        acc ++ sorted_keys(scopes(d, id))
      end)

    names |> Enum.sort() |> Enum.uniq()
  end

  defp check_library(state) do
    library = to_map(Map.get(state.raw, "query_library"))
    root = "/query_library/"

    known = fn d, section, name, at ->
      if Map.get(to_map(Map.get(library, section)), name) == nil do
        add(
          d,
          "query_library_not_found",
          at,
          "there is no #{String.trim_trailing(section, "s")} #{name}"
        )
      else
        d
      end
    end

    segments = to_map(Map.get(library, "segments"))

    {d, seg_graph} =
      segments
      |> sorted_keys()
      |> Enum.reduce({state, %{}}, fn id, {d, g} ->
        segment = to_map(Map.get(segments, id))
        at = root <> "segments/" <> id

        d =
          segment
          |> Map.get("filters")
          |> to_list()
          |> Enum.with_index()
          |> Enum.reduce(d, fn {filter, i}, acc ->
            ptr = "#{at}/filters/#{i}"
            acc = check_filter(acc, "source", filter, ptr)

            acc =
              check_filter_values(acc, filter, ptr, to_map(Map.get(segment, "parameters")), false)

            acc = check_probes(acc, "", filter, ptr)

            Types.parameter_types(
              acc,
              "source",
              filter,
              ptr,
              to_map(Map.get(segment, "parameters"))
            )
          end)

        uses =
          str_list(Map.get(segment, "segments")) ++
            Enum.flat_map(to_list(Map.get(segment, "segment_groups")), fn grp ->
              str_list(Map.get(to_map(grp), "segments"))
            end)

        d = Enum.reduce(uses, d, fn name, acc -> known.(acc, "segments", name, at) end)
        {d, Map.put(g, id, uses)}
      end)

    projections = to_map(Map.get(library, "projections"))

    {d, proj_graph} =
      projections
      |> sorted_keys()
      |> Enum.reduce({d, %{}}, fn id, {d, g} ->
        proj = to_map(Map.get(projections, id))
        at = root <> "projections/" <> id
        d = check_selected(d, Map.get(proj, "fields"), at <> "/fields", "select")

        d =
          check_branches(
            d,
            "source",
            "",
            to_list(Map.get(proj, "associations")),
            at <> "/associations"
          )

        uses = str_list(Map.get(proj, "projections"))
        d = Enum.reduce(uses, d, fn name, acc -> known.(acc, "projections", name, at) end)
        {d, Map.put(g, id, uses)}
      end)

    d =
      Enum.reduce([{"segments", seg_graph}, {"projections", proj_graph}], d, fn {section, graph},
                                                                                acc ->
        graph
        |> sorted_keys()
        |> Enum.reduce(acc, fn id, a ->
          if circular?(graph, id) do
            add(a, "query_library_cycle", root <> section <> "/" <> id, "#{id} contains itself")
          else
            a
          end
        end)
      end)

    orderings = to_map(Map.get(library, "orderings"))

    d =
      orderings
      |> sorted_keys()
      |> Enum.reduce(d, fn id, acc ->
        check_ordered(
          acc,
          Map.get(to_map(Map.get(orderings, id)), "order_by"),
          root <> "orderings/" <> id <> "/order_by"
        )
      end)

    views = to_map(Map.get(library, "views"))

    d =
      views
      |> sorted_keys()
      |> Enum.reduce(d, fn id, acc ->
        view = to_map(Map.get(views, id))
        at = root <> "views/" <> id

        acc =
          Enum.reduce(str_list(Map.get(view, "segments")), acc, fn name, a ->
            known.(a, "segments", name, at <> "/segments")
          end)

        acc =
          if Map.get(view, "projection") != nil,
            do:
              known.(acc, "projections", text(Map.get(view, "projection")), at <> "/projection"),
            else: acc

        if Map.get(view, "ordering") != nil,
          do: known.(acc, "orderings", text(Map.get(view, "ordering")), at <> "/ordering"),
          else: acc
      end)

    picker_groups = to_map(Map.get(library, "segment_picker_groups"))

    picker_groups
    |> sorted_keys()
    |> Enum.reduce(d, fn id, acc ->
      picker_groups
      |> Map.get(id)
      |> to_map()
      |> Map.get("choices")
      |> to_list()
      |> Enum.reduce(acc, fn choice, a ->
        known.(
          a,
          "segments",
          text(Map.get(to_map(choice), "segment")),
          root <> "segment_picker_groups/" <> id <> "/choices"
        )
      end)
    end)
  end

  defp check_branches(d, id, way, branches, at) do
    branches
    |> Enum.with_index()
    |> Enum.reduce(d, fn {entry, i}, acc ->
      branch = to_map(entry)
      ptr = "#{at}/#{i}"
      name = text(Map.get(branch, "name"))
      to = leads_to(acc, id, name)

      cond do
        to == "" ->
          add(acc, "association_target_not_found", ptr, "#{id} has no association #{name}")

        closed?(acc, id, name) ->
          add(acc, "hidden_field_used", ptr, "the association #{name} is hidden")

        true ->
          path = if way == "", do: name, else: way <> "." <> name

          if reach(acc, "source", path) == "" do
            add(acc, "join_path_not_found", ptr, "the path takes #{name} twice")
          else
            acc =
              branch
              |> Map.get("fields")
              |> str_list()
              |> Enum.with_index()
              |> Enum.reduce(acc, fn {field, j}, a ->
                f_at = "#{ptr}/fields/#{j}"
                {a, ok?} = shows_in(a, to, field, f_at, "select")

                if ok? and hidden_path?(a, path, field) do
                  add(a, "hidden_field_used", f_at, "#{field} is hidden on this path")
                else
                  a
                end
              end)

            check_branches(
              acc,
              to,
              path,
              to_list(Map.get(branch, "associations")),
              ptr <> "/associations"
            )
          end
      end
    end)
  end

  defp circular?(graph, start) do
    {found?, _seen} = visit_cycle(graph, start, start, MapSet.new([], & &1))
    found?
  end

  defp visit_cycle(graph, cur, start, seen) do
    Enum.reduce_while(Map.get(graph, cur, []), {false, seen}, fn next, {_, acc_seen} ->
      cond do
        next == start ->
          {:halt, {true, acc_seen}}

        MapSet.member?(acc_seen, next) ->
          {:cont, {false, acc_seen}}

        true ->
          case visit_cycle(graph, next, start, MapSet.put(acc_seen, next)) do
            {true, s2} -> {:halt, {true, s2}}
            {false, s2} -> {:cont, {false, s2}}
          end
      end
    end)
  end

  @plain_ref_keys MapSet.new(~w(on from to where set when rows values default))

  defp check_references(state) do
    Enum.reduce(~w(source schemas filters functions actions published_views), state, fn section,
                                                                                        d ->
      walk_references(d, Map.get(d.raw, section), "/" <> section)
    end)
  end

  defp walk_references(d, value, at) when is_map(value) and not is_struct(value) do
    caps = to_map(Map.get(d.raw, "capabilities"))

    value
    |> sorted_keys()
    |> Enum.reduce(d, fn key, acc ->
      entry = Map.get(value, key)

      acc =
        if key == "capability" and is_binary(entry) and Map.get(caps, entry) == nil do
          add(acc, "capability_not_found", at <> "/" <> key, "capabilities has no entry #{entry}")
        else
          acc
        end

      skip_action_write? =
        String.starts_with?(at, "/actions/") and key in @setting and
          not String.ends_with?(at, "/inputs")

      should_walk? =
        not skip_action_write? and
          (not MapSet.member?(@plain_ref_keys, key) or
             String.ends_with?(at, "/columns") or
             String.ends_with?(at, "/associations") or
             String.ends_with?(at, "/inputs") or
             at == "/actions" or
             (key == "to" and is_map(Map.get(to_map(entry), "columns"))))

      if should_walk? do
        walk_references(acc, entry, at <> "/" <> key)
      else
        acc
      end
    end)
  end

  defp walk_references(d, value, at) when is_list(value) do
    if value != [] and is_binary(hd(value)) do
      d
    else
      value
      |> Enum.with_index()
      |> Enum.reduce(d, fn {entry, i}, acc -> walk_references(acc, entry, "#{at}/#{i}") end)
    end
  end

  defp walk_references(d, _value, _at), do: d

  # ------------------------------------------------------------------ Filter & Value Walkers

  @doc false
  def walk_filter(filter, acc, field_cb, operand_cb, exists_cb)
      when is_list(filter) and length(filter) >= 1 do
    case Enum.at(filter, 0) do
      op when op in ["and", "or"] ->
        filter
        |> Enum.at(1)
        |> to_list()
        |> Enum.reduce(acc, fn child, a ->
          walk_filter(child, a, field_cb, operand_cb, exists_cb)
        end)

      "not" ->
        walk_filter(Enum.at(filter, 1), acc, field_cb, operand_cb, exists_cb)

      "exists" ->
        inner = if length(filter) == 3, do: Enum.at(filter, 2), else: nil
        exists_cb.(acc, text(Enum.at(filter, 1)), inner)

      op when op in ["array_contains", "array_contained", "array_overlap", "json_contains"] ->
        acc = field_cb.(acc, text(Enum.at(filter, 1)))
        third = Enum.at(filter, 2)

        case handed(third) do
          {name, true} -> operand_cb.(acc, text(Enum.at(third, 0)), name)
          _ -> acc
        end

      op ->
        acc = field_cb.(acc, text(Enum.at(filter, 1)))
        rest = Enum.drop(filter, 2)

        rest =
          if op in ["in", "not_in"] do
            third = Enum.at(filter, 2)

            case handed(third) do
              {_, true} -> rest
              _ -> to_list(third)
            end
          else
            rest
          end

        Enum.reduce(rest, acc, fn val, a ->
          if is_list(val) do
            operand_cb.(a, text(Enum.at(val, 0)), text(Enum.at(val, 1)))
          else
            a
          end
        end)
    end
  end

  def walk_filter(_filter, acc, _field_cb, _operand_cb, _exists_cb), do: acc

  @doc false
  def handed([kind, name]) when kind in ["param", "context"] and is_binary(name), do: {name, true}
  def handed(_), do: {"", false}

  @doc false
  def walk_value(value, acc, field_cb, exists_cb) when is_list(value) and length(value) >= 1 do
    case Enum.at(value, 0) do
      op when op in ["literal", "now"] ->
        acc

      op when op in ["field", "json_text"] ->
        field_cb.(acc, text(Enum.at(value, 1)))

      "case" ->
        value
        |> Enum.drop(1)
        |> Enum.reduce(acc, fn branch, a ->
          pair = to_list(branch)

          a =
            if Enum.at(pair, 0) != "else" do
              walk_filter(Enum.at(pair, 0), a, field_cb, fields_only(field_cb), exists_cb)
            else
              a
            end

          walk_value(Enum.at(pair, 1), a, field_cb, exists_cb)
        end)

      _ ->
        value
        |> Enum.drop(1)
        |> Enum.reduce(acc, fn entry, a -> walk_value(entry, a, field_cb, exists_cb) end)
    end
  end

  def walk_value(_value, acc, _field_cb, _exists_cb), do: acc

  # ------------------------------------------------------------------ Data Rules Contract Validation

  @doc false
  def validate_data_rules_contract(val) when is_map(val) do
    cond do
      not only_keys?(val, ~w(schema definitions normalizers bindings)) or
          text(Map.get(val, "schema")) != "selecto.data_rules.v1" ->
        {:error, "data-rules contract envelope is invalid"}

      not is_plain_map?(Map.get(val, "definitions")) ->
        {:error, "data-rules definitions must be an object"}

      not is_plain_map?(Map.get(val, "normalizers")) ->
        {:error, "data-rules normalizers must be an object"}

      not is_plain_map?(Map.get(val, "bindings")) ->
        {:error, "data-rules bindings must be an object"}

      true ->
        defs = val["definitions"]
        norms = val["normalizers"]
        binds = val["bindings"]

        with :ok <- validate_rule_defs(defs),
             :ok <- validate_rule_norms(norms) do
          validate_rule_binds(binds, defs, norms)
        end
    end
  end

  def validate_data_rules_contract(_), do: {:error, "data-rules contract envelope is invalid"}

  defp validate_rule_defs(defs) do
    defs
    |> sorted_keys()
    |> Enum.reduce_while(:ok, fn id, :ok ->
      e = Map.get(defs, id)

      cond do
        id == "" or not is_plain_map?(e) or not only_keys?(e, ~w(version test message)) or
            not valid_rule_version?(Map.get(e, "version")) ->
          {:halt, {:error, "data-rules definition \"#{id}\" is invalid"}}

        not is_plain_map?(Map.get(e, "test")) ->
          {:halt, {:error, "data-rules definition \"#{id}\" test must be an object"}}

        true ->
          case validate_rule_test(Map.get(e, "test"), 0) do
            :ok -> {:cont, :ok}
            {:error, msg} -> {:halt, {:error, "data-rules definition \"#{id}\": #{msg}"}}
          end
      end
    end)
  end

  defp validate_rule_norms(norms) do
    norms
    |> sorted_keys()
    |> Enum.reduce_while(:ok, fn id, :ok ->
      e = Map.get(norms, id)

      cond do
        id == "" or not is_plain_map?(e) or not only_keys?(e, ~w(version steps)) or
            not valid_rule_version?(Map.get(e, "version")) ->
          {:halt, {:error, "data-rules normalizer \"#{id}\" is invalid"}}

        not is_list(Map.get(e, "steps")) or Map.get(e, "steps") == [] ->
          {:halt, {:error, "data-rules normalizer \"#{id}\" steps are invalid"}}

        true ->
          bad_step =
            e["steps"]
            |> Enum.with_index()
            |> Enum.find(fn {s, _i} ->
              not is_plain_map?(s) or not only_keys?(s, ~w(op profile)) or
                text(Map.get(s, "op")) == ""
            end)

          case bad_step do
            nil -> {:cont, :ok}
            {_, i} -> {:halt, {:error, "data-rules normalizer \"#{id}\" step #{i} is invalid"}}
          end
      end
    end)
  end

  defp validate_rule_binds(binds, defs, norms) do
    binds
    |> sorted_keys()
    |> Enum.reduce_while(:ok, fn id, :ok ->
      e = Map.get(binds, id)

      cond do
        id == "" or not is_plain_map?(e) or
            not only_keys?(e, ~w(subject operations rule normalizer condition enforcement)) ->
          {:halt, {:error, "data-rules binding \"#{id}\" is invalid"}}

        true ->
          sub = Map.get(e, "subject")
          scope = if is_plain_map?(sub), do: text(Map.get(sub, "scope")), else: ""
          path = if is_plain_map?(sub), do: Map.get(sub, "path"), else: nil
          act = if is_plain_map?(sub), do: text(Map.get(sub, "action")), else: ""

          cond do
            not is_plain_map?(sub) or not only_keys?(sub, ~w(scope path action)) ->
              {:halt, {:error, "data-rules binding \"#{id}\": subject is invalid"}}

            scope not in ~w(input action_input candidate transaction evidence) ->
              {:halt, {:error, "data-rules binding \"#{id}\": subject scope is invalid"}}

            not is_list(path) or path == [] or
                Enum.any?(path, fn p -> not is_binary(p) or p == "" end) ->
              {:halt, {:error, "data-rules binding \"#{id}\": subject path is invalid"}}

            scope == "action_input" != (act != "") ->
              {:halt,
               {:error, "data-rules binding \"#{id}\": action is required only for action_input"}}

            true ->
              with :ok <-
                     check_rule_ref(Map.get(e, "rule"), defs, "data-rules binding \"#{id}\" rule"),
                   :ok <-
                     if(Map.has_key?(e, "normalizer"),
                       do:
                         check_rule_ref(
                           Map.get(e, "normalizer"),
                           norms,
                           "data-rules binding \"#{id}\" normalizer"
                         ),
                       else: :ok
                     ),
                   :ok <-
                     if(Map.has_key?(e, "condition"),
                       do: validate_binding_condition(Map.get(e, "condition"), id),
                       else: :ok
                     ) do
                {:cont, :ok}
              else
                error -> {:halt, error}
              end
          end
      end
    end)
  end

  defp check_rule_ref(ref, reg, label) do
    if not is_plain_map?(ref) or not only_keys?(ref, ~w(id version)) do
      {:error, "#{label}: reference is invalid"}
    else
      rid = text(Map.get(ref, "id"))
      entry = Map.get(reg, rid)

      if rid != "" and is_plain_map?(entry) and valid_rule_version?(Map.get(ref, "version")) and
           Decode.json_equal?(Map.get(ref, "version"), Map.get(entry, "version")) do
        :ok
      else
        {:error, "#{label}: reference does not resolve by id and version"}
      end
    end
  end

  defp validate_binding_condition(cond_test, id) do
    if not is_plain_map?(cond_test) do
      {:error, "data-rules binding \"#{id}\" condition is invalid"}
    else
      case validate_rule_test(cond_test, 0) do
        :ok -> :ok
        {:error, msg} -> {:error, "data-rules binding \"#{id}\" condition: #{msg}"}
      end
    end
  end

  defp validate_rule_test(_test, depth) when depth > 16, do: {:error, "rule AST exceeds depth 16"}

  defp validate_rule_test(test, depth) when is_map(test) and not is_struct(test) do
    op = text(Map.get(test, "op"))

    cond do
      not MapSet.member?(@data_rule_ops, op) ->
        {:error, "unsupported rule operator \"#{op}\""}

      op in ["all", "any"] ->
        children = Map.get(test, "rules")

        cond do
          not only_keys?(test, ~w(op rules)) ->
            {:error, "#{op} contains unknown members"}

          not is_list(children) or children == [] ->
            {:error, "#{op} requires child rules"}

          true ->
            Enum.reduce_while(children, :ok, fn c, :ok ->
              if not is_plain_map?(c) do
                {:halt, {:error, "#{op} child must be an object"}}
              else
                case validate_rule_test(c, depth + 1) do
                  :ok -> {:cont, :ok}
                  err -> {:halt, err}
                end
              end
            end)
        end

      op in ["value.compare_path", "path.test"] ->
        path = Map.get(test, "path")

        if not is_list(path) or path == [] or
             Enum.any?(path, fn p -> not is_binary(p) or p == "" end) do
          {:error, "invalid related semantic path"}
        else
          if op == "value.compare_path" do
            cmp = text(Map.get(test, "comparison"))

            if only_keys?(test, ~w(op path comparison)) and cmp in ~w(eq neq gt gte lt lte) do
              :ok
            else
              {:error, "invalid related comparison"}
            end
          else
            cond do
              not only_keys?(test, ~w(op path test)) ->
                {:error, "path.test contains unknown members"}

              not is_plain_map?(Map.get(test, "test")) ->
                {:error, "path.test requires a child test"}

              true ->
                validate_rule_test(Map.get(test, "test"), depth + 1)
            end
          end
        end

      op == "not" ->
        cond do
          not only_keys?(test, ~w(op rule)) ->
            {:error, "not contains unknown members"}

          not is_plain_map?(Map.get(test, "rule")) ->
            {:error, "not requires a child rule"}

          true ->
            validate_rule_test(Map.get(test, "rule"), depth + 1)
        end

      true ->
        :ok
    end
  end

  defp validate_rule_test(_, _), do: {:error, "rule test must be an object"}

  defp valid_rule_version?(v) do
    digits =
      cond do
        is_integer(v) -> Integer.to_string(v)
        Decode.json_number?(v) -> Decode.number_raw(v)
        is_binary(v) -> v
        true -> ""
      end

    byte_size(digits) <= 4096 and Regex.match?(~r/\A[1-9][0-9]*\z/, digits)
  end

  defp only_keys?(map, allowed), do: Enum.all?(Map.keys(map), &(&1 in allowed))
  defp is_plain_map?(v), do: is_map(v) and not is_struct(v)

  # ------------------------------------------------------------------ Small Helpers

  @doc false
  def table_pointer("source"), do: "/source"
  def table_pointer("source/" <> _ = id), do: "/" <> id
  def table_pointer(id), do: "/schemas/" <> id

  defp pointer_name(pointer), do: pointer |> String.split("/") |> List.last()

  @doc false
  def str_list(v) when is_binary(v), do: [v]

  def str_list(v) when is_list(v) do
    Enum.filter(v, &is_binary/1)
  end

  def str_list(_), do: []

  @doc false
  def map_values(map) when is_map(map) do
    map |> Map.values() |> Enum.map(&text/1) |> Enum.sort()
  end

  def map_values(_), do: []

  @doc false
  def brief(value) do
    encoded =
      try do
        Jason.encode!(value)
      rescue
        _ -> inspect(value)
      end

    if String.length(encoded) > 80 do
      String.slice(encoded, 0, 80) <> "..."
    else
      encoded
    end
  end

  defp format_scalar(v) when is_binary(v), do: v
  defp format_scalar(v) when is_integer(v), do: Integer.to_string(v)
  defp format_scalar(v) when is_float(v), do: :erlang.float_to_binary(v, [:short])
  defp format_scalar(v) when is_boolean(v), do: Atom.to_string(v)
  defp format_scalar(%Decode.Number{raw: raw}), do: raw
  defp format_scalar(v), do: inspect(v)

  defp finding_wire(%{code: code, pointer: pointer, message: message}) do
    %{"code" => code, "pointer" => pointer, "message" => message}
  end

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
