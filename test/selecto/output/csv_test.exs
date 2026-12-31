defmodule Selecto.Output.CSVTest do
  use ExUnit.Case, async: true

  alias Selecto.Output.Transformers.CSV

  # The cell of a table with one column and no header, as the whole table and as a stream.
  defp cell(value, opts \\ []) do
    opts = [headers: false] ++ opts
    ending = Keyword.get(opts, :line_ending, "\n")
    {:ok, whole} = CSV.transform([[value]], ["c"], %{}, opts)
    {:ok, lines} = CSV.stream_transform([[value]], ["c"], %{}, opts)
    {:ok, chunks} = CSV.stream_chunks([[value]], ["c"], %{}, opts)
    assert Enum.join(lines) == whole
    assert Enum.join(chunks) == whole
    String.replace_suffix(whole, ending, "")
  end

  defp json(value) do
    ~s|"| <> quoted = cell(value)
    quoted |> String.replace_suffix(~s|"|, "") |> String.replace(~s|""|, ~s|"|) |> Jason.decode!()
  end

  test "dates, times, decimals and atoms inside JSON stay JSON" do
    values = [
      ~D[2026-01-02],
      ~T[01:02:03],
      ~N[2026-01-02 03:04:05],
      ~U[2026-01-02 03:04:05Z],
      Decimal.new("1.50"),
      :word
    ]

    texts = ~w(2026-01-02 01:02:03 2026-01-02T03:04:05 2026-01-02T03:04:05Z 1.50 word)

    assert json(values) == texts
    for {value, text} <- Enum.zip(values, texts), do: assert(json([value]) == [text])

    assert json(%{"at" => hd(values), "in" => %{list: values}}) ==
             %{"at" => hd(texts), "in" => %{"list" => texts}}
  end

  test "a fraction inside JSON has its shortest form" do
    assert cell([0, 0.1]) == ~s|"[0,0.1]"|
    assert cell(%{"n" => -2.0}) == ~s|"{""n"":-2.0}"|
    assert cell([-2.0]) == "[-2.0]"
  end

  test "what JSON cannot hold is shown as Elixir text" do
    assert cell(%{"b" => <<255>>}) == ~s|"%{""b"" => <<255>>}"|
  end

  test "a cell that holds the line ending is quoted" do
    assert cell("a||b", line_ending: "||") == ~s("a||b")
    assert cell("a|b", line_ending: "||") == "a|b"
  end

  test "a delimiter or a quote may be any one character" do
    assert {:ok, "a→b\n1→\"x→y\"\n"} =
             CSV.transform([[1, "x→y"]], ["a", "b"], %{}, delimiter: "→")

    assert {:ok, "«it««s, x«\n"} =
             CSV.transform([["it«s, x"]], ["a"], %{}, quote_char: "«", headers: false)

    assert {:ok, "\"-5\"-2\n"} =
             CSV.transform([[-5, 2]], ["a", "b"], %{}, delimiter: "-", headers: false)
  end

  test "a row with one empty cell is an empty line" do
    assert {:ok, "\n"} = CSV.transform([[""]], ["a"], %{}, headers: false)
    assert {:ok, "\n\n"} = CSV.transform([[nil], [""]], ["a"], %{}, headers: false)
    assert {:ok, ""} = CSV.transform([], ["a"], %{}, headers: false)
  end

  test "chunks are read from the source as they are asked for" do
    rows = Stream.map(Stream.iterate(1, &(&1 + 1)), &[&1])
    {:ok, chunks} = CSV.stream_chunks(rows, ["n"], %{}, chunk_bytes: 4)
    assert Enum.take(chunks, 3) == ["n\n", "1\n2\n", "3\n4\n"]

    {:ok, chunks} = CSV.stream_chunks([[1], [2], [3]], ["n"], %{}, chunk_bytes: 4)
    assert Enum.to_list(chunks) == ["n\n", "1\n2\n", "3\n"]
  end
end
