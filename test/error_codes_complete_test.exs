defmodule Selecto.ErrorCodesCompleteTest do
  use ExUnit.Case, async: true

  # Reads the source for codes written directly in a call that builds an error,
  # such as Selecto.Error.new(:code, ...) or Selecto.Error.query_error(..., code: :code).
  # A code that reaches the error through a variable is not seen. The physical schema
  # has an error module of its own.
  @constructors [Selecto.Error, SelectoUpdato.Error, Selecto.Write.Error]
                |> Enum.map(
                  &(&1
                    |> Module.split()
                    |> Enum.map(fn part -> String.to_atom(part) end))
                )

  test "every code written in an error constructor is listed" do
    found =
      for path <- Path.wildcard(Path.expand("../lib/**/*.ex", __DIR__)),
          not String.contains?(path, "/physical_schema/"),
          code <- path |> File.read!() |> Code.string_to_quoted!() |> codes(),
          uniq: true,
          do: code

    assert :invalid_option in found
    assert Enum.sort(found -- Selecto.Error.known_codes()) == []
  end

  test "no code is listed twice" do
    assert Selecto.Error.known_codes() -- Enum.uniq(Selecto.Error.known_codes()) == []
  end

  defp codes(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {{:., _, [{:__aliases__, _, module}, _function]}, _, arguments} = node, acc ->
          if Enum.any?(@constructors, &List.starts_with?(Enum.reverse(&1), Enum.reverse(module))),
            do: {node, written(arguments) ++ acc},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp written([]), do: []

  defp written([first | _] = arguments) do
    options = List.last(arguments)
    option = if Keyword.keyword?(options), do: options[:code]
    for code <- [first, option], is_atom(code), code not in [nil, true, false], do: code
  end
end
