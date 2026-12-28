defmodule Selecto.JsonFunctionsTest do
  use ExUnit.Case, async: true
  alias Selecto.Domain

  @function %{
    "kind" => "scalar",
    "sql_name" => "lower",
    "reads" => "none",
    "args" => [%{"name" => "value", "type" => "string", "source" => "selector"}],
    "returns" => "string",
    "allowed_in" => ["select"]
  }

  defp json(spec) do
    Jason.encode!(%{
      "schema_version" => 3,
      "name" => "names",
      "source" => %{
        "source_table" => "people",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{"id" => %{"type" => "integer"}, "name" => %{"type" => "string"}}
      },
      "functions" => %{"fold" => spec}
    })
  end

  test "a JSON function compiles like the native declaration" do
    assert {:ok, domain} = Domain.load_json(json(@function))

    assert domain.functions["fold"].kind == :scalar
    assert domain.functions["fold"].sql_name == "lower"
    assert domain.functions["fold"].returns == :string
    assert domain.functions["fold"].allowed_in == [:select]

    assert domain.functions["fold"].args == [
             %{name: "value", type: :string, source: :selector}
           ]

    assert :ok = Selecto.DomainValidator.validate_domain(domain)
    query = Selecto.configure!(domain, :mock_connection)

    assert {sql, []} =
             query |> Selecto.select([Selecto.udf("fold", ["name"])]) |> Selecto.to_sql()

    assert sql =~ "lower("

    assert {:error, %{code: :argument_type_mismatch}} =
             Selecto.FunctionSpec.resolve(query, "fold", ["id"], :select)

    assert {:error, _} = Selecto.FunctionSpec.resolve(query, "fold", ["name", "name"], :select)
  end

  test "predicate and table functions keep their return types" do
    assert {:ok, domain} =
             Domain.load_json(
               json(%{
                 @function
                 | "kind" => "predicate",
                   "returns" => "boolean",
                   "allowed_in" => ["filter"]
               })
             )

    assert domain.functions["fold"].returns == :boolean

    assert {:ok, domain} =
             Domain.load_json(
               json(%{
                 @function
                 | "kind" => "table",
                   "returns" => %{"columns" => %{"value" => %{"type" => "integer"}}},
                   "allowed_in" => ["table"]
               })
             )

    assert domain.functions["fold"].returns.columns["value"].type == :integer
  end

  test "reject unknown keys, argument types, sources, sites and unsafe names" do
    arg = hd(@function["args"])

    for bad <- [
          Map.put(@function, "other", true),
          Map.put(@function, "overloads", [
            %{"args" => [arg], "returns" => "string", "other" => true}
          ]),
          Map.put(@function, "overloads", [
            %{"args" => [arg], "returns" => "string", "sql_name" => "bad()"}
          ]),
          %{@function | "args" => [Map.put(arg, "other", true)]},
          %{@function | "args" => [%{arg | "type" => "mystery"}]},
          %{@function | "args" => [%{arg | "source" => "mystery"}]},
          %{@function | "args" => ["mystery"]},
          %{@function | "allowed_in" => ["other"]},
          %{@function | "sql_name" => "bad()"}
        ] do
      assert {:error, _} = Domain.load_json(json(bad))
      assert {:error, _} = Domain.validate_json(json(bad))
    end
  end
end
