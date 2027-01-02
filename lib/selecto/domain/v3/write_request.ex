defmodule Selecto.Domain.V3.WriteRequest do
  @moduledoc false

  # What a write may say, checked as a whole before the database is asked. A name that the domain
  # does not declare is refused. Nothing that the caller sent is dropped.

  alias Selecto.Domain.V3.Check

  @operations ~w(insert update upsert delete)
  @members @operations ++ ~w(values returning context)
  @below ~w(insert update delete all)
  @not_writable {"not_writable", "column is not writable"}
  @not_writable_below {"not_writable_below", "child column is not writable on update"}
  @row_key {"invalid_write", "a row is named by its primary key"}
  @revision {"row_revision_required",
             "the table requires a row revision, which this function does not take"}

  @doc "The one operation that the request names."
  def operation(spec) do
    case Map.keys(spec) -- @members do
      [] -> one_operation(spec)
      [name | _] -> refuse({"invalid_write", "a write has no member #{inspect(name)}"})
    end
  end

  defp one_operation(spec) do
    case Enum.filter(@operations, &Map.has_key?(spec, &1)) do
      [one] ->
        cond do
          one != "update" and Map.has_key?(spec, "values") ->
            refuse({"invalid_write", "only an update takes values beside its key"})

          object?(spec[one]) and object?(Map.get(spec, "values", %{})) ->
            {:ok, one}

          true ->
            refuse({"invalid_write", "a write takes an object of columns"})
        end

      _none_or_several ->
        refuse({"invalid_write", "a write names one of insert, update, upsert and delete"})
    end
  end

  def check(d, caller, spec, operation) do
    words = d.raw |> object("writes") |> Map.get(operation)

    cond do
      not object?(words) ->
        refuse({"write_operation_not_enabled", "the domain does not open this write"})

      not one_row?(words["expected_cardinality"]) ->
        refuse(
          {"cardinality_mismatch",
           "the write touches one row, and the domain expects another number"}
        )

      operation in ["update", "delete"] and revision?(d, "source") ->
        refuse(@revision)

      true ->
        with :ok <- check_key(d, words, spec[operation], operation),
             do: check_values(d, caller, values(spec, operation), operation)
    end
  end

  @doc "The columns by which a caller names one row, without the scopes that Selecto fills."
  def asked_key(d, table_id, identity \\ []) do
    scopes = d |> Check.scopes(table_id) |> Map.values() |> Enum.map(&to_string/1)
    columns = if identity == [], do: primary_key(d, table_id), else: identity
    Enum.reject(columns, &(&1 in scopes))
  end

  @doc "Whether the table takes no change of a row that is there without its revision."
  def revision?(d, table_id), do: object(table(d, table_id), "row_revision")["required"] == true

  @doc "Refuses a name below that is no column which this write may set."
  def settable_below(d, caller, table_id, names, words),
    do: each(names, &settable(d, caller, table_id, &1, words, @not_writable_below))

  # Another column may fit several rows, and a hidden one would tell its value.
  defp check_key(d, _words, key, operation) when operation in ["update", "delete"] do
    declared = primary_key(d, "source")

    if Enum.all?(Map.keys(key), &(&1 in declared)) and
         Enum.all?(asked_key(d, "source"), &Map.has_key?(key, &1)),
       do: :ok,
       else: refuse(@row_key)
  end

  defp check_key(d, words, row, "upsert") do
    key = asked_key(d, "source")
    scopes = primary_key(d, "source") -- key
    scopes = scopes ++ (d |> Check.scopes("source") |> Map.values() |> Enum.map(&to_string/1))

    recognised? =
      words["conflict_targets"]
      |> list()
      |> Enum.any?(&(Enum.sort(Enum.uniq(Check.str_list(&1) -- scopes)) == Enum.sort(key)))

    cond do
      not recognised? ->
        refuse(
          {"unsupported_feature",
           "this function recognises the row of an upsert by its primary key"}
        )

      Enum.any?(key, &(row[&1] == nil)) ->
        refuse({"required", "required column is missing"})

      true ->
        :ok
    end
  end

  defp check_key(_d, _words, _row, "insert"), do: :ok

  defp values(spec, "update"), do: Map.get(spec, "values", %{})
  defp values(_spec, "delete"), do: %{}
  defp values(spec, operation), do: spec[operation]

  defp check_values(d, caller, values, operation) do
    associations = object(table(d, "source"), "associations")
    words = if operation == "update", do: ["update", "fill"], else: ["insert"]

    each(values, fn {name, value} ->
      case associations[name] do
        nil -> settable(d, caller, "source", name, words, @not_writable)
        association -> check_below(d, caller, association, value)
      end
    end)
  end

  defp settable(d, caller, table_id, name, words, refusal) do
    column = object(table(d, table_id), "columns")[name]
    permits = if object?(column), do: Check.str_list(column["write"]), else: []

    cond do
      not Enum.any?(words, &(&1 in permits)) ->
        refuse(refusal)

      not held?(caller, column) ->
        refuse({"operation_forbidden", "the caller lacks the capability of a written column"})

      true ->
        :ok
    end
  end

  @doc "Whether the caller has the capability that the column asks for."
  def held?(caller, column) do
    case column["capability"] do
      capability when capability in [nil, ""] -> true
      capability -> capability in Check.str_list(caller["capabilities"])
    end
  end

  # `write` on an owned association is the only place that opens rows below.
  defp check_below(d, caller, association, changes) do
    opened = Check.str_list(association["write"])

    cond do
      association["owned"] != true or opened == [] ->
        refuse(@not_writable)

      not object?(changes) or not Enum.all?(changes, &list_of_rows?/1) ->
        refuse({"invalid_write", "rows below take lists under insert, update, delete or all"})

      Map.has_key?(changes, "all") and map_size(changes) > 1 ->
        refuse({"invalid_write", "a full list of rows below stands alone"})

      Map.has_key?(changes, "all") and association["left_out"] == nil ->
        refuse({"invalid_write", "the association takes no full list of rows below"})

      true ->
        each(changes, fn {word, entries} ->
          check_entries(d, caller, association, opened, word, entries)
        end)
    end
  end

  defp list_of_rows?({word, entries}),
    do: word in @below and is_list(entries) and Enum.all?(entries, &object?/1)

  defp check_entries(_d, _caller, _association, _opened, _word, []), do: :ok

  defp check_entries(d, caller, association, opened, word, entries) do
    to = association["to"]
    key = asked_key(d, to, Check.str_list(association["identity"]))

    cond do
      word != "all" and word not in opened -> refuse(@not_writable_below)
      word in ["update", "delete"] and revision?(d, to) -> refuse(@revision)
      true -> each(entries, &check_entry(d, caller, to, key, word, &1))
    end
  end

  defp check_entry(d, caller, to, key, word, entry) do
    deeper = object(table(d, to), "associations")
    names = if word == "insert", do: Map.keys(entry), else: Map.keys(entry) -- key

    cond do
      Enum.any?(names, &Map.has_key?(deeper, &1)) ->
        refuse({"unsupported_feature", "this function writes one level of rows below"})

      word in ["update", "delete"] and Enum.any?(key, &(entry[&1] == nil)) ->
        refuse({"no_row_below", "child row not found"})

      word == "delete" and names != [] ->
        refuse({"invalid_write", "an entry of delete has nothing but the key"})

      true ->
        settable_below(d, caller, to, names, words_below(word))
    end
  end

  defp words_below("insert"), do: ["insert"]
  defp words_below("update"), do: ["update", "fill"]
  # Whether an entry of a full list is new is only known later.
  defp words_below("all"), do: ["insert", "update", "fill"]
  defp words_below("delete"), do: []

  defp one_row?(["exactly", n]), do: n == 1
  defp one_row?(["at_most", n]), do: n >= 1
  defp one_row?(["at_least", n]), do: n <= 1
  defp one_row?(["between", least, most]), do: least <= 1 and most >= 1
  defp one_row?(list) when is_list(list), do: false
  defp one_row?(_not_declared), do: true

  defp each(entries, check) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case check.(entry) do
        :ok -> {:cont, :ok}
        refusal -> {:halt, refusal}
      end
    end)
  end

  defp primary_key(d, table_id), do: Check.str_list(table(d, table_id)["primary_key"])
  defp table(d, table_id), do: Map.get(d.tables, table_id, %{})

  defp object(map, key) do
    value = Map.get(map, key)
    if object?(value), do: value, else: %{}
  end

  defp object?(value), do: is_map(value) and not is_struct(value)
  defp list(value), do: if(is_list(value), do: value, else: [])
  defp refuse({code, message}), do: {:error, %{code: code, message: message}}
end
