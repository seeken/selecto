defmodule Selecto.DomainCheckTest do
  use ExUnit.Case, async: false
  alias Selecto.Domain
  @corpus Path.expand("fixtures/domain_check/v1.json", __DIR__) |> File.read!() |> Jason.decode!()

  def baseline do
    %{
      "schema_version" => 2,
      "name" => "Items",
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "columns" => %{
          "id" => %{"type" => "integer", "description" => "Identifier"},
          "org_id" => %{"type" => "integer", "description" => "Organization"},
          "name" => %{"type" => "string", "description" => "Display name"}
        },
        "associations" => %{}
      },
      "schemas" => %{},
      "joins" => %{}
    }
  end

  def input(%{"input_recipe" => recipe}) do
    doc = baseline()
    count = recipe["count"]

    case recipe["kind"] do
      "bytes" ->
        text = Jason.encode!(doc)
        text <> String.duplicate(" ", count - byte_size(text))

      "string" ->
        Map.put(doc, "name", String.duplicate("x", count))

      "key" ->
        Map.put(doc, "extensions", %{String.duplicate("x", count) => 0})

      "depth" ->
        leaf = if recipe["leaf"] == "scalar", do: 0, else: %{}
        tree = Enum.reduce(2..count, leaf, fn _, node -> %{"deep" => node} end)
        Map.put(doc, "extensions", tree)
    end
  end

  def input(probe), do: probe["document"]

  for probe <- @corpus["cases"] do
    @probe probe
    test "shared normative probe #{probe["id"]}" do
      doc = input(@probe)

      opts =
        if Map.has_key?(@probe, "adapter_config"),
          do: [adapter_config: @probe["adapter_config"]],
          else: []

      result = Domain.check(doc, opts)
      sig = fn list -> Enum.map(list, &Map.take(&1, ["code", "path"])) end
      assert sig.(result["errors"]) == @probe["expected_errors"]
      assert sig.(result["warnings"]) == @probe["expected_warnings"]

      assert sig.(Map.get(result, "adapter_errors", [])) ==
               Map.get(@probe, "expected_adapter_errors", [])

      assert Map.has_key?(result, "adapter_errors") == Map.has_key?(@probe, "adapter_config")
      assert result["domain"] == @probe["expected_domain"]
      assert result["schema_version"] == @probe["expected_schema_version"]
      assert result == Domain.check(doc, opts)
      json = if is_binary(doc), do: doc, else: Jason.encode!(doc)
      loaded = Domain.load_json(json)
      assert match?({:ok, _}, loaded) == (result["errors"] == [])

      if result["valid"] do
        assert Map.has_key?(result, "fingerprint")

        if result["schema_version"] == 2 do
          assert {:ok, %{domain_fingerprint: fingerprint}} = loaded
          assert result["fingerprint"] == fingerprint
        else
          assert result["fingerprint"] == nil
        end
      else
        refute Map.has_key?(result, "fingerprint")
      end
    end
  end

  test "raw sibling declarations survive a schema-shape refusal" do
    doc =
      baseline()
      |> put_in(["source", "field_order"], ["id"])
      |> put_in(["source", "columns", "name", "items"], "integer")
      |> Map.put("rules", %{
        "schema" => "selecto.data_rules.v1",
        "definitions" => %{
          "bad" => %{"version" => 1, "test" => %{"op" => "unsupported"}}
        },
        "normalizers" => %{},
        "bindings" => %{}
      })

    result = Domain.check(doc)

    assert Enum.map(result["errors"], & &1["code"]) == [
             "unsupported_rule_operator",
             "invalid_domain",
             "invalid_field_order"
           ]

    assert {:error, _} = Domain.load_json(Jason.encode!(doc))
  end

  test "an invalid rule definition does not hide another binding's unknown subject" do
    doc =
      Map.put(baseline(), "rules", %{
        "schema" => "selecto.data_rules.v1",
        "definitions" => %{
          "bad" => %{"version" => 1, "test" => %{"op" => "unsupported"}},
          "present" => %{"version" => 1, "test" => %{"op" => "presence.required"}}
        },
        "normalizers" => %{},
        "bindings" => %{
          "subject" => %{
            "subject" => %{"scope" => "candidate", "path" => ["absent"]},
            "rule" => %{"id" => "present", "version" => 1}
          }
        }
      })

    assert Enum.map(Domain.check(doc)["errors"], & &1["code"]) == [
             "invalid_data_rules_contract",
             "unsupported_rule_operator"
           ]

    assert {:error, _} = Domain.load_json(Jason.encode!(doc))
  end

  test "write operation masks use the write compiler's admission" do
    doc =
      Map.put(baseline(), "writes", %{"fields" => %{"name" => %{"required_on" => ["delete"]}}})

    assert [
             %{
               "code" => "invalid_write_field_operation",
               "path" => ["writes", "fields", "name", "required_on"]
             }
           ] = Domain.check(doc)["errors"]

    assert {:error, _} = Domain.load_json(Jason.encode!(doc))
  end

  test "loader error projection keeps fixed text and never reparses a depth refusal" do
    text = String.duplicate("[", 200_000)
    assert {:error, error} = Domain.load_json(text)
    assert error.code == :invalid_domain
    assert error.details.errors == [%{code: :domain_input_too_deep, path: []}]

    doc =
      put_in(baseline(), ["source", "columns", "name", "computed"], %{
        "kind" => "private_scalar_canary"
      })

    assert {:error, error} = Domain.load_json(Jason.encode!(doc))
    refute inspect(error) =~ "private_scalar_canary"
    assert Enum.all?(error.details.errors, &(Enum.sort(Map.keys(&1)) == [:code, :path]))
  end

  test "numeric version one includes JSON's equivalent floating representation" do
    doc =
      baseline()
      |> Map.put("schema_version", 1.0)
      |> put_in(["source", "fields"], ["id", "org_id", "name"])

    assert %{"valid" => true, "schema_version" => 1, "fingerprint" => nil} = Domain.check(doc)
    assert {:ok, _} = Domain.load_json(Jason.encode!(doc))
  end

  test "non JSON terms are refused at their submitted location before normalization" do
    for value <- [self(), make_ref(), fn -> :ok end, %URI{}, {:tuple}] do
      result = Domain.check(put_in(baseline(), ["extensions"], %{"bad" => value}))
      assert [%{"code" => "invalid_domain", "path" => ["extensions", "bad"]}] = result["errors"]
    end
  end

  test "JSON identifier dictionaries never intern submitted names" do
    before = :erlang.system_info(:atom_count)

    for i <- 1..200 do
      doc = baseline() |> Map.put("extensions", %{"payload_#{i}" => "data_#{i}"})
      assert Domain.check(doc)["valid"]
    end

    assert :erlang.system_info(:atom_count) - before < 10
  end
end
