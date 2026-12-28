defmodule Selecto.DomainRelationShapeTest do
  use ExUnit.Case, async: true

  alias Selecto.{Domain, DomainValidator}

  @v3_relation %{
    "source_table" => "items",
    "primary_key" => "id",
    "rows" => "shared",
    "columns" => %{"id" => %{"type" => "integer"}}
  }

  @runtime_relation %{
    source_table: "items",
    primary_key: :id,
    fields: [:id],
    columns: %{id: %{type: :integer}},
    associations: %{}
  }

  test "malformed mandatory relation values fail at both Domain v3 and runtime validation boundaries" do
    v3_malformed = [
      Map.merge(@v3_relation, %{"source_table" => nil, "primary_key" => nil, "columns" => nil}),
      %{@v3_relation | "columns" => nil},
      %{@v3_relation | "columns" => 42},
      %{@v3_relation | "columns" => "invalid"},
      %{@v3_relation | "columns" => [1]},
      %{@v3_relation | "columns" => %{"id" => 42}},
      %{@v3_relation | "source_table" => nil},
      %{@v3_relation | "primary_key" => nil}
    ]

    for relation <- v3_malformed, placement <- [:source, :schema] do
      assert {:error, diagnostics} = Domain.validate(v3_domain(relation, placement))
      assert diagnostics.errors != []
    end

    runtime_malformed = [
      Map.merge(@runtime_relation, %{
        source_table: nil,
        primary_key: nil,
        fields: nil,
        columns: nil
      }),
      %{@runtime_relation | fields: nil},
      %{@runtime_relation | columns: nil},
      %{@runtime_relation | columns: 42},
      %{@runtime_relation | columns: %{id: 42}},
      %{@runtime_relation | source_table: nil},
      %{@runtime_relation | primary_key: nil}
    ]

    for relation <- runtime_malformed, placement <- [:source, :schema] do
      assert {:error, errors} =
               DomainValidator.validate_domain(runtime_domain(relation, placement))

      assert errors != []
    end
  end

  test "portable source metadata validates valid values and rejects invalid values in Domain v3" do
    for kind <- ["table", "view", "materialized_view"] do
      relation = Map.put(@v3_relation, "source_kind", kind)
      assert {:ok, _, _} = Domain.validate(v3_domain(relation, :source))
    end

    for {key, value} <- [
          {"source_kind", "alien"},
          {"source_kind", nil},
          {"readonly", true}
        ],
        placement <- [:source, :schema] do
      domain = v3_domain(Map.put(@v3_relation, key, value), placement)
      assert {:error, diagnostics} = Domain.validate(domain)
      assert diagnostics.errors != []
    end
  end

  test "utc_datetime columns accept naive_utc storage in Domain v3 and runtime validator" do
    for placement <- [:source, :schema] do
      v3_col = %{"type" => "utc_datetime", "storage" => "naive_utc"}
      assert {:ok, _, _} = Domain.validate(v3_domain(with_v3_column(v3_col), placement))

      rt_col = %{type: :utc_datetime, storage: :naive_utc}

      assert :ok =
               DomainValidator.validate_domain(runtime_domain(with_rt_column(rt_col), placement))
    end
  end

  test "storage is rejected off utc_datetime, on computed columns, and for other values" do
    for column <- [
          %{"type" => "naive_datetime", "storage" => "naive_utc"},
          %{"type" => "string", "storage" => "naive_utc"},
          %{"type" => "utc_datetime", "storage" => "zoned"},
          %{"type" => "utc_datetime", "storage" => "NAIVE_UTC"},
          %{"type" => "utc_datetime", "storage" => nil},
          %{"type" => "utc_datetime", "storage" => ["naive_utc"]}
        ],
        placement <- [:source, :schema] do
      assert {:error, diagnostics} = Domain.validate(v3_domain(with_v3_column(column), placement))
      assert diagnostics.errors != []
    end

    for {column, message} <- [
          {%{type: :naive_datetime, storage: :naive_utc}, "is not a utc_datetime column"},
          {%{type: :string, storage: "naive_utc"}, "is not a utc_datetime column"},
          {%{type: :utc_datetime, storage: :zoned}, "must be naive_utc"}
        ] do
      assert {:error, errors} =
               DomainValidator.validate_domain(runtime_domain(with_rt_column(column), :source))

      assert Enum.any?(
               errors,
               &(match?(%{code: :invalid_column_storage}, &1) and &1.message =~ message)
             )
    end
  end

  test "non-map domains and relations produce structured errors" do
    for invalid <- [nil, [], "items"] do
      assert {:error, _} = Domain.validate(invalid)
      assert {:error, _} = DomainValidator.validate_domain(invalid)
      assert {:error, _} = DomainValidator.validate_domain(%{source: invalid, schemas: %{}})

      assert {:error, _} =
               DomainValidator.validate_domain(%{source: @runtime_relation, schemas: invalid})

      assert {:error, _} = DomainValidator.validate_domain(runtime_domain(invalid, :schema))
    end
  end

  defp with_v3_column(column) do
    put_in(@v3_relation, ["columns", "created_at"], column)
  end

  defp with_rt_column(column) do
    %{@runtime_relation | fields: [:id, :created_at]}
    |> put_in([:columns, :created_at], column)
  end

  defp v3_domain(relation, :source),
    do: %{"schema_version" => 3, "name" => "shapes", "source" => relation}

  defp v3_domain(relation, :schema),
    do: %{
      "schema_version" => 3,
      "name" => "shapes",
      "source" => @v3_relation,
      "schemas" => %{"other" => relation}
    }

  defp runtime_domain(relation, :source),
    do: %{name: "Shapes", source: relation, schemas: %{}, joins: %{}}

  defp runtime_domain(relation, :schema),
    do: %{name: "Shapes", source: @runtime_relation, schemas: %{other: relation}, joins: %{}}
end
