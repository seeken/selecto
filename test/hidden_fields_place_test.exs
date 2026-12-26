defmodule Selecto.HiddenFieldsPlaceTest do
  use ExUnit.Case, async: true

  alias Selecto.DomainValidator.ValidationError

  test "hidden_fields refuses the domain, wherever it stands" do
    for path <- [[], [:source], [:schemas, :makers]],
        key <- [:hidden_fields, "hidden_fields"],
        names <- [[:cost], ["cost"], []],
        opts <- [[], [validate: false]] do
      domain = put_in(domain(), path ++ [key], names)

      error = assert_raise ValidationError, ~r/redact_fields/, fn -> configure(domain, opts) end
      assert [%{code: :unknown_domain_key} = refused] = error.errors
      assert refused.path == Enum.map(path, &to_string/1) ++ ["hidden_fields"]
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
