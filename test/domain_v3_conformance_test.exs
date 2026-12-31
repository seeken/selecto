defmodule Selecto.DomainV3ConformanceTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Compile
  alias Selecto.Domain.V3.Decode
  alias Selecto.Domain.V3.Overlay
  alias Selecto.Domain.V3.Values

  @cases_path Path.expand("fixtures/domain-v3/domain.cases.json", __DIR__)
  @cases @cases_path |> File.read!() |> Decode.decode!()
  @base @cases["base"]

  defp finding_pairs(findings) do
    Enum.map(findings, fn
      %{code: code, pointer: pointer} -> {code, pointer}
      %{"code" => code, "pointer" => pointer} -> {code, pointer}
    end)
  end

  describe "domain.cases.json accepted cases" do
    for entry <- @cases["accepted"] do
      @entry entry
      test "accepted/#{entry["id"]}" do
        document = Decode.merge_patch(@base, @entry["change"])
        got = Check.check(document)

        assert got == [],
               "expected accepted for #{@entry["id"]}, got findings: #{inspect(got)}"

        want_warnings = finding_pairs(@entry["warnings"] || [])
        got_warnings = finding_pairs(Check.warnings(document))

        assert got_warnings == want_warnings,
               "warnings mismatch for #{@entry["id"]}:\ngot:  #{inspect(got_warnings)}\nwant: #{inspect(want_warnings)}"
      end
    end
  end

  describe "domain.cases.json refused cases" do
    for entry <- @cases["refused"] do
      @entry entry
      test "refused/#{entry["id"]}" do
        document = Decode.merge_patch(@base, @entry["change"])
        want = finding_pairs(@entry["findings"] || [])
        assert want != [], "refused case #{@entry["id"]} must declare findings"

        got = finding_pairs(Check.check(document))

        assert got == want,
               "findings mismatch for #{@entry["id"]}:\ngot:  #{inspect(got)}\nwant: #{inspect(want)}"
      end
    end
  end

  describe "domain.cases.json beside cases" do
    @beside_other @cases["beside"]["other"]

    for {entry, idx} <- Enum.with_index(@cases["beside"]["cases"]) do
      @entry entry
      test "beside/#{idx}/#{entry["id"]}" do
        document = Decode.merge_patch(@base, @entry["change"])

        others =
          Enum.map(@entry["others"] || [], fn other_change ->
            Decode.merge_patch(@beside_other, other_change)
          end)

        for each <- [document | others] do
          assert Check.check(each) == [],
                 "beside domain #{inspect(each["name"])} was refused: #{inspect(Check.check(each))}"
        end

        want = finding_pairs(@entry["warnings"] || [])
        got = finding_pairs(Check.beside(document, others))

        assert got == want,
               "beside warnings mismatch for #{@entry["id"]}:\ngot:  #{inspect(got)}\nwant: #{inspect(want)}"
      end
    end
  end

  describe "domain.cases.json explorer cases" do
    for {entry, idx} <- Enum.with_index(@cases["explorer"]) do
      @entry entry
      test "explorer/#{idx}/#{entry["id"]}" do
        document =
          @base
          |> Decode.merge_patch(@entry["change"])
          |> Decode.merge_patch(%{"annotations" => %{"explorer" => @entry["settings"]}})

        assert Check.check(document) == [],
               "core refused explorer case #{@entry["id"]}: #{inspect(Check.check(document))}"

        want = finding_pairs(@entry["findings"] || [])
        got = finding_pairs(Check.check_explorer(document))

        assert got == want,
               "explorer findings mismatch for #{@entry["id"]}:\ngot:  #{inspect(got)}\nwant: #{inspect(want)}"
      end
    end
  end

  describe "domain.cases.json overlays cases" do
    @overlay_base @cases["overlays"]["base"]

    for {entry, idx} <- Enum.with_index(@cases["overlays"]["cases"]) do
      @entry entry
      test "overlays/#{idx}/#{entry["id"]}" do
        base = Decode.merge_patch(@overlay_base, @entry["base_change"])
        overlays = @entry["overlays"] || []
        want_findings = finding_pairs(@entry["findings"] || [])
        want_result = @entry["result"]

        case Overlay.compose(base, overlays) do
          {:ok, result} ->
            assert want_findings == [],
                   "expected findings #{inspect(want_findings)} for #{@entry["id"]}, got ok"

            assert want_result != nil

            assert Decode.json_equal?(result, want_result),
                   "overlay result mismatch for #{@entry["id"]}:\ngot:  #{inspect(result)}\nwant: #{inspect(want_result)}"

          {:error, findings} ->
            assert want_result == nil,
                   "expected ok result for #{@entry["id"]}, got findings: #{inspect(findings)}"

            got = finding_pairs(findings)

            assert got == want_findings,
                   "overlay findings mismatch for #{@entry["id"]}:\ngot:  #{inspect(got)}\nwant: #{inspect(want_findings)}"
        end
      end
    end
  end

  describe "strict decoding, exact numbers, and edge cases outside fixtures" do
    test "rejects duplicate object keys at root and nested objects with exact pointer" do
      assert {:error, %{code: "invalid_domain", pointer: "/name"}} =
               Decode.decode(~s({"schema_version":3,"name":"a","name":"b"}))

      assert {:error, %{code: "invalid_domain", pointer: "/source/columns/id/type"}} =
               Decode.decode(
                 ~s({"schema_version":3,"name":"orders","source":{"columns":{"id":{"type":"integer","type":"string"}}}})
               )

      result = Selecto.Domain.check(~s({"schema_version":3,"name":"a","name":"b"}))
      assert result["valid"] == false

      assert [%{"code" => "invalid_domain", "pointer" => "/name"}] =
               Enum.map(result["errors"], &Map.take(&1, ["code", "pointer"]))
    end

    test "preserves exact number distinctions for integer/decimal and IEEE-754 double checks" do
      for word <- ["1.00000000000000000001", "1e-9999999", "1e9999999", "9007199254740993"] do
        {:ok, num} = Decode.decode_any(word)
        assert {:error, _} = Values.written("integer", num), "#{word} should not pass as integer"
        refute Decode.exact_double?(num), "#{word} should not be an exact double"
      end

      for word <- ["0.1", "1.5", "0e9999999", "9007199254740992", "9007199254740994"] do
        {:ok, num} = Decode.decode_any(word)
        assert Decode.exact_double?(num), "#{word} should be an exact double"
      end

      assert {:ok, non_double_float} = Decode.decode_any("0.10000000000000001")
      refute Decode.exact_double?(non_double_float)

      assert :extension_not_installed in Selecto.Error.Codes.all()

      assert Values.plainly("1e-2") == "0.01"
      assert Values.plainly("1.5E3") == "1500"
      assert Values.plainly("0.5") == "0.5"
    end

    test "cases outside JSON merge patch (null default, null-byte json key, empty list, faulty base)" do
      doc =
        Map.put(@base, "actions", %{
          "ship" => %{
            "host" => %{"command" => "ship"},
            "targets" => %{"max" => 4},
            "groups" => %{"inputs" => %{"carrier" => %{"type" => "string", "default" => nil}}}
          }
        })

      assert [%{pointer: "/actions/ship/groups/inputs/carrier/default"}] = Check.check(doc)

      doc_json =
        @base
        |> Decode.merge_patch(%{"source" => %{"columns" => %{"data" => %{"type" => "json"}}}})
        |> Map.put("required_filters", [["json_contains", "data", %{"\x00flag" => true}]])

      assert {:ok, composed} = Overlay.compose(doc_json, [%{}])
      assert Decode.json_equal?(composed, doc_json)

      assert {:ok, with_empty} = Overlay.compose(@base, [%{"required_filters" => []}])
      assert with_empty["required_filters"] == []

      bad_base = Map.put(@base, "required_filters", "bad")

      assert {:error, [_ | _]} =
               Overlay.compose(bad_base, [%{"required_filters" => [["eq", "id", 1]]}])

      multi_rf = Map.put(@base, "required_filters", [["eq", "id", 1], ["eq", "status", "open"]])

      assert {:error, [%{code: "overlay_changes_base", pointer: "/required_filters"}]} =
               Overlay.compose(multi_rf, [%{"required_filters" => nil}])
    end

    test "fingerprint ignores annotations and is deterministic" do
      fp1 = Decode.fingerprint(@base)
      fp2 = Decode.fingerprint(Map.put(@base, "annotations", %{"note" => "hello"}))
      assert byte_size(fp1) == 64
      assert fp1 == fp2
    end

    test "unknown extensions are rejected with unsupported_feature" do
      with_ext = Map.put(@base, "extensions", %{"mystery" => %{"on" => true}})

      assert {:error, [%{code: "unsupported_feature", pointer: "/extensions/mystery"}]} =
               Compile.compile(with_ext)
    end

    test "overlay may replace a through between guard with refers_to, and between ignores derived or owned targets" do
      base =
        Decode.merge_patch(@cases["overlays"]["base"], %{
          "source" => %{
            "associations" => %{
              "customer" => nil,
              "region" => %{
                "to" => "regions",
                "cardinality" => "one",
                "join" => "left",
                "through" => %{
                  "schema" => "customers",
                  "from" => %{"customer_id" => "id"},
                  "to" => %{"region_id" => "id"}
                }
              }
            }
          },
          "schemas" => %{
            "customers" => %{"columns" => %{"region_id" => %{"type" => "bigint"}}},
            "regions" => %{
              "source_table" => "regions",
              "primary_key" => "id",
              "rows" => "shared",
              "columns" => %{
                "id" => %{"type" => "bigint"},
                "name" => %{"type" => "string"}
              }
            }
          },
          "default_selected" => ["id"]
        })

      assert Check.check(base) == []

      # Removing region while keeping the check via refers_to on customer_id succeeds
      overlay = %{
        "source" => %{
          "associations" => %{"region" => nil},
          "columns" => %{"customer_id" => %{"refers_to" => "customers"}}
        }
      }

      assert {:ok, composed} = Overlay.compose(base, [overlay])
      assert composed["source"]["columns"]["customer_id"]["refers_to"] == "customers"

      # Check.between/3 returns nil when the intermediate schema is derived
      derived_doc =
        Decode.merge_patch(@base, %{
          "schemas" => %{
            "status_rows" => %{
              "primary_key" => "code",
              "columns" => %{
                "code" => %{"type" => "string"},
                "region_id" => %{"type" => "bigint"}
              },
              "values" => [%{"code" => "open", "region_id" => 1}]
            },
            "regions" => %{
              "source_table" => "regions",
              "primary_key" => "id",
              "rows" => "shared",
              "columns" => %{"id" => %{"type" => "bigint"}}
            }
          },
          "source" => %{
            "associations" => %{
              "status_region" => %{
                "to" => "regions",
                "cardinality" => "one",
                "join" => "left",
                "through" => %{
                  "schema" => "status_rows",
                  "from" => %{"status" => "code"},
                  "to" => %{"region_id" => "id"}
                }
              }
            }
          }
        })

      state = derived_doc |> Check.new_state() |> Check.read()
      assoc = state.tables["source"]["associations"]["status_region"]
      assert Check.between(state, "source", assoc) == nil
    end
  end

  describe "compilation and Selecto integration" do
    test "Selecto.Domain.check/1, validate/1, compose/2, load_json/1, and Selecto.configure/3 work on v3 base" do
      json = Jason.encode!(@base)

      checked = Selecto.Domain.check(json)
      assert checked["valid"] == true
      assert checked["schema_version"] == 3
      assert checked["domain"] == "orders"
      assert checked["errors"] == []
      assert checked["fingerprint"] == Decode.fingerprint(@base)

      assert {:ok, validated, diagnostics} = Selecto.Domain.validate(@base)
      assert validated.schema_version == 3
      assert validated.domain_fingerprint == Decode.fingerprint(@base)
      assert diagnostics.errors == []

      assert {:ok, composed, comp_diag} =
               Selecto.Domain.compose(@base, [%{"label" => "Customer Orders"}])

      assert composed.domain["label"] == "Customer Orders"
      assert comp_diag.errors == []

      assert {:ok, loaded} = Selecto.Domain.load_json(json)
      assert loaded.schema_version == 3
      assert loaded.name == "orders"
      assert loaded.domain_fingerprint == Decode.fingerprint(@base)
      assert loaded.source.source_table == "orders"
      assert loaded.source.tenant_field == "tenant_id"
      assert Map.has_key?(loaded.schemas, "customers")
      assert Map.has_key?(loaded.joins, "customer")

      assert {:ok, %Selecto{} = selecto} = Selecto.configure(loaded, :mock_connection)
      assert selecto.domain.name == "orders"
      assert selecto.domain.schema_version == 3

      assert {:ok, %Selecto{} = direct} = Selecto.configure(@base, :mock_connection)
      assert direct.domain.name == "orders"
      assert direct.domain.domain_fingerprint == Decode.fingerprint(@base)
    end

    test "compiles and configures v3 domains with inline tables, derived tables, and shared/all-tenants modes" do
      # Inline table inside an association + derived values table
      enriched =
        Decode.merge_patch(@base, %{
          "schemas" => %{
            "statuses" => %{
              "primary_key" => "code",
              "columns" => %{
                "code" => %{"type" => "string"},
                "title" => %{"type" => "string"}
              },
              "values" => [
                %{"code" => "open", "title" => "Open"},
                %{"code" => "closed", "title" => "Closed"}
              ]
            }
          },
          "source" => %{
            "associations" => %{
              "status_info" => %{
                "to" => "statuses",
                "cardinality" => "one",
                "join" => "left",
                "on" => %{"status" => "code"}
              },
              "inline_partner" => %{
                "cardinality" => "one",
                "join" => "left",
                "on" => %{"customer_id" => "id"},
                "to" => %{
                  "source_table" => "partners",
                  "primary_key" => "id",
                  "rows" => %{"tenant" => "tenant_id"},
                  "columns" => %{
                    "id" => %{"type" => "bigint"},
                    "tenant_id" => %{"type" => "bigint"},
                    "display_name" => %{"type" => "string"}
                  }
                }
              }
            }
          }
        })

      assert Check.check(enriched) == []
      assert {:ok, compiled} = Compile.compile(enriched)
      assert Map.has_key?(compiled.schemas, "statuses")
      assert compiled.schemas["statuses"].derived.kind == :values
      assert Map.has_key?(compiled.joins, "inline_partner")
      assert {:ok, %Selecto{} = sel} = Selecto.configure(compiled, :mock_connection)
      assert sel.domain.name == "orders"

      # All-tenants read-only domain
      all_tenants =
        @base
        |> Map.put("tenants", "all")
        |> Map.delete("writes")
        |> Map.delete("actions")

      assert Check.check(all_tenants) == []
      assert {:ok, compiled_all} = Compile.compile(all_tenants)
      assert compiled_all.tenants == "all"
      refute Map.get(compiled_all, :tenant_required, false)
      assert {:ok, %Selecto{}} = Selecto.configure(compiled_all, :mock_connection)

      # Column presentation metadata (value_tones) lowered by compiler
      tones = [
        %{"value" => "open", "tone" => "info"},
        %{"value" => "closed", "tone" => "success"}
      ]

      with_tones =
        Decode.merge_patch(@base, %{
          "source" => %{"columns" => %{"status" => %{"value_tones" => tones}}}
        })

      assert Check.check(with_tones) == []
      assert {:ok, compiled_tones} = Compile.compile(with_tones)
      assert compiled_tones.source.columns["status"].value_tones == tones
      assert {:ok, %Selecto{}} = Selecto.configure(compiled_tones, :mock_connection)
    end
  end
end
