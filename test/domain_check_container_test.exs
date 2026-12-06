defmodule Selecto.DomainCheckContainerTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Selecto.Domain
  alias Selecto.Domain.Check

  @cases [
    {"association_aggregate_ex_17", "invalid_domain", "/source/columns/total/computed"},
    {"domain_contract_actions_ex_200", "invalid_domain", "/actions/approve"},
    {"domain_contract_computed_values_ex_378", "invalid_domain", "/source/columns/backup_id"},
    {"domain_contract_imports_ex_382", "invalid_domain", "/imports"},
    {"domain_contract_writes_ex_1591", "invalid_identifier",
     "/writes/relationships/links/domain"},
    {"domain_join_conditions_ex_325", "invalid_join_conditions", "/source/associations/price"},
    {"domain_shorthand_computed_ex_150", "invalid_domain",
     "/source/columns/refund_days/computed"},
    {"segment_picker_ex_21", "invalid_query_library",
     "/query_library/segment_picker_groups/state"},
    {"segment_picker_ex_62", "invalid_query_library",
     "/query_library/segment_picker_groups/state"},
    {"segment_picker_ex_65", "invalid_query_library",
     "/query_library/segment_picker_groups/state"},
    {"write_shared_contract_ex_43", "invalid_row_revision", "/writes/row_revision"},
    {"write_shared_contract_ex_51", "invalid_host_bound_field",
     "/writes/host_bound_fields/modified_by"},
    {"write_shared_contract_ex_79", "invalid_unique_key", "/writes/unique_keys/cert_owner_name"}
  ]

  test "container crash regressions use their admission code and submitted declaration" do
    assert capture_log(fn ->
             for {name, code, pointer} <- @cases do
               json = File.read!(Path.join(__DIR__, "fixtures/domain_check/crash2/#{name}.json"))
               document = Jason.decode!(json)
               result = Domain.check(document)
               assert result == Domain.check(json), name
               refute result["valid"], name

               assert Enum.any?(
                        result["errors"],
                        &(&1["code"] == code and &1["pointer"] == pointer)
                      ),
                      name

               assert {:error, %Selecto.Error{}} = Domain.load_json(json)
             end
           end) == ""
  end

  test "malformed computed casts and member enums use ordinary declaration refusals" do
    for expression <- [["cast", ["literal", 1], %{}], ["literal", 1, [%{}]]] do
      document =
        put_in(
          %{
            "name" => "Synthetic",
            "source" => %{
              "source_table" => "items",
              "primary_key" => "id",
              "fields" => ["id", "derived"],
              "columns" => %{"id" => %{"type" => "integer"}}
            },
            "schemas" => %{}
          },
          ["source", "columns", "derived"],
          %{
            "type" => "integer",
            "description" => "Synthetic derived value",
            "computed" => %{"kind" => "expression", "expression" => expression}
          }
        )

      result = Domain.check(document)

      assert Enum.any?(
               result["errors"],
               &(&1["code"] == "invalid_domain" and
                   &1["pointer"] == "/source/columns/derived/computed")
             )

      assert {:error, _} = Domain.load_json(Jason.encode!(document))
    end
  end

  test "unexpected validator exceptions produce a root refusal without leaking input" do
    previous = System.get_env("SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE")
    System.delete_env("SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE")
    on_exit(fn -> restore_flag(previous) end)

    log =
      capture_log(fn ->
        assert {:error, [%{code: :invalid_domain, path: []}], %{}, []} =
                 Check.guard_document(%{}, fn _ ->
                   raise ArgumentError, "private submitted content"
                 end)
      end)

    assert log =~ "ArgumentError"
    assert log =~ "domain document validation rescue"
    refute log =~ "private submitted content"
    System.put_env("SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE", "1")

    capture_log(fn ->
      assert_raise ArgumentError, "synthetic validator failure", fn ->
        Check.guard_document(%{}, fn _ -> raise ArgumentError, "synthetic validator failure" end)
      end
    end)
  end

  defp restore_flag(nil), do: System.delete_env("SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE")
  defp restore_flag(value), do: System.put_env("SELECTO_DOMAIN_CHECK_RAISE_ON_RESCUE", value)
end
