defmodule Selecto.ProvenanceSecretTest do
  @moduledoc "The first engines of a VM may be configured at once. All get the same secret."
  use ExUnit.Case, async: false

  alias Selecto.Builder.Provenance

  @key :selecto_builder_generated_filter

  test "processes that need the first secret at once share it" do
    {:selecto_internal, before, :id} = Provenance.internal_selector(:id)
    on_exit(fn -> :persistent_term.put(@key, before) end)

    # The lock lets those that wait sleep for a random time, about a second a round.
    for _round <- 1..10 do
      :persistent_term.erase(@key)
      caller = self()

      processes =
        for _ <- 1..8 do
          spawn_link(fn ->
            receive do: (:go -> send(caller, {:made, Provenance.internal_selector(:id)}))
          end)
        end

      for process <- processes, do: send(process, :go)
      made = for _ <- processes, do: receive(do: ({:made, selector} -> selector))

      assert [{:selecto_internal, secret, :id}] = Enum.uniq(made)
      assert Provenance.generated_tag?(secret)
    end
  end
end
