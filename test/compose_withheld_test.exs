defmodule Selecto.ComposeWithheldTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain

  # Composing keeps every name that a layer before withheld.
  @shared "fixtures/compose_withheld.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()

  for %{"name" => name} = shared_case <- @shared["cases"] do
    @shared_case shared_case

    test name do
      result = Domain.compose(@shared["base"], @shared_case["overlays"])

      if @shared_case["refused"] do
        assert {:error, _diagnostics} = result
      else
        {:ok, composed, _diagnostics} = result
        {:ok, contract} = Domain.contract_json(composed.domain)
        {:ok, selecto} = Domain.load_json(Jason.encode!(contract))

        readable =
          selecto
          |> Selecto.configure!(nil)
          |> Selecto.available_fields()
          |> Map.keys()
          |> texts()

        assert Enum.sort(@shared["fields"] -- readable) == Enum.sort(@shared_case["withheld"])

        for {schema, names} <- @shared_case["hidden_columns"] || %{} do
          hidden =
            contract["schemas"][schema]["columns"]
            |> Enum.filter(fn {_name, col} -> col["hidden"] == true end)
            |> Enum.map(fn {name, _col} -> name end)
            |> Enum.sort()

          assert hidden == Enum.sort(names)
        end

        if paths = @shared_case["hidden_paths"] do
          assert contract["hidden_paths"] == paths
        end
      end
    end
  end

  test "redact_fields of the source and of a schema add up over native overlay layers" do
    layers =
      for {source, schema} <- [{:note, :name}, {"total", "badge"}],
          do: %{
            redact_fields: [source],
            schemas: %{people: %{redact_fields: [schema]}}
          }

    base = domain(%{redact_fields: [:cost]}, %{redact_fields: [:ssn]})

    merged = Enum.reduce(layers, base, &Selecto.Config.Overlay.merge(&2, &1))

    assert texts(merged.source.redact_fields) == ~w(cost note total)
    assert texts(merged.schemas.people.redact_fields) == ~w(ssn name badge)
  end

  defmodule RedactingExtension do
    def overlay_fragment(_module, names) do
      %{
        redact_fields: names[:own],
        schemas: %{people: %{redact_fields: names[:people]}}
      }
    end
  end

  defmodule Overlay do
    use Selecto.Config.OverlayDSL,
      extensions: [
        {RedactingExtension, own: [:note], people: [:name]},
        {RedactingExtension, own: [:total], people: [:badge]}
      ]

    @redactions [:cost]
  end

  test "the fragments of extensions add to the overlay's lists and to each other's" do
    overlay = Overlay.overlay()

    assert overlay.redact_fields == [:cost, :note, :total]
    assert overlay.schemas.people.redact_fields == [:name, :badge]
  end

  defp domain(source, people) do
    columns = fn names -> Map.new(names, &{&1, %{type: :string}}) end

    %{
      name: "Orders",
      source:
        Map.merge(
          %{
            source_table: "orders",
            primary_key: :id,
            fields: [:id, :owner_id, :total, :cost, :note],
            columns: columns.([:id, :owner_id, :total, :cost, :note]),
            redact_fields: [],
            associations: %{
              owner: %{queryable: :people, field: :owner, owner_key: :owner_id, related_key: :id}
            }
          },
          source
        ),
      schemas: %{
        people:
          Map.merge(
            %{
              source_table: "people",
              primary_key: :id,
              fields: [:id, :name, :ssn, :badge],
              columns: columns.([:id, :name, :ssn, :badge]),
              redact_fields: [],
              associations: %{}
            },
            people
          )
      },
      joins: %{owner: %{type: :left}}
    }
  end

  defp texts(names), do: Enum.map(names, &to_string/1)
end
