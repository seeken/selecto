defmodule Selecto.ComposeWithheldTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain

  # Composing keeps every name that a layer before withheld. The cases hold for
  # every runtime.
  @shared "fixtures/compose_withheld.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()

  for %{"name" => name} = shared_case <- @shared["cases"] do
    @shared_case shared_case

    test name do
      {:ok, composed, _diagnostics} =
        Domain.compose(@shared["base"], @shared_case["overlays"])

      # The normalized form of a JSON domain has its version in both spellings.
      {:ok, contract} = composed.domain |> Map.delete(:schema_version) |> Domain.contract_json()
      {:ok, selecto} = Domain.load_json(Jason.encode!(contract))

      readable =
        selecto |> Selecto.configure!(nil) |> Selecto.available_fields() |> Map.keys() |> texts()

      assert Enum.sort(@shared["fields"] -- readable) == Enum.sort(@shared_case["withheld"])

      for {schema, names} <- @shared_case["lists"] || %{} do
        assert contract["schemas"][schema]["redact_fields"] == names
      end
    end
  end

  for key <- [:redact_fields, :hidden_fields] do
    @key key

    test "#{key} of the source and of a schema add up over the layers" do
      layers =
        for {source, schema} <- [{:note, :name}, {"total", "badge"}],
            do: %{
              source: %{@key => [source]},
              schemas: %{"people" => %{Atom.to_string(@key) => [schema]}}
            }

      base = domain(%{@key => [:cost]}, %{@key => [:ssn]})

      {:ok, composed, _diagnostics} = Domain.compose(base, layers)

      assert texts(composed.domain.source[@key]) == ~w(cost note total)
      assert texts(composed.domain.schemas.people[@key]) == ~w(ssn name badge)
    end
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
