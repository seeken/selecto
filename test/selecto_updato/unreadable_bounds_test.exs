Code.require_file("write_flags_review_test.exs", __DIR__)

defmodule SelectoUpdato.UnreadableBoundsTest do
  use ExUnit.Case, async: true
  import SelectoUpdato.WriteFlagsReviewTest, only: [family: 1, code: 1]
  alias SelectoUpdato.{CandidateState, DirectWrite, PortableCommand}

  @rows Enum.map(12..14, &%{id: &1, sku: "S#{&1}"})

  defp stored(%Selecto.Write.RecordRequest{}) do
    {:ok, %Selecto.Write.RecordState{values: %{"id" => 1}, complete?: true, protection: :locked}}
  end

  defp stored(_),
    do: {:ok, CandidateState.complete([], protection: :locked, revision: %{parent_id: 1})}

  defp change(domain, children) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.filter({:id, 1})
    |> SelectoUpdato.update(%{name: "changed", children: children})
    |> PortableCommand.compile_internal(candidate_state_provider: &stored/1)
  end

  defp create(domain, more) do
    domain |> SelectoUpdato.new() |> SelectoUpdato.insert(Map.merge(%{id: 3, name: "new"}, more))
  end

  defp write(domain, :nested), do: PortableCommand.compile(create(domain, %{children: @rows}))
  defp write(domain, :added), do: change(domain, %{mode: :delta, create: @rows})
  defp write(domain, :sync), do: change(domain, @rows)
  defp write(domain, :flat), do: PortableCommand.compile_flat(create(domain, %{}))

  defp write(domain, :direct) do
    DirectWrite.build(domain, %{
      "operation" => "insert",
      "relation" => "root",
      "assignments" => %{"id" => 3, "name" => "new"}
    })
  end

  @places [
    min_items: :relationship,
    min_items: :write,
    max_items: :relationship,
    max_items: :write,
    max_rows: :relationship,
    max_mutations: :write
  ]

  defp bounded(key, place, bound, way) do
    flags = if place == :write, do: %{write: %{key => bound}}, else: %{key => bound}
    flags |> Map.put(:delete_missing, way == :sync) |> family()
  end

  for {key, place} <- @places do
    test "#{key} in the #{place}: a bound that cannot be read refuses every write" do
      for bound <- ["2", nil, 2.5, true, [2], -1],
          name <- [unquote(key), to_string(unquote(key))],
          way <- [:nested, :added, :sync, :flat, :direct] do
        domain = bounded(name, unquote(place), bound, way)
        # A nested write says which of its rows it cannot plan.
        expected =
          if way == :nested, do: [:invalid_domain, :invalid_operation], else: [:invalid_domain]

        found = code(write(domain, way))
        assert found in expected, inspect({name, bound, way, found})
      end
    end
  end

  test "a bound that is a whole number holds" do
    for {key, place} <- @places do
      # The write names three rows.
      {right, wrong} = if key == :min_items, do: {1, 5}, else: {5, 2}
      write = &code(write(bounded(key, place, &1, :nested), :nested))
      assert {key, place, write.(right)} == {key, place, :accepted}
      refute {key, place, write.(wrong)} == {key, place, :accepted}
    end
  end
end
