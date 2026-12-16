defmodule Selecto.Rule.NativeNifTest do
  use ExUnit.Case, async: true

  alias Selecto.Analytics.Native
  alias Selecto.Rule.{Budget, Contract, Evaluator}

  defp stress_contract do
    {:ok, contract} =
      Contract.compile_rules(%{
        "schema" => "selecto.data_rules.v1",
        "definitions" => %{
          "sku_pattern" => %{
            "version" => 1,
            "test" => %{
              "op" => "text.pattern",
              "profile" => "ascii_v1",
              "pattern" => "[A-Z]{2,4}-[0-9]{4,6}(-[A-Z0-9]{2})?",
              "match" => "full"
            },
            "message" => %{"key" => "sku.pattern", "default" => "bad sku"}
          },
          "display_ok" => %{
            "version" => 1,
            "test" => %{
              "op" => "all",
              "rules" => [
                %{"op" => "text.nonblank"},
                %{"op" => "text.length", "min" => 3, "max" => 120, "unit" => "unicode_scalar"}
              ]
            }
          },
          "priority_search" => %{
            "version" => 1,
            "test" => %{
              "op" => "text.pattern",
              "profile" => "ascii_v1",
              "pattern" => "PRIORITY-[0-9]{2}|URGENT",
              "match" => "search"
            }
          },
          "coupon_or_null" => %{
            "version" => 1,
            "test" => %{
              "op" => "any",
              "rules" => [
                %{"op" => "value.eq", "value" => nil},
                %{
                  "op" => "all",
                  "rules" => [
                    %{"op" => "text.prefix", "text" => "PROMO-"},
                    %{"op" => "text.length", "min" => 8, "max" => 24}
                  ]
                }
              ]
            }
          },
          "ledger_range_big" => %{
            "version" => 1,
            "test" => %{
              "op" => "number.range",
              "min" => "0",
              "max" => "99999999999999999999.9999",
              "include_min" => true,
              "include_max" => true
            }
          },
          "ledger_step" => %{
            "version" => 1,
            "test" => %{"op" => "number.multiple_of", "factor" => "0.0025"}
          },
          "items_unique" => %{
            "version" => 1,
            "test" => %{
              "op" => "collection.unique_by",
              "paths" => [["sku"], ["variant", "size"]]
            }
          },
          "items_sum" => %{
            "version" => 1,
            "test" => %{
              "op" => "collection.sum",
              "path" => ["line_total"],
              "min" => "0.01",
              "max" => "999999999999999999999.9999"
            }
          },
          "net_lte_gross" => %{
            "version" => 1,
            "test" => %{
              "op" => "value.compare_path",
              "path" => ["pricing", "gross"],
              "comparison" => "lte"
            }
          },
          "not_fraud" => %{
            "version" => 1,
            "test" => %{
              "op" => "not",
              "rule" => %{
                "op" => "path.test",
                "path" => ["risk", "flag"],
                "test" => %{"op" => "value.eq", "value" => "fraud"}
              }
            }
          }
        },
        "normalizers" => %{
          "trim_upper" => %{
            "version" => 1,
            "steps" => [
              %{"op" => "text.trim", "profile" => "ascii_whitespace_v1"},
              %{"op" => "text.uppercase", "profile" => "ascii_v1"}
            ]
          },
          "trim_lf_nfc" => %{
            "version" => 1,
            "steps" => [
              %{"op" => "text.trim", "profile" => "ascii_whitespace_v1"},
              %{"op" => "text.line_endings"},
              %{"op" => "text.nfc", "profile" => "unicode_nfc_v1"}
            ]
          },
          "trim_empty_null" => %{
            "version" => 1,
            "steps" => [
              %{"op" => "text.trim", "profile" => "ascii_whitespace_v1"},
              %{"op" => "text.empty_to_null"}
            ]
          }
        },
        "bindings" => %{
          "in_sku" => %{
            "subject" => %{"scope" => "input", "path" => ["sku"]},
            "operations" => ["insert", "update"],
            "normalizer" => %{"id" => "trim_upper", "version" => 1},
            "rule" => %{"id" => "sku_pattern", "version" => 1},
            "enforcement" => "required"
          },
          "in_display" => %{
            "subject" => %{"scope" => "input", "path" => ["display_name"]},
            "operations" => ["insert", "update"],
            "normalizer" => %{"id" => "trim_lf_nfc", "version" => 1},
            "rule" => %{"id" => "display_ok", "version" => 1},
            "enforcement" => "required"
          },
          "in_coupon" => %{
            "subject" => %{"scope" => "input", "path" => ["coupon_code"]},
            "operations" => ["insert", "update"],
            "normalizer" => %{"id" => "trim_empty_null", "version" => 1},
            "rule" => %{"id" => "coupon_or_null", "version" => 1},
            "enforcement" => "required"
          },
          "in_banner" => %{
            "subject" => %{"scope" => "input", "path" => ["banner"]},
            "operations" => ["insert", "update"],
            "condition" => %{
              "op" => "path.test",
              "path" => ["expedited"],
              "test" => %{"op" => "value.eq", "value" => true}
            },
            "rule" => %{"id" => "priority_search", "version" => 1},
            "enforcement" => "required"
          },
          "cand_balance_range" => %{
            "subject" => %{"scope" => "candidate", "path" => ["ledger_balance"]},
            "operations" => ["insert"],
            "rule" => %{"id" => "ledger_range_big", "version" => 1},
            "enforcement" => "required"
          },
          "cand_balance_step" => %{
            "subject" => %{"scope" => "candidate", "path" => ["ledger_balance"]},
            "operations" => ["insert"],
            "rule" => %{"id" => "ledger_step", "version" => 1},
            "enforcement" => "required"
          },
          "cand_items_unique" => %{
            "subject" => %{"scope" => "candidate", "path" => ["items"]},
            "operations" => ["insert"],
            "rule" => %{"id" => "items_unique", "version" => 1},
            "enforcement" => "required"
          },
          "cand_items_sum" => %{
            "subject" => %{"scope" => "candidate", "path" => ["items"]},
            "operations" => ["insert"],
            "rule" => %{"id" => "items_sum", "version" => 1},
            "enforcement" => "required"
          },
          "cand_net_lte_gross" => %{
            "subject" => %{"scope" => "candidate", "path" => ["pricing", "net"]},
            "operations" => ["insert"],
            "rule" => %{"id" => "net_lte_gross", "version" => 1},
            "enforcement" => "required"
          },
          "cand_not_fraud" => %{
            "subject" => %{"scope" => "candidate", "path" => ["risk"]},
            "operations" => ["insert"],
            "rule" => %{"id" => "not_fraud", "version" => 1},
            "enforcement" => "required"
          },
          "txn_balance" => %{
            "subject" => %{"scope" => "transaction", "path" => ["ledger_balance"]},
            "operations" => ["insert"],
            "rule" => %{"id" => "ledger_range_big", "version" => 1},
            "enforcement" => "required"
          }
        }
      })

    contract
  end

  test "compiled plan attaches native NIF resource when NIF is loaded" do
    contract = stress_contract()

    {:direct, {_, _, _, native_ref, _, _, _}} =
      contract.compiled.by_scope_op[{"candidate", "insert"}]

    if Native.loaded?() do
      assert is_reference(native_ref)
    else
      assert is_nil(native_ref)
    end
  end

  test "exact parity with reference evaluator across mutating NFC, clean Latin-1, >18-digit decimals, and 32-item collections" do
    contract = stress_contract()
    ref_contract = %{contract | compiled: nil}

    items_ok =
      for j <- 0..31 do
        %{
          "sku" => "ITM-#{j}",
          "variant" => %{"size" => Enum.at(["S", "M", "L", "XL"], rem(j, 4))},
          "line_total" => "#{1_000_000_000_000_000_000 + j}.25"
        }
      end

    items_dup = List.replace_at(items_ok, 31, hd(items_ok))

    cases = [
      # Mutating NFC + CRLF + trim_upper + trim_empty_null -> nil
      {"input", [operation: "insert"],
       %{
         "sku" => "  ab-12345-x1  ",
         "display_name" => "  Cafe\u0301\r\nRe\u0301sume\u0301  ",
         "coupon_code" => "   ",
         "expedited" => true,
         "banner" => "NOTICE: PRIORITY-42"
       }},
      # Clean Latin-1 NFC (zero-copy CoW path) + false condition
      {"input", [operation: "insert"],
       %{
         "sku" => "AB-12345-X1",
         "display_name" => "Café\nRésumé",
         "coupon_code" => nil,
         "expedited" => false,
         "banner" => "normal"
       }},
      # Candidate passing with >18-digit decimals and 32 unique items
      {"candidate", [operation: "insert"],
       %{
         "ledger_balance" => "12345678901234567001.0025",
         "items" => items_ok,
         "pricing" => %{
           "net" => "499999999999999999900.25",
           "gross" => "500000000000000000000.50"
         },
         "risk" => %{"flag" => "clean"}
       }},
      # Candidate failing duplicate unique_by, quarter-cent step, and fraud
      {"candidate", [operation: "insert"],
       %{
         "ledger_balance" => "12345678901234567001.0001",
         "items" => items_dup,
         "pricing" => %{
           "net" => "500000000000000000100.25",
           "gross" => "500000000000000000000.50"
         },
         "risk" => %{"flag" => "fraud"}
       }},
      # Candidate with >38-digit decimal (exceeds i128, seamlessly falls back to BEAM bigint)
      {"candidate", [operation: "insert"],
       %{
         "ledger_balance" => "0." <> String.duplicate("0", 40) <> "25",
         "items" => items_ok,
         "pricing" => %{
           "net" => "100.00",
           "gross" => "200.00"
         },
         "risk" => %{"flag" => "clean"}
       }},
      # Transaction pending vs authoritative
      {"transaction", [operation: "insert"], %{"ledger_balance" => "100.00"}},
      {"transaction", [operation: "insert", authoritative_stage: "transaction"],
       %{"ledger_balance" => "100.00"}}
    ]

    for {stage, opts, subject} <- cases do
      got = Evaluator.evaluate(contract, stage, subject, opts)
      want = Evaluator.evaluate(ref_contract, stage, subject, opts)
      assert got == want
    end
  end

  test "shared Budget.with_scope counter enforces cumulative limit across NIF calls" do
    {:ok, contract} =
      Contract.compile_rules(%{
        "schema" => "selecto.data_rules.v1",
        "definitions" => %{
          "pat" => %{
            "version" => 1,
            "test" => %{
              "op" => "text.pattern",
              "profile" => "ascii_v1",
              "pattern" => "a*",
              "match" => "full"
            }
          }
        },
        "normalizers" => %{},
        "bindings" => %{
          "check" => %{
            "subject" => %{"scope" => "candidate", "path" => ["subject"]},
            "rule" => %{"id" => "pat", "version" => 1}
          }
        }
      })

    big_text = String.duplicate("a", 4000)

    dispositions =
      Budget.with_scope(fn ->
        for _ <- 1..100 do
          Evaluator.evaluate(contract, :candidate, %{"subject" => big_text}).disposition
        end
      end)

    assert Enum.member?(dispositions, :passed)
    assert List.last(dispositions) == :error
  end

  test "round-tripped contract via term_to_binary gracefully falls back without crashing" do
    contract = stress_contract()
    round_tripped = contract |> :erlang.term_to_binary() |> :erlang.binary_to_term()

    subject = %{
      "sku" => "  ab-12345-x1  ",
      "display_name" => "Cafe\u0301",
      "coupon_code" => nil,
      "expedited" => false,
      "banner" => "ok"
    }

    got = Evaluator.evaluate(round_tripped, "input", subject, operation: "insert")
    want = Evaluator.evaluate(contract, "input", subject, operation: "insert")
    assert got == want
  end
end
