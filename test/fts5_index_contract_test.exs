defmodule Selecto.Fts5IndexContractTest do
  use ExUnit.Case, async: true

  defp v3_domain do
    %{
      "schema_version" => 3,
      "name" => "people",
      "source" => %{
        "source_table" => "people",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}},
        "fts5_index" => %{"table" => "people_fts", "key" => "id"}
      }
    }
  end

  defp runtime_domain do
    %{
      source: %{
        source_table: "people",
        primary_key: :id,
        fields: [:id, :name],
        columns: %{id: %{type: :integer}, name: %{type: :string}},
        associations: %{},
        fts5_index: %{table: "people_fts", key: :id}
      },
      schemas: %{},
      joins: %{}
    }
  end

  test "Domain v3 refuses fts5_index as an unknown key while runtime Elixir domains preserve it" do
    assert {:error, diagnostics} = Selecto.Domain.validate(v3_domain())
    assert Enum.any?(diagnostics.errors, &(&1.code == "unknown_domain_key"))

    assert {:error, %Selecto.Error{code: :invalid_domain}} =
             Selecto.Domain.load_json(Jason.encode!(v3_domain()))

    authored = runtime_domain()
    assert {:ok, normalized, _} = Selecto.Domain.validate_runtime(authored)
    assert normalized.source.fts5_index == authored.source.fts5_index
  end

  test "index declaration is closed and refers to one public stored integer root key" do
    for invalid <- [
          put_in(v3_domain(), ["source", "fts5_index"], "people_fts"),
          put_in(v3_domain(), ["source", "fts5_index"], %{"table" => "people_fts"}),
          put_in(v3_domain(), ["source", "fts5_index"], %{
            "table" => "people_fts",
            "key" => "id",
            "grant" => true
          })
        ] do
      assert {:error, diagnostics} = Selecto.Domain.validate(invalid)
      assert diagnostics.errors != []
      refute Enum.any?(diagnostics.errors, &(&1.code == :invalid_schema_version))
    end

    for invalid <- [
          put_in(runtime_domain(), [:source, :fts5_index], "people_fts"),
          put_in(runtime_domain(), [:source, :fts5_index], %{table: "people_fts"}),
          put_in(runtime_domain(), [:source, :fts5_index], %{
            table: "people_fts",
            key: :id,
            grant: true
          }),
          put_in(runtime_domain(), [:source, :fts5_index], %{table: "temp.people_fts", key: :id}),
          put_in(runtime_domain(), [:source, :fts5_index], %{table: "people_fts", key: :name}),
          put_in(runtime_domain(), [:source, :primary_key], [:id, :name]),
          put_in(runtime_domain(), [:source, :columns, :id, :type], :string),
          put_in(runtime_domain(), [:source, :columns, :id, :internal], true),
          put_in(runtime_domain(), [:source, :columns, :id, :computed], %{
            kind: :predicate,
            expression: ["eq", "name", "ada"]
          })
        ] do
      assert {:error, diagnostics} = Selecto.Domain.validate_runtime(invalid)
      assert Enum.any?(diagnostics.errors, &(&1.code == :invalid_fts5_index))
    end
  end

  test "normalization never supplies an undeclared index" do
    authored = update_in(v3_domain(), ["source"], &Map.delete(&1, "fts5_index"))
    assert {:ok, normalized, _} = Selecto.Domain.validate(authored)
    refute Map.has_key?(normalized.source, "fts5_index")
  end
end
