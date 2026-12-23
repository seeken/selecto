defmodule Selecto.HiddenFieldsPlaceTest do
  use ExUnit.Case, async: true

  alias Selecto.DomainValidator
  alias Selecto.DomainValidator.ValidationError

  test "a domain with hidden_fields beside its source is refused" do
    for key <- [:hidden_fields, "hidden_fields"], names <- [[:cost], ["cost"], []] do
      domain = Map.put(domain(), key, names)

      for opts <- [[], [validate: false]] do
        assert_raise ValidationError, ~r/hidden_fields belongs in the source/, fn ->
          configure(domain, opts)
        end
      end

      assert {:error, errors} = DomainValidator.validate_domain(domain)
      assert {:hidden_fields_misplaced, :domain} in errors
    end
  end

  test "the list of the source or of a schema is taken as it is" do
    for path <- [[:source], [:schemas, :makers]] do
      domain = update_in(domain(), path, &Map.put(&1, :hidden_fields, ["cost"]))
      selecto = configure(domain, [])

      assert get_in(selecto.domain, path).hidden_fields == ["cost"]

      assert {sql, _params} =
               selecto |> Selecto.select(["cost", "maker.cost"]) |> Selecto.to_sql()

      assert sql =~ "cost"
    end
  end

  defp configure(domain, opts) do
    Selecto.Configuration.configure(
      domain,
      :mock_connection,
      [adapter: SelectoDBPostgreSQL.Adapter] ++ opts
    )
  end

  defp domain do
    columns = %{id: %{type: :integer}, cost: %{type: :decimal}, maker_id: %{type: :integer}}

    relation = %{
      primary_key: :id,
      fields: Map.keys(columns),
      columns: columns,
      associations: %{}
    }

    maker = %{
      queryable: :makers,
      field: :maker,
      owner_key: :maker_id,
      related_key: :id,
      cardinality: :one
    }

    %{
      name: "items",
      source: Map.merge(relation, %{source_table: "items", associations: %{maker: maker}}),
      schemas: %{makers: Map.put(relation, :source_table, "makers")},
      joins: %{maker: %{type: :left}}
    }
  end
end
