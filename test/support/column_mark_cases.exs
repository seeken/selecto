defmodule SelectoTest.ColumnMarkCases do
  @moduledoc false
  # A `hidden`, `internal` or `redacted` mark in the domain's own `columns` withholds that
  # path. The domains, the uses and their outcomes are in column_mark_cases.json. The tests
  # of a package load this file and give a function for each surface that it has.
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

  # As the same surface answers for the field in `redact_fields`.
  defp expected?("refused", answer, document, %{"field" => field}, run) do
    listed = Map.put(document["base"], "redact_fields", [field])
    match?({:refused, _}, answer) and answer == run.(listed, field)
  end

  # As it answers for a name that is no field.
  defp expected?("unknown", answer, document, %{"field" => field}, run) do
    match?({:refused, _}, answer) and
      named(answer, field) == named(run.(document["base"], field <> "_x"), field <> "_x")
  end

  defp expected?("invalid_redact_field", answer, document, mark_case, run) do
    [name] = Map.keys(document["domains"][mark_case["domain"]]["columns"])
    listed = Map.put(document["base"], "redact_fields", [name])
    match?({:refused, _}, answer) and answer == run.(listed, nil)
  end

  defp named(answer, field), do: answer |> inspect() |> String.replace(field, "FIELD")

  def document(document \\ all(), name),
    do: Map.merge(document["base"], document["domains"][name])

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
    for name <- relation["fields"],
        column = relation["columns"][name],
        not is_map_key(column, "computed"),
        do: {name, column["type"]}
  end

  defp literal(value) when is_binary(value), do: "'#{value}'"
  defp literal(value), do: to_string(value)
end
