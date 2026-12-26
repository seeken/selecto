defmodule Selecto.DomainCheckTenantPathsTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain

  # Shared by the runtimes, byte for byte.
  @cases Path.expand("fixtures/domain_check/tenant_paths.v1.json", __DIR__)
         |> File.read!()
         |> Jason.decode!()
         |> Map.fetch!("cases")

  # Where this runtime admits other documents than the cases expect: it loads a primary key
  # of several columns, and asks for more of a subquery.
  # The warnings are the same.
  @unmatched_key [{"invalid_domain", ["source", "associations", "lines", "owner_key"]}]
  @other_errors %{
    "composite-tenant-pair" => [],
    "composite-scope-pair" => [],
    "composite-second-tenant-pair" => [],
    "shared-subquery-to-tenant" => [
      {"invalid_query_member", ["query_members", "subqueries", "recent"]}
    ],
    "composite-unmatched-column" => @unmatched_key,
    "composite-missing-pair" => @unmatched_key
  }

  # The cases list these as warnings; loading refuses them.
  @refused ~w(shared_to_tenant foreign_key_tenant_scope_undeclared invalid_tenant_field
              invalid_relationship_ownership unknown_domain_key)

  for case <- @cases do
    @case case
    test "shared case #{case["id"]}" do
      result = Domain.check(@case["document"])
      {refused, warnings} = expected(@case)
      errors = @other_errors[@case["id"]] || signature(@case["expected_errors"])
      errors = Enum.sort_by(errors ++ refused, &elem(&1, 1))

      assert signature(result["errors"]) == errors
      assert path_warnings(result) == warnings
      assert Enum.all?(result["warnings"], &(&1["severity"] == "warning"))
      assert result["domain"] == @case["expected_domain"]
      assert result["schema_version"] == @case["expected_schema_version"]

      unless @other_errors[@case["id"]] || refused != [],
        do: assert(result["fingerprint"] == @case["expected_fingerprint"])

      json = Jason.encode!(@case["document"])
      assert Domain.check(json) == result

      case Domain.load_json(json) do
        {:ok, loaded} ->
          assert errors == []
          assert loaded[:domain_fingerprint] == result["fingerprint"]

        {:error, _error} ->
          assert errors != []
      end
    end
  end

  # Without a tenant an unknown join table is only advice.
  defp expected(%{"id" => "undefined-join-table"} = case),
    do: {[], signature(case["expected_warnings"])}

  # Rows that belong to the order may lead to a tenant's table, as a join table too.
  defp expected(%{"id" => "owned-join-table-to-tenant"} = case) do
    {[], Enum.reject(signature(case["expected_warnings"]), &(elem(&1, 0) == "shared_to_tenant"))}
  end

  defp expected(%{"id" => id} = case) do
    {refused, warnings} =
      Enum.split_with(signature(case["expected_warnings"]), fn {code, path} ->
        # A key of a column that Selecto does not know does nothing.
        code in @refused and "columns" not in path
      end)

    # Its relationship says nothing about ownership either.
    silent =
      if id == "writable-child-undeclared",
        do: [{"invalid_relationship_ownership", ["writes", "relationships", "lines"]}],
        else: []

    {silent ++ refused, warnings}
  end

  test "the error names the path, both tables and the ways out" do
    [warning] = Domain.check(orders())["errors"]

    assert warning["pointer"] == "/schemas/line/associations/item"
    assert warning["message"] =~ ~s("lines.item")
    assert warning["message"] =~ "shared table order_lines"
    assert warning["message"] =~ "tenant table items"

    for way_out <- ["Start from", "tenant column", ~s("ownership": "owned")],
        do: assert(warning["message"] <> warning["suggestion"] =~ way_out)
  end

  test "a cycle ends, and is safe where the lines belong to their order" do
    cycle = put_in(orders(), ["schemas", "item", "associations"], %{"lines" => lines()})

    assert advice(cycle) == [{"shared_to_tenant", "/schemas/line/associations/item"}]

    assert advice(own_lines(cycle)) == [
             {"invalid_relationship_ownership", "/schemas/item/associations/lines"},
             {"shared_to_tenant", "/schemas/line/associations/item"}
           ]

    owned = put_in(cycle, ["schemas", "item", "associations", "lines", "ownership"], "owned")
    assert advice(own_lines(owned)) == []
  end

  test "the domain of an owned relationship starts at a child" do
    nested = Map.put(orders()["schemas"]["line"], "fields", ["id", "order_id", "item_id"])

    nested = %{
      "name" => "Lines",
      "source" => nested,
      "schemas" => %{"item" => item(["id", "tenant_id"])},
      "joins" => %{}
    }

    relationship = %{
      "writable" => true,
      "ownership" => "shared_reference",
      "cardinality" => "many",
      "domain" => nested
    }

    document = Map.put(orders(), "writes", %{"relationships" => %{"lines" => relationship}})
    below = "/writes/relationships/lines/domain/source/associations/item"

    assert {"shared_to_tenant", below} in advice(document)
    owned = put_in(document, ["writes", "relationships", "lines", "ownership"], "owned")

    assert advice(owned) == [
             {"domain_schema_deprecated", "/writes/relationships/lines/domain/schema_version"}
           ]
  end

  test "a nested relationship may say that a grandchild belongs to its parent" do
    part = %{
      "source_table" => "line_parts",
      "primary_key" => "id",
      "columns" => columns(["id", "line_id", "item_id"]),
      "associations" => %{"item" => orders()["schemas"]["line"]["associations"]["item"]}
    }

    parts = %{"queryable" => "part", "owner_key" => "id", "related_key" => "line_id"}

    document =
      own_lines(orders())
      |> put_in(["schemas", "part"], part)
      |> put_in(["schemas", "line", "associations", "parts"], parts)

    assert advice(document) == [{"shared_to_tenant", "/schemas/part/associations/item"}]

    nested = %{
      "name" => "Lines",
      "source" =>
        orders()["schemas"]["line"]
        |> Map.put("fields", ["id", "order_id", "item_id"])
        |> Map.put("associations", %{"parts" => parts}),
      "schemas" => %{
        "part" =>
          part |> Map.delete("associations") |> Map.put("fields", ["id", "line_id", "item_id"])
      },
      "joins" => %{},
      "writes" => %{
        "relationships" => %{
          "parts" => %{"writable" => true, "cardinality" => "many", "ownership" => "owned"}
        }
      }
    }

    document =
      Map.put(document, "writes", %{
        "relationships" => %{
          "lines" => %{
            "writable" => true,
            "cardinality" => "many",
            "ownership" => "owned",
            "domain" => nested
          }
        }
      })

    assert advice(document) == [
             {"domain_schema_deprecated", "/writes/relationships/lines/domain/schema_version"}
           ]
  end

  test "a domain without tenants may own rows as it likes" do
    document =
      orders()
      |> own_lines()
      |> Map.delete("tenant")
      |> update_in(["schemas", "item"], &Map.delete(&1, "tenant_field"))

    assert advice(document) == [
             {"possible_tenant_field", "/schemas/item/columns/tenant_id"},
             {"possible_tenant_field", "/source/columns/tenant_id"}
           ]
  end

  test "owned link rows may be the join table of their own parent" do
    tags = %{
      "queryable" => "tag",
      "owner_key" => "id",
      "related_key" => "id",
      "through" => %{
        "table" => "order_lines",
        "owner_key" => "order_id",
        "related_key" => "item_id"
      }
    }

    tag = %{"source_table" => "tags", "primary_key" => "id", "columns" => columns(["id"])}

    document =
      own_lines(orders())
      |> put_in(["schemas", "tag"], tag)
      |> put_in(["source", "associations", "tags"], tags)

    assert advice(document) == []

    # From a table that all tenants share, the same join table shows whose rows exist.
    document =
      document
      |> put_in(["schemas", "tag", "associations"], %{
        "related" => %{tags | "through" => %{tags["through"] | "owner_key" => "item_id"}}
      })

    assert {"invalid_relationship_ownership", "/schemas/tag/associations/related/through/table"} in advice(
             document
           )
  end

  # Each row of orgs is a tenant: orders.org names its key.
  test "the table of the tenants is not shared" do
    integers = fn names ->
      %{
        "primary_key" => "id",
        "columns" => Map.new(names, &{&1, %{"type" => "integer", "description" => &1}})
      }
    end

    document = fn tenant, owner ->
      %{
        "schema_version" => 2,
        "name" => "Orders",
        "tenant" => %{"field" => "org"},
        "source" =>
          Map.merge(integers.(["id", "org"]), %{
            "source_table" => "orders",
            "associations" => %{
              "owner" => %{
                "queryable" => "org",
                "owner_key" => owner,
                "related_key" => "id",
                "cardinality" => "one"
              }
            }
          }),
        "schemas" => %{"org" => Map.put(integers.(["id", "region"]), "source_table", "orgs")},
        "joins" => %{},
        "writes" => %{
          "constraints" => %{
            "foreign_keys" => %{
              "org" => %{
                "source" => "input",
                "references" => %{
                  "relation" => "orgs",
                  "field" => "id",
                  "tenant_field" => tenant
                }
              }
            }
          }
        }
      }
    end

    at = "/writes/constraints/foreign_keys/org/references/tenant_field"
    assert advice(document.(false, "org")) == [{"invalid_tenant_field", at}]
    assert advice(document.("id", "org")) == []
    assert advice(document.("region", "org")) == [{"invalid_tenant_field", at}]
    assert advice(document.(false, "id")) == []

    assert [%{"suggestion" => suggestion}] =
             Enum.filter(
               Domain.check(document.(false, "org"))["warnings"],
               &(&1["code"] == "invalid_tenant_field")
             )

    assert suggestion =~ ~s("tenant_field": "id")
  end

  test "a query member is a path from the root too" do
    member = %{
      "source" => "item",
      "query" => %{"select" => ["id"]},
      "join" => %{"owner_key" => "id", "related_key" => "id"}
    }

    document = Map.put(own_lines(orders()), "query_members", %{"ctes" => %{"stock" => member}})
    assert advice(document) == []

    shared =
      document
      |> Map.delete("tenant")
      |> put_in(["source", "associations"], %{})
      |> update_in(["schemas"], &Map.delete(&1, "line"))

    assert advice(shared) == [
             {"shared_to_tenant", "/query_members/ctes/stock/source"},
             {"possible_tenant_field", "/source/columns/tenant_id"}
           ]
  end

  test "a bare table name stands for the table in any schema, and two schemas are two tables" do
    twice = fn one, other ->
      orders()
      |> own_lines()
      |> put_in(["schemas", "item", "source_table"], one)
      |> put_in(["schemas", "stock"], %{
        "source_table" => other,
        "primary_key" => "id",
        "columns" => columns(["id"])
      })
      |> put_in(["source", "associations", "stock"], %{
        "queryable" => "stock",
        "owner_key" => "id",
        "related_key" => "id"
      })
      |> advice()
    end

    assert twice.("items", "sales.Items") == [
             {"invalid_tenant_field", "/schemas/stock/tenant_field"}
           ]

    assert twice.("old.items", "sales.items") == []
  end

  test "keys that Selecto reads get no advice, misspelt ones do at any depth" do
    known = %{"default_aggregate" => "count", "format" => "plain", "picker_hidden" => true}
    writes = %{"fields" => %{"id" => %{"coercion" => "integer"}}, "scopes" => %{"shared" => true}}

    document =
      own_lines(orders())
      |> update_in(["source", "columns", "id"], &Map.merge(&1, known))

    assert advice(document) == []
    assert advice(shared_items(writes)) == []

    writes = %{
      "fields" => %{"id" => %{"updatble" => true}},
      "operations" => %{"update" => %{"enabeld" => true}},
      "constraints" => %{
        "foreign_keys" => %{
          "id" => %{
            "source" => "input",
            "requird" => true,
            "references" => %{"relation" => "things", "field" => "id"}
          }
        }
      }
    }

    assert advice(shared_items(writes)) == [
             {"unknown_domain_key", "/writes/constraints/foreign_keys/id/requird"},
             {"unknown_domain_key", "/writes/fields/id/updatble"},
             {"unknown_domain_key", "/writes/operations/update/enabeld"}
           ]

    document = put_in(document, ["source", "columns", "id", "miss~/key"], "a private value")

    assert [%{"pointer" => "/source/columns/id/miss~0~1key"} = warning] =
             Domain.check(document)["warnings"]

    refute inspect(warning) =~ "private"
  end

  test "thousands of schemas in a row are followed" do
    count = 4_000

    schemas =
      Map.new(1..count, fn n ->
        {"s#{n}",
         %{
           "source_table" => "t#{n}",
           "primary_key" => "id",
           "columns" => columns(["id"]),
           "associations" =>
             if(n < count,
               do: %{
                 "next" => %{
                   "queryable" => "s#{n + 1}",
                   "owner_key" => "id",
                   "related_key" => "id"
                 }
               },
               else: %{}
             )
         }}
      end)
      |> put_in(["s#{count}", "tenant_field"], "id")

    document =
      shared_items(%{})
      |> Map.put("schemas", schemas)
      |> put_in(["source", "associations"], %{
        "next" => %{"queryable" => "s1", "owner_key" => "id", "related_key" => "id"}
      })

    # The last schema declares id as its tenant column. Every earlier table has id.
    {columns, paths} =
      Enum.split_with(
        Domain.check(document)["warnings"],
        &(&1["code"] == "possible_tenant_field")
      )

    assert [%{"code" => "shared_to_tenant", "message" => message}] =
             Domain.check(document)["errors"]

    assert length(columns) == count
    assert paths == []
    assert byte_size(message) < 500
  end

  test "any JSON gets an answer" do
    odd = [nil, false, 1, "x", [], [1], %{}, %{"x" => nil}, %{"x" => %{"x" => []}}]

    for path <- [
          ["source"],
          ["schemas"],
          ["schemas", "line"],
          ["tenant"],
          ["tenant", "field"],
          ["writes"],
          ["query_members"],
          ["source", "primary_key"],
          ["source", "associations"],
          ["source", "associations", "lines"],
          ["source", "associations", "lines", "through"],
          ["source", "associations", "lines", "queryable"],
          ["source", "associations", "lines", "ownership"],
          ["source", "associations", "lines", "write"],
          ["source", "associations", "lines", "owner_key"],
          ["source", "associations", "lines", "source_scope_key"],
          ["schemas", "item", "tenant_field"],
          ["schemas", "item", "source_table"],
          ["schemas", "line", "columns"]
        ],
        value <- odd do
      assert %{"warnings" => warnings} = Domain.check(put_in(own_lines(orders()), path, value))
      assert is_list(warnings)
    end

    for key <- ~w(scope scopes relationships fields operations constraints), value <- odd do
      assert %{"warnings" => _} =
               Domain.check(Map.put(own_lines(orders()), "writes", %{key => value}))

      nested = %{"relationships" => %{"lines" => %{"domain" => %{"writes" => %{key => value}}}}}
      assert %{"warnings" => _} = Domain.check(Map.put(own_lines(orders()), "writes", nested))
    end
  end

  # Orders of a tenant, their lines without a tenant column, and the tenant's items.
  defp orders do
    %{
      "schema_version" => 2,
      "name" => "Orders",
      "tenant" => %{"field" => "tenant_id"},
      "source" => %{
        "source_table" => "orders",
        "primary_key" => "id",
        "columns" => columns(["id", "tenant_id"]),
        "associations" => %{"lines" => lines()}
      },
      "schemas" => %{
        "line" => %{
          "source_table" => "order_lines",
          "primary_key" => "id",
          "columns" => columns(["id", "order_id", "item_id"]),
          "associations" => %{
            "item" => %{"queryable" => "item", "owner_key" => "item_id", "related_key" => "id"}
          }
        },
        "item" => Map.delete(item([]), "fields")
      },
      "joins" => %{}
    }
  end

  defp shared_items(writes) do
    %{
      "schema_version" => 2,
      "name" => "Items",
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "columns" => columns(["id"])
      },
      "schemas" => %{},
      "joins" => %{},
      "writes" => writes
    }
  end

  defp lines, do: %{"queryable" => "line", "owner_key" => "id", "related_key" => "order_id"}

  defp own_lines(document),
    do: put_in(document, ["source", "associations", "lines", "ownership"], "owned")

  defp item(fields) do
    %{
      "source_table" => "items",
      "primary_key" => "id",
      "tenant_field" => "tenant_id",
      "fields" => fields,
      "columns" => columns(["id", "tenant_id"])
    }
  end

  defp columns(names),
    do: Map.new(names, &{&1, %{"type" => "integer", "description" => "A number"}})

  defp advice(document) do
    result = Domain.check(document)
    assert Enum.all?(result["errors"], &(&1["code"] in @refused))

    # What a table that says nothing about tenants adds has its own test.
    for finding <- Enum.sort_by(result["errors"] ++ result["warnings"], & &1["path"]),
        finding["code"] != "tenant_undeclared",
        do: {finding["code"], finding["pointer"]}
  end

  # The shared path cases predate the separate tenant column cases.
  defp path_warnings(result) do
    result["warnings"]
    |> Enum.reject(&(&1["code"] in ["possible_tenant_field", "tenant_undeclared"]))
    |> signature()
  end

  defp signature(findings), do: for(finding <- findings, do: {finding["code"], finding["path"]})
end
