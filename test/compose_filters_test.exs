Code.require_file("support/table_filter_cases.exs", __DIR__)

defmodule Selecto.ComposeFiltersTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain

  # An overlay adds to required_filters and takes none away. The cases hold for every
  # runtime.
  @shared "fixtures/compose_filters.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()

  for %{"name" => name} = shared_case <- @shared["cases"] do
    @shared_case shared_case

    test name do
      composed = Domain.compose(@shared["base"], @shared_case["overlays"])

      if @shared_case["refused"] do
        assert {:error, _diagnostics} = composed
      else
        {:ok, %{domain: domain}, _diagnostics} = composed
        {:ok, contract} = domain |> Map.delete(:schema_version) |> Domain.contract_json()

        for {place, filters} <- @shared_case["filters"] do
          relation =
            case place do
              "domain" -> contract
              "source" -> contract["source"]
              schema -> contract["schemas"][schema]
            end

          assert {place, relation["required_filters"] || []} == {place, filters}
        end
      end
    end
  end

  test "the domain of a nested write keeps its filters" do
    {_keys, base} =
      pop_in(SelectoTest.TableFilterCases.document("writer")["writes"]["constraints"])

    child = ["writes", "relationships", "lines", "domain", "writes", "constraints"]
    {_keys, base} = pop_in(base, child)

    overlay = fn filters ->
      source = %{"source" => %{"required_filters" => filters}}
      %{"writes" => %{"relationships" => %{"lines" => %{"domain" => source}}}}
    end

    overlays = Enum.map([[["state", "ok"]], [["gt", "qty", 0]], []], overlay)
    {:ok, %{domain: domain}, _diagnostics} = Domain.compose(base, overlays)

    value = &(Map.get(&2, String.to_atom(&1)) || Map.get(&2, &1))
    path = ["writes", "relationships", "lines", "domain", "source", "required_filters"]
    assert Enum.reduce(path, domain, value) == [["state", "ok"], ["gt", "qty", 0]]

    assert {:error, _diagnostics} = Domain.compose(base, [overlay.(nil)])
  end

  test "an overlay written in Elixir adds to the filters of a JSON domain" do
    overlay = %{
      required_filters: [{"total", {:<, 100}}],
      source: %{required_filters: [{"total", 5}]},
      schemas: %{people: %{required_filters: [{"age", 18}]}}
    }

    {:ok, %{domain: domain}, _diagnostics} = Domain.compose(@shared["base"], [overlay])
    value = &(Map.get(&1, to_string(&2)) || Map.get(&1, &2))
    source = value.(domain, :source)
    people = domain |> value.(:schemas) |> value.(:people)

    assert value.(domain, :required_filters) == [["gt", "total", 0], {"total", {:<, 100}}]
    assert value.(source, :required_filters) == [["status", "open"], {"total", 5}]
    assert value.(people, :required_filters) == [["state", "active"], {"age", 18}]
  end
end
