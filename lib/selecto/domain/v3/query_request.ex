defmodule Selecto.Domain.V3.QueryRequest do
  @moduledoc false

  # What a query may say, checked as a whole before the database is asked. A caller names the
  # columns that the domain declares and opens, by their full path. Anything else is refused.
  # Nothing that the caller sent is dropped.

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Derived

  @keys ~w(select filters order_by group_by rollup limit projection view ordering retarget)
  @aggregates ~w(count sum min max avg)
  @compared ~w(eq ne neq lt lte gt gte)
  @texts ~w(text_contains_ci text_contains starts_with_ci starts_with ends_with_ci ends_with ilike like)
  @directions ~w(asc desc asc_nulls_first asc_nulls_last desc_nulls_first desc_nulls_last)

  @not_read {"not_read", "field is not readable"}

  @doc "Refuses a request that says something else than what the domain opens to this caller."
  def check(d, v3, caller, ask) do
    with :ok <- check_keys(ask),
         :ok <- check_limit(v3, ask),
         :ok <- check_named(v3, ask),
         :ok <- check_retarget(d, v3, ask),
         :ok <- each(list(ask["select"]), &check_select/1),
         :ok <- check_groups(v3, ask),
         :ok <- each(list(ask["order_by"]), &check_order/1),
         :ok <- each(list(ask["filters"]), &check_filter/1),
         do: check_fields(d, v3, caller, ask)
  end

  @doc """
  What `key` of the domain, such as `required_selected`, adds to this query. With a retarget it is
  what lies at the target or behind it.
  """
  def required(v3, key, ask) do
    target = ask["retarget"]

    if target in [nil, ""],
      do: list(v3[key]),
      else:
        Enum.filter(list(v3[key]), &(is_binary(&1) and String.starts_with?(&1, target <> ".")))
  end

  @doc "The groups of the query: those of the domain, and then those of the caller."
  def groups(v3, ask),
    do: Enum.uniq(required(v3, "required_group_by", ask) ++ list(ask["group_by"]))

  @doc """
  Refuses what the query shows, once `select` and `group_by` have what the domain gives them, if
  these do not fit each other or the retarget.
  """
  def check_shown(v3, ask) do
    groups = list(ask["group_by"])
    {fields, others} = Enum.split_with(list(ask["select"]), &is_binary/1)
    aggregated = for %{"field" => field} when field not in [nil, ""] <- others, do: field

    cond do
      fields == [] and others == [] ->
        refuse({"no_field", "query names no fields"})

      not Enum.all?(others, &object?/1) or not Enum.all?(groups, &is_binary/1) or
          Enum.any?(list(v3["required_order_by"]), &is_list(List.first(list(&1)))) ->
        unsupported("this function does not show the call of a function")

      groups != [] and fields -- groups != [] ->
        refuse({"no_group", "a grouped query shows its groups and aggregates"})

      groups == [] and fields != [] and others != [] ->
        refuse({"no_group", "a query that shows a field beside an aggregate needs a group"})

      groups != [] and ask["retarget"] not in [nil, ""] ->
        unsupported("this function builds no groups with a retarget")

      true ->
        each(fields ++ aggregated, &at_target(ask["retarget"], &1))
    end
  end

  # ------------------------------------------------------------------ Form

  defp check_keys(ask) do
    cond do
      not object?(ask) or Map.keys(ask) -- @keys != [] ->
        invalid("a query has the members #{Enum.join(@keys, ", ")}")

      not Enum.all?(~w(select filters order_by group_by), &list_or_nil?(ask[&1])) ->
        invalid("select, filters, order_by and group_by are lists")

      not Enum.all?(~w(projection view ordering retarget), &name_or_nil?(ask[&1])) ->
        invalid("projection, view, ordering and retarget are names")

      not (ask["limit"] == nil or (is_integer(ask["limit"]) and ask["limit"] >= 0)) ->
        invalid("limit is a whole number from zero")

      ask["rollup"] not in [nil, true, false] ->
        invalid("rollup is true or false")

      true ->
        :ok
    end
  end

  defp check_limit(v3, ask) do
    most = object(v3, "pagination")["max_limit"]

    if is_integer(most) and is_integer(ask["limit"]) and ask["limit"] > most,
      do: invalid("limit is at most #{most}"),
      else: :ok
  end

  defp check_named(v3, ask) do
    library = object(v3, "query_library")
    view = library |> object("views") |> object(ask["view"])

    named =
      for {key, kind} <- [
            {"projection", "projections"},
            {"ordering", "orderings"},
            {"view", "views"}
          ],
          ask[key] not in [nil, ""],
          do: {ask[key], Map.has_key?(object(library, kind), ask[key])}

    cond do
      not Enum.all?(named, &elem(&1, 1)) ->
        invalid("the domain has no such projection, ordering or view")

      # Without its segments a view would show rows that it leaves out.
      list(view["segments"]) != [] ->
        unsupported("this function does not apply the segments of a view")

      true ->
        :ok
    end
  end

  defp check_retarget(d, v3, ask) do
    target = ask["retarget"]

    cond do
      target in [nil, ""] ->
        :ok

      not Map.has_key?(v3 |> object("retarget") |> object("targets"), target) or
        Check.reach(d, "source", target) == "" or Check.closed?(d, "source", target) ->
        refuse({"retarget_not_allowed", "the domain does not list this target"})

      true ->
        :ok
    end
  end

  defp check_select(field) when is_binary(field), do: :ok

  defp check_select(entry) do
    with true <- object?(entry),
         [] <- Map.keys(entry) -- ~w(field aggregate fn alias),
         true <- aggregate(entry) in @aggregates,
         true <- name_or_nil?(entry["field"]) and name_or_nil?(entry["alias"]),
         true <- aggregate(entry) == "count" or entry["field"] not in [nil, ""] do
      :ok
    else
      _other -> invalid("select takes fields, and aggregates of a field")
    end
  end

  defp check_groups(v3, ask) do
    groups = groups(v3, ask)
    aggregates = Enum.filter(list(ask["select"]), &object?/1)

    cond do
      not Enum.all?(list(ask["group_by"]), &is_binary/1) ->
        invalid("group_by takes fields")

      groups == [] and ask["rollup"] == true ->
        invalid("subtotals need a group")

      groups == [] ->
        :ok

      ask["rollup"] == true and list(ask["order_by"]) != [] ->
        unsupported("this function sorts subtotals by their groups only")

      ask["rollup"] == true and
          Enum.any?(aggregates, &(aggregate(&1) != "count" or &1["field"] not in [nil, ""])) ->
        unsupported("this function counts the rows of a subtotal, and no more")

      true ->
        :ok
    end
  end

  defp check_order(entry) do
    if object?(entry) and Map.keys(entry) -- ~w(field direction) == [] and
         is_binary(entry["field"]) and entry["direction"] in [nil | @directions],
       do: :ok,
       else: invalid("order_by takes a field and one of #{Enum.join(@directions, ", ")}")
  end

  defp check_filter([op, [first | _] = filters])
       when op in ["and", "or"] and (is_list(first) or is_map(first)),
       do: each(filters, &check_filter/1)

  defp check_filter([op, first | rest]) when op in ["and", "or"],
    do: each([first | rest], &check_filter/1)

  defp check_filter(["not", filter]), do: check_filter(filter)
  defp check_filter(["exists", path]) when is_binary(path) and path != "", do: :ok

  defp check_filter(["exists", path, filter]) when is_binary(path) and path != "",
    do: check_filter(filter)

  defp check_filter([op, field]) when op in ["is_null", "not_null"] and is_binary(field), do: :ok

  defp check_filter([op, field, ["field", other]])
       when op in @compared and is_binary(field) and is_binary(other),
       do: :ok

  defp check_filter([op, field, value]) when op in @compared and is_binary(field),
    do: if(single?(value), do: :ok, else: bad_filter())

  defp check_filter([op, field, values])
       when op in ["in", "not_in"] and is_binary(field) and is_list(values),
       do: if(Enum.all?(values, &single?/1) and not handed?(values), do: :ok, else: bad_filter())

  defp check_filter([op, field, value]) when op in @texts and is_binary(field),
    do: if(value == nil or is_binary(value), do: :ok, else: bad_filter())

  defp check_filter([op | _rest])
       when op in ["and", "or", "not", "exists", "is_null", "not_null", "in", "not_in"] or
              op in @compared or op in @texts,
       do: bad_filter()

  defp check_filter([op | _rest]) when is_binary(op),
    do: unsupported("this function does not build the filter #{op}")

  defp check_filter(_other), do: bad_filter()

  defp bad_filter, do: invalid("a filter is a list of an operator, a field and what it takes")

  # Only the domain asks for a value of the host. In a list these two texts always mean one.
  defp handed?([kind, _name]), do: kind in ["context", "param"]
  defp handed?(_values), do: false

  defp single?(value), do: not is_list(value) and not object?(value)

  # ------------------------------------------------------------------ Fields

  # What the author of the domain wrote is not asked here: a projection shows a field that
  # callers may not select by themselves. A named ordering is like a projection: the caller
  # asks for what it names, and needs its capability.
  defp check_fields(d, v3, caller, ask) do
    groups = list(ask["group_by"])

    shown =
      Enum.flat_map(list(ask["select"]), fn
        field when is_binary(field) -> [{:select, field}]
        %{"field" => field} = entry when field not in [nil, ""] -> [{aggregated(entry), field}]
        _count -> []
      end)

    sorted = for %{"field" => field} <- list(ask["order_by"]), do: {:sort, field}

    asked =
      shown ++
        Enum.map(groups, &{:group, &1}) ++ sorted ++ Enum.map(named_order(v3, ask), &{:named, &1})

    # The name of an aggregate is no field, unless it is also one.
    aliases = for %{"alias" => name} <- list(ask["select"]), groups(v3, ask) != [], do: name
    named? = fn {use, field} -> use == :sort and field in aliases and not declared?(d, field) end

    with :ok <- each(list(ask["filters"]), &check_filtered(d, caller, "source", "", &1)),
         :ok <-
           asked
           |> Enum.reject(named?)
           |> each(fn {use, field} -> check_field(d, caller, "source", "", use, field) end),
         :ok <- check_grouped_order(groups(v3, ask), aliases, sorted),
         do: each(Keyword.values(sorted) ++ named_order(v3, ask), &at_target(ask["retarget"], &1))
  end

  defp aggregated(entry), do: {:aggregate, aggregate(entry)}
  defp declared?(d, field), do: Check.resolve(d, "source", field) != nil

  defp check_grouped_order([], _aliases, _sorted), do: :ok

  defp check_grouped_order(groups, aliases, sorted) do
    if Keyword.values(sorted) -- (groups ++ aliases) == [],
      do: :ok,
      else: refuse({"no_group", "a grouped query sorts by its groups and aggregates"})
  end

  # A retargeted query has the rows of the target. A field of the table that it starts from has
  # several values for one of them.
  defp at_target(target, _field) when target in [nil, ""], do: :ok

  defp at_target(target, field) do
    if String.starts_with?(field, target <> "."),
      do: :ok,
      else: invalid("a query with retarget names the fields at its target by their path")
  end

  defp check_filtered(d, caller, table_id, way, [op, [first | _] = filters])
       when op in ["and", "or"] and is_list(first),
       do: each(filters, &check_filtered(d, caller, table_id, way, &1))

  defp check_filtered(d, caller, table_id, way, [op | filters]) when op in ["and", "or"],
    do: each(filters, &check_filtered(d, caller, table_id, way, &1))

  # An order has several lines. So nobody can say whether no line is meant or some other line.
  defp check_filtered(d, caller, table_id, way, ["not", filter]) do
    if several?(d, table_id, filter),
      do: invalid("not takes no field with several values: write not around an exists, or ne"),
      else: check_filtered(d, caller, table_id, way, filter)
  end

  # Inside an `exists` the names start at the table that it leads to.
  defp check_filtered(d, caller, table_id, way, ["exists", path | inner]) do
    to = Check.reach(d, table_id, path)

    if to == "" or Check.closed?(d, table_id, path),
      do: refuse(@not_read),
      else: each(inner, &check_filtered(d, caller, to, way <> path <> ".", &1))
  end

  defp check_filtered(d, caller, table_id, way, [op, field, ["field", other]])
       when op in @compared do
    with :ok <- check_field(d, caller, table_id, way, {:filter, op}, field),
         do: check_field(d, caller, table_id, way, {:filter, op}, other)
  end

  defp check_filtered(d, caller, table_id, way, [op, field | _value]),
    do: check_field(d, caller, table_id, way, {:filter, op}, field)

  defp several?(d, table_id, [op, [first | _] = filters])
       when op in ["and", "or"] and is_list(first),
       do: Enum.any?(filters, &several?(d, table_id, &1))

  defp several?(d, table_id, [op | filters]) when op in ["and", "or", "not"],
    do: Enum.any?(filters, &several?(d, table_id, &1))

  defp several?(_d, _table_id, ["exists" | _rest]), do: false

  defp several?(d, table_id, [_op, field, ["field", other]]),
    do: Enum.any?([field, other], &Check.many?(d, table_id, &1))

  defp several?(d, table_id, [_op, field | _value]), do: Check.many?(d, table_id, field)

  defp check_field(d, caller, table_id, way, use, field) do
    column = Check.resolve(d, table_id, field)
    holder = Check.reach(d, table_id, Check.way_to(field))

    cond do
      # Its columns come from what it is made of. SQL.table/4 refuses it.
      column == nil and holder != "" and Derived.derived?(d, holder) ->
        :ok

      column == nil or Check.unread?(column) or
        Check.closed?(d, table_id, Check.way_to(field)) or Check.hidden_path?(d, "", way <> field) ->
        refuse(@not_read)

      not opened?(column, use) ->
        refuse({"not_read", "the domain does not open the field for this use"})

      column["capability"] not in [nil, ""] and
          column["capability"] not in Check.str_list(caller["capabilities"]) ->
        refuse({"not_allowed", "caller lacks required capability"})

      true ->
        :ok
    end
  end

  # A group shows the value of its column too, and Query has its own answer for that.
  defp opened?(column, :select), do: column["selectable"] != false
  defp opened?(column, :sort), do: column["sortable"] != false
  defp opened?(column, :group), do: column["groupable"] != false
  defp opened?(_column, :named), do: true

  defp opened?(column, {:filter, op}),
    do: column["filterable"] != false and among?(op, column["comparators"])

  defp opened?(column, {:aggregate, name}),
    do: column["aggregatable"] != false and among?(name, column["aggregate_functions"])

  defp among?(_word, nil), do: true
  defp among?("neq", words), do: among?("ne", words)
  defp among?(word, words), do: word in Check.str_list(words)

  @doc "The fields of the orderings that the request names, by itself or by its view."
  def named_order(v3, ask) do
    library = object(v3, "query_library")
    view = library |> object("views") |> object(ask["view"])

    for name <- [ask["ordering"], view["ordering"]],
        entry <- library |> object("orderings") |> object(name) |> Map.get("order_by") |> list(),
        [field | _] <- [Check.str_list(entry)],
        do: field
  end

  # ------------------------------------------------------------------ Helpers

  defp aggregate(entry), do: entry["fn"] || entry["aggregate"]

  defp each(entries, check) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case check.(entry) do
        :ok -> {:cont, :ok}
        refusal -> {:halt, refusal}
      end
    end)
  end

  defp object(map, key) do
    value = Map.get(map, key)
    if object?(value), do: value, else: %{}
  end

  defp object?(value), do: is_map(value) and not is_struct(value)
  defp list(value), do: if(is_list(value), do: value, else: [])
  defp list_or_nil?(value), do: value == nil or is_list(value)
  defp name_or_nil?(value), do: value == nil or is_binary(value)

  defp invalid(message), do: refuse({"invalid_query", message})
  defp unsupported(message), do: refuse({"unsupported_feature", message})
  defp refuse({code, message}), do: {:error, %{code: code, message: message}}
end
