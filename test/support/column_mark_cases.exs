defmodule SelectoTest.ColumnMarkCases do
  @moduledoc false
  # Domain v3 `hidden: true` columns and `hidden_paths` withhold those paths from
  # every query surface. The domains, the uses and their outcomes are in
  # column_mark_cases.json.
  #
  # A surface is `fn document, field -> :open | :not_listed | {:refused, answer} end`.

  @path Path.join(__DIR__, "column_mark_cases.json")

  def path, do: @path
  def all, do: @path |> File.read!() |> Jason.decode!()

  @doc "Runs the cases of `surfaces`: a line for each that ends otherwise, `[]` when none does."
  def failures(surfaces) do
    document = all()

    for %{"surface" => surface} = mark_case <- document["cases"],
        run = surfaces[surface],
        answer = run.(document(document, mark_case["domain"]), mark_case["field"]),
        not expected?(mark_case["expected"], answer, document, mark_case, run),
        do: "#{mark_case["id"]}: #{mark_case["expected"]}, not #{inspect(answer)}"
  end

  @doc "The cases of the shared file for `surface`, as `{document, field, expected}`."
  def cases(surface) do
    document = all()

    for %{"surface" => ^surface} = mark_case <- document["cases"],
        do: {document(document, mark_case["domain"]), mark_case["field"], mark_case["expected"]}
  end

  @doc "How many cases `surfaces` have, by surface."
  def counts(surfaces) do
    counts = Enum.frequencies_by(all()["cases"], & &1["surface"])
    Map.new(surfaces, fn {surface, _run} -> {surface, counts[surface] || 0} end)
  end

  defp expected?("open", answer, _document, _case, _run), do: answer == :open
  defp expected?("loads", answer, _document, _case, _run), do: answer == :open
  defp expected?("not_listed", answer, _document, _case, _run), do: answer == :not_listed

  defp expected?("refused", answer, _document, _case, _run),
    do: match?({:refused, _}, answer)

  defp expected?("unknown", answer, document, %{"field" => field}, run) do
    match?({:refused, _}, answer) and
      named(answer, field) == named(run.(document["base"], field <> "_x"), field <> "_x")
  end

  defp expected?("invalid_redact_field", answer, _document, _mark_case, _run),
    do: match?({:refused, _}, answer)

  defp named(answer, field), do: answer |> inspect() |> String.replace(field, "FIELD")

  def document(document \\ all(), name),
    do: deep_merge(document["base"], document["domains"][name])

  defp deep_merge(left, right) when is_map(left) and is_map(right) do
    Map.merge(left, right, fn _k, v1, v2 -> deep_merge(v1, v2) end)
  end

  defp deep_merge(_left, right), do: right

  @doc "The statements that make the tables with their rows."
  def tables do
    %{"base" => base, "rows" => rows} = all()

    for relation <- [base["source"] | Map.values(base["schemas"])],
        columns = stored(relation),
        statement <- [
          "CREATE TABLE #{relation["source_table"]} (" <>
            Enum.map_join(columns, ", ", fn {name, type} ->
              "#{name} #{if type == "integer", do: "INTEGER", else: "TEXT"}" <>
                if(name == "id", do: " PRIMARY KEY", else: "")
            end) <> ")"
          | Enum.map(rows[relation["source_table"]], fn row ->
              "INSERT INTO #{relation["source_table"]} VALUES (" <>
                Enum.map_join(row, ", ", &literal/1) <> ")"
            end)
        ],
        do: statement
  end

  defp stored(relation) do
    order = relation["field_order"] || relation["fields"] || Map.keys(relation["columns"])

    for name <- order,
        column = relation["columns"][name],
        not is_map_key(column, "computed"),
        do: {name, column["type"]}
  end

  defp literal(value) when is_binary(value), do: "'#{value}'"
  defp literal(value), do: to_string(value)
end
