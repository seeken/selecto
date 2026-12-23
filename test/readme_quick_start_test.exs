defmodule Selecto.ReadmeQuickStartTest do
  use ExUnit.Case, async: false

  @moduletag :requires_db

  test "README quick start executes without an application default adapter" do
    previous = Application.fetch_env(:selecto, :default_adapter)
    Application.delete_env(:selecto, :default_adapter)

    on_exit(fn ->
      case previous do
        {:ok, adapter} -> Application.put_env(:selecto, :default_adapter, adapter)
        :error -> Application.delete_env(:selecto, :default_adapter)
      end
    end)

    [_, quick_start] = File.read!("README.md") |> String.split("## Quick Start", parts: 2)
    [quick_start | _] = String.split(quick_start, "\n## ", parts: 2)

    code =
      Regex.scan(~r/```elixir\n(.*?)```/s, quick_start, capture: :all_but_first)
      |> Enum.map_join("\n", &hd/1)

    {_result, bindings} = Code.eval_string(code)

    # The one order of tenant 7 above 100, with the three fields and no other.
    assert [%{id: 2, total: total, customer: "Acme"} = order] = bindings[:orders]
    assert map_size(order) == 3
    assert Decimal.equal?(total, Decimal.new("150.00"))

    assert bindings[:sql] =~ ~r/join customers/i
    assert bindings[:sql] =~ "tenant_id = $1"
    assert hd(bindings[:params]) == 7

    # The redacted column is no field, and selecting it fails before SQL runs: the README
    # has stopped its connection by now.
    assert Keyword.fetch!(bindings, :redacted) == nil

    assert_raise ArgumentError, ~r/internal_cost/, fn ->
      Selecto.select(bindings[:engine], ["id", "internal_cost"])
    end
  end
end
