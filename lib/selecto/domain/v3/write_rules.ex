defmodule Selecto.Domain.V3.WriteRules do
  @moduledoc false

  # The data rules of one table, asked about one of its rows by the engine that every write uses.

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Values
  alias Selecto.Rule.Contract
  alias Selecto.Rule.Evaluator
  alias Selecto.Rule.FieldRules

  @doc "The compiled rules and normalizers of a table, the short ones of its columns included."
  def contract(d, table_id) do
    table = Map.get(d.tables, table_id, %{})

    fields =
      for {name, column} <- Map.get(table, "columns") || %{},
          is_map(column),
          asked = Map.take(column, ["rules", "normalize"]),
          asked != %{},
          into: %{},
          do: {name, asked}

    domain =
      %{
        "source" => %{"source_table" => Map.get(table, "source_table")},
        "writes" => %{"fields" => fields}
      }

    domain = if rules = Map.get(table, "rules"), do: Map.put(domain, "rules", rules), else: domain

    with {:ok, lowered, _origins} <- FieldRules.lower(domain),
         {:ok, contract} <- compile(Map.get(lowered, "rules") || Map.get(lowered, :rules)) do
      contract
    else
      _error ->
        raise Selecto.Error,
          code: :unsupported_feature,
          message: "the rules of this table cannot be asked"
    end
  end

  defp compile(nil), do: {:ok, %Contract{definitions: %{}, normalizers: %{}, bindings: %{}}}
  defp compile(rules), do: Contract.compile_rules(rules)

  @doc "A value as the normalizers of its column write it."
  def normalize(contract, name, value) do
    steps =
      Enum.find_value(contract.bindings, [], fn {_id, binding} ->
        with %{subject: %{scope: scope, path: [^name]}, normalizer: %{id: id}}
             when scope != "action_input" <- binding,
             %{steps: steps} <- Map.get(contract.normalizers, id) do
          steps
        else
          _other -> nil
        end
      end)

    if steps == [] or not is_binary(value),
      do: {:ok, value},
      else: Evaluator.normalize(steps, value)
  end

  @doc """
  Whether the row meets the rules. An update is asked for the rules that read a written column.
  `present` has the columns that an insert gives: the others are absent, not empty.
  """
  def hold?(contract, d, table_id, row, present, operation) do
    contract = if operation == "update", do: reading(contract, present), else: contract

    subject =
      for {name, value} <- row,
          operation in ["update", "delete"] or value != nil or MapSet.member?(present, name),
          into: %{},
          do: {name, written(Check.column_type(d, table_id, name), value)}

    Enum.all?(["input", "candidate", "transaction", "evidence"], fn stage ->
      # Nobody hands evidence to this function, so a rule that needs some is not met.
      known = if stage == "evidence", do: [], else: [authoritative_stage: stage]

      Evaluator.evaluate(contract, stage, subject, [operation: operation] ++ known).disposition in [
        :passed,
        :not_applicable
      ]
    end)
  end

  defp reading(contract, written) do
    bindings =
      Map.filter(contract.bindings, fn {_id, binding} ->
        definition = Map.fetch!(contract.definitions, binding.rule.id)

        [binding.subject.path | paths(definition.test) ++ paths(binding.condition)]
        |> Enum.any?(fn
          [name | _rest] -> MapSet.member?(written, name)
          _whole_row -> true
        end)
      end)

    %{contract | bindings: bindings, compiled: nil}
  end

  defp paths(test) when is_map(test) and not is_struct(test) do
    own = if is_list(test["path"]), do: [test["path"]], else: []
    own ++ Enum.flat_map(Map.values(test), &paths/1)
  end

  defp paths(tests) when is_list(tests), do: Enum.flat_map(tests, &paths/1)
  defp paths(_leaf), do: []

  # The rules know JSON values. A driver may answer with structs.
  defp written("decimal", value) when value != nil do
    text = if is_struct(value, Decimal), do: Decimal.to_string(value, :normal), else: value

    case Values.written("decimal", text) do
      {:ok, canonical} -> canonical
      _other -> text
    end
  end

  defp written(_type, %NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp written(_type, %DateTime{} = value), do: DateTime.to_iso8601(value)

  defp written(_type, value) when is_struct(value, Date) or is_struct(value, Time),
    do: to_string(value)

  defp written(_type, value), do: value
end
