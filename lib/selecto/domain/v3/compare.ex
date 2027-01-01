defmodule Selecto.Domain.V3.Compare do
  @moduledoc """
  Says what changes for those who use a domain of format 3 when one release takes the place
  of another.

      older = Selecto.Domain.V3.Decode.decode!(File.read!("orders-1.json"))
      newer = Selecto.Domain.V3.Decode.decode!(File.read!("orders-2.json"))

      Selecto.Domain.V3.Compare.compare(older, newer)
      #=> [%{kind: :wider_limit, change: :removed, pointer: "/required_filters/0"}]

  Both are finished domains that load. The kinds are those of
  [Comparing two domains](https://github.com/seeken/selecto-protocol/blob/main/spec/domain-v3.md#comparing-two-domains)
  in the format:

    * `:adds` - callers may ask for something that they could not ask for
    * `:takes_away` - something that callers had is refused or left out
    * `:closer_limit` - a limit that was not there, or a closer one
    * `:wider_limit` - a limit that kept rows or values back is gone or looser
    * `:other_meaning` - the same request may have another answer; somebody has to look
    * `:same_answers` - a label, or something else that changes no answer

  The pointer leads into the older domain for what was removed, and into the newer one for
  the rest. Nothing is passed over: two domains with different fingerprints have at least
  one difference. It compares the two documents, asks no database, and decides nothing.
  """

  alias Selecto.Domain.V3.Decode

  @type kind ::
          :adds | :takes_away | :closer_limit | :wider_limit | :other_meaning | :same_answers
  @type difference :: %{
          kind: kind(),
          change: :added | :removed | :changed,
          pointer: String.t()
        }

  @path Path.expand("../../../../priv/schemas/domain-v3/domain-v3-changes.json", __DIR__)
  @external_resource @path
  @table @path |> File.read!() |> Jason.decode!()

  @objects @table["objects"]
  @start @table["start"]
  @kinds Map.new(
           ~w(adds takes_away closer_limit wider_limit other_meaning same_answers)a,
           &{Atom.to_string(&1), &1}
         )
  @order @table["kinds"] |> Enum.map(&Map.fetch!(@kinds, &1)) |> Enum.with_index() |> Map.new()

  @doc "Every difference between two domains, sorted by its pointer."
  @spec compare(map(), map()) :: [difference()]
  def compare(older, newer) when is_map(older) and is_map(newer) do
    @start
    |> object(older, newer, "")
    |> List.flatten()
    |> Enum.sort_by(&{&1.pointer, Atom.to_string(&1.change), @order[&1.kind]})
    |> Enum.dedup()
  end

  defp object(name, older, newer, at) do
    rules = Map.fetch!(@objects, name)
    each(older, newer, at, &Map.get(rules, &1))
  end

  defp each(older, newer, at, rule_of) do
    for key <- Map.keys(Map.merge(older, newer)) do
      value(rule_of.(key), older[key], newer[key], at <> "/" <> Decode.escape_pointer(key))
    end
  end

  # nil is a key that is not there: a document has no null as the value of a key.
  defp value(rule, older, newer, at) do
    change = change(older, newer)

    cond do
      Decode.json_equal?(older, newer) ->
        []

      not is_map(rule) ->
        say(rule, change, nil, at)

      change != :changed and is_map_key(rule, Atom.to_string(change)) ->
        say(rule[Atom.to_string(change)], change, if(newer == nil, do: older, else: newer), at)

      true ->
        inside(rule, standard(older, rule), standard(newer, rule), change, at)
    end
  end

  defp change(nil, _newer), do: :added
  defp change(_older, nil), do: :removed
  defp change(_older, _newer), do: :changed

  defp standard(nil, rule), do: rule["default"]
  defp standard(value, _rule), do: value

  defp inside(rule, older, newer, change, at) do
    step = step(rule["steps"] || [], older, newer)

    cond do
      # The default was written out, or left out.
      Decode.json_equal?(older, newer) ->
        say("same_answers", change, nil, at)

      step != nil ->
        say(step["then"], change, nil, at)

      is_map_key(rule, "object") and object?(older) and object?(newer) ->
        or_same(object(rule["object"], older || %{}, newer || %{}, at), change, at)

      is_map_key(rule, "each") and object?(older) and object?(newer) ->
        or_same(each(older || %{}, newer || %{}, at, fn _key -> rule["each"] end), change, at)

      is_map_key(rule, "items") and list?(older) and list?(newer) ->
        or_same(items(rule["items"], older || [], newer || [], at), change, at)

      is_map_key(rule, "grows") and Decode.json_number?(older) and Decode.json_number?(newer) ->
        say(rule[direction(older, newer)], :changed, nil, at)

      true ->
        say(rule["changed"], change, nil, at)
    end
  end

  defp step(_steps, older, newer) when older == nil or newer == nil, do: nil

  defp step(steps, older, newer) do
    Enum.find(steps, fn step ->
      fits?(step["from"], older) and fits?(step["to"], newer)
    end)
  end

  defp fits?(nil, _value), do: true
  defp fits?(wanted, value), do: Decode.json_equal?(wanted, value)

  defp object?(value), do: value == nil or (is_map(value) and not is_struct(value))
  defp list?(value), do: value == nil or is_list(value)

  # What is not there is empty, so an empty part that comes or goes changes no answer, and
  # neither does another order.
  defp or_same(found, change, at) do
    case List.flatten(found) do
      [] -> say("same_answers", change, nil, at)
      found -> found
    end
  end

  defp items(rule, older, newer, at) do
    gone(older, newer, rule["removed"], :removed, at) ++
      gone(newer, older, rule["added"], :added, at)
  end

  # Each entry counts once: a second filter that is the same limits nothing more.
  defp gone(list, other, outcome, change, at) do
    known = MapSet.new(other, &canonical/1)

    for {item, index} <- Enum.with_index(list), canonical(item) not in known do
      say(outcome, change, item, "#{at}/#{index}")
    end
  end

  # Two values have the same form if `Decode.json_equal?/2` finds them equal, and only then.
  defp canonical(value) do
    cond do
      Decode.json_number?(value) -> {:number, Decode.exact_rat(value) || Decode.number_raw(value)}
      is_map(value) -> Map.new(value, fn {key, item} -> {key, canonical(item)} end)
      is_list(value) -> Enum.map(value, &canonical/1)
      true -> value
    end
  end

  defp direction(older, newer) do
    case Decode.rat_compare(Decode.exact_rat(older), Decode.exact_rat(newer)) do
      :lt -> "grows"
      _more -> "shrinks"
    end
  end

  # Without a rule nobody knows what the difference means.
  defp say(nil, change, entry, at), do: say("other_meaning", change, entry, at)

  defp say(%{"if" => wanted} = choice, change, entry, at) do
    fits? =
      is_map(entry) and
        Enum.all?(wanted, fn {key, value} -> Decode.json_equal?(entry[key], value) end)

    say(choice[if(fits?, do: "then", else: "else")], change, entry, at)
  end

  defp say(kinds, change, _entry, at) do
    for kind <- List.wrap(kinds) do
      %{kind: Map.fetch!(@kinds, kind), change: change, pointer: at}
    end
  end
end
