defmodule Selecto.QueryLibraryTest do
  use ExUnit.Case, async: true

  defmodule Definitions do
    use Selecto.QueryLibrary.DSL

    defsegment active_projects do
      where(:status, eq: "active")
    end

    defsegment priority_at_least do
      param(:minimum, :integer)
      where(:priority, gte: param(:minimum))
    end

    defsegment archived_projects do
      where(:status, eq: "archived")
    end

    defseg active_priority_projects do
      all_of do
        segment(:active_projects)
        segment(:priority_at_least)
      end
    end

    defsegment active_or_archived_projects do
      any_of([:active_projects, :archived_projects])
    end

    defsegment inactive_projects do
      not_segment(:active_projects)
    end

    defsegment neither_active_nor_archived_projects do
      nor_segments([:active_projects, :archived_projects])
    end

    defsegment active_xor_archived_projects do
      xor_segments([:active_projects, :archived_projects])
    end

    defprojection project_identity do
      fields([:id, :name])
    end

    defprojection project_status do
      fields([:status, :priority])
    end

    defprojection project_summary do
      include_projections([:project_identity, :project_status])
    end

    defprojection item_identity do
      association(:items) do
        fields([:id])
      end
    end

    defprojection item_name do
      association(:items) do
        fields([:name])
      end
    end

    defprojection project_with_items do
      include_projection(:project_identity)
      include_projections([:item_identity, :item_name])
    end

    defordering highest_priority do
      order_by(:priority, :desc)
      order_by(:id, :asc)
    end

    defview active_project_summaries do
      segment(:active_priority_projects)
      projection(:project_summary)
      ordering(:highest_priority)
    end
  end

  test "DSL emits portable segment, projection, ordering, and view data" do
    library = Definitions.query_library()

    assert library.segments.active_projects.filters == [{:eq, :status, "active"}]

    assert library.segments.priority_at_least == %{
             filters: [{:gte, :priority, {:param, :minimum}}],
             parameters: %{minimum: %{required: true, type: :integer}},
             segment_groups: [],
             segments: []
           }

    assert library.segments.active_priority_projects.segment_groups == [
             %{operator: :and, segments: [:active_projects, :priority_at_least]}
           ]

    assert library.segments.active_or_archived_projects.segment_groups == [
             %{operator: :or, segments: [:active_projects, :archived_projects]}
           ]

    assert library.segments.inactive_projects.segment_groups == [
             %{operator: :not, segments: [:active_projects]}
           ]

    assert library.segments.neither_active_nor_archived_projects.segment_groups == [
             %{operator: :nor, segments: [:active_projects, :archived_projects]}
           ]

    assert library.segments.active_xor_archived_projects.segment_groups == [
             %{operator: :xor, segments: [:active_projects, :archived_projects]}
           ]

    assert library.projections.project_summary.projections == [
             :project_identity,
             :project_status
           ]

    assert library.projections.project_with_items.projections == [
             :project_identity,
             :item_identity,
             :item_name
           ]

    assert library.orderings.highest_priority.order_by == [
             {:priority, :desc},
             {:id, :asc}
           ]

    assert library.views.active_project_summaries == %{
             segments: [:active_priority_projects],
             projection: :project_summary,
             ordering: :highest_priority
           }
  end

  test "segments compose, cast parameters, and preserve required filters" do
    query =
      configured()
      |> Selecto.apply_segment(:active_priority_projects, minimum: "2")

    assert {"visible", true} in Selecto.query_filters(query, validate_tenant: false)
    assert {:status, "active"} in Selecto.query_filters(query, validate_tenant: false)
    assert {:priority, {:gte, 2}} in Selecto.query_filters(query, validate_tenant: false)

    assert Selecto.applied_query_library(query).segments == [
             "active_projects",
             "priority_at_least",
             "active_priority_projects"
           ]
  end

  test "segments compose with OR, NOT, NOR, and XOR while required filters remain outside" do
    assert_segment_filter(
      :active_or_archived_projects,
      {:or, [{:status, "active"}, {:status, "archived"}]}
    )

    assert_segment_filter(:inactive_projects, {:not, {:status, "active"}})

    assert_segment_filter(
      :neither_active_nor_archived_projects,
      {:not, {:or, [{:status, "active"}, {:status, "archived"}]}}
    )

    assert_segment_filter(
      :active_xor_archived_projects,
      {:and,
       [
         {:or, [{:status, "active"}, {:status, "archived"}]},
         {:not, {:and, [{:status, "active"}, {:status, "archived"}]}}
       ]}
    )
  end

  test "a projection replaces optional selections and preserves required selections" do
    query =
      configured()
      |> Selecto.select([:inserted_at])
      |> Selecto.apply_projection(:project_summary)

    assert query.set.selected == [:id, :name, :status, :priority]
    assert query.set.selection_shape.selected_count == 4
    assert Selecto.applied_query_library(query).projection == "project_summary"
  end

  test "nested projections compile through SelectionShape" do
    query = configured() |> Selecto.apply_projection(:project_with_items)

    assert query.set.selected == [:id, :name]
    assert query.set.selection_shape.selected_count == 2
    assert query.set.selection_shape.subselect_count == 1

    assert [subselect] = query.set.subselected
    assert subselect.fields == ["id", "name"]

    assert Selecto.applied_query_library(query).projections == [
             "project_identity",
             "item_identity",
             "item_name",
             "project_with_items"
           ]
  end

  test "multiple projections merge fields at application time" do
    query = configured() |> Selecto.apply_projection([:project_identity, :project_status])

    assert query.set.selected == [:id, :name, :status, :priority]

    assert Selecto.applied_query_library(query).projections == [
             "project_identity",
             "project_status"
           ]
  end

  test "an ordering replaces optional order entries while preserving required ordering" do
    query =
      configured()
      |> Selecto.order_by({:name, :asc})
      |> Selecto.apply_ordering(:highest_priority)

    assert query.set.order_by == [
             {:id, :asc},
             {:priority, :desc}
           ]

    assert Selecto.applied_query_library(query).ordering == "highest_priority"
  end

  test "views apply their definitions in semantic order" do
    query = Selecto.apply_view(configured(), :active_project_summaries, minimum: "3")

    assert {"visible", true} in Selecto.query_filters(query, validate_tenant: false)
    assert {:status, "active"} in Selecto.query_filters(query, validate_tenant: false)
    assert {:priority, {:gte, 3}} in Selecto.query_filters(query, validate_tenant: false)
    assert query.set.selected == [:id, :name, :status, :priority]

    assert Selecto.applied_query_library(query) == %{
             segments: [
               "active_projects",
               "priority_at_least",
               "active_priority_projects"
             ],
             projection: "project_summary",
             projections: ["project_identity", "project_status", "project_summary"],
             ordering: "highest_priority",
             views: ["active_project_summaries"]
           }
  end

  test "unknown definitions and invalid parameters fail before SQL generation" do
    assert_raise ArgumentError, ~r/unknown query-library segment/, fn ->
      Selecto.apply_segment(configured(), :missing)
    end

    assert_raise ArgumentError, ~r/missing required segment parameter/, fn ->
      Selecto.apply_segment(configured(), :priority_at_least)
    end

    assert_raise ArgumentError, ~r/must be :integer/, fn ->
      Selecto.apply_segment(configured(), :priority_at_least, minimum: "not-an-integer")
    end

    string_typed =
      put_in(
        domain(),
        [:query_library, :segments, :priority_at_least, :parameters, :minimum, :type],
        "integer"
      )

    assert_raise ArgumentError, ~r/must be "integer"/, fn ->
      string_typed
      |> Selecto.configure!(:mock_connection)
      |> Selecto.apply_segment(:priority_at_least, minimum: "not-an-integer")
    end
  end

  test "exact Decimal input converts only for declared float parameters" do
    input = Decimal.new("0.125")

    for type <- [:float, "float", :decimal, "decimal"] do
      typed =
        put_in(
          domain(),
          [:query_library, :segments, :priority_at_least, :parameters, :minimum, :type],
          type
        )

      query =
        typed
        |> Selecto.configure!(:mock_connection)
        |> Selecto.apply_segment(:priority_at_least, minimum: input)

      expected = if type in [:float, "float"], do: 0.125, else: input
      assert {:priority, {:gte, expected}} in Selecto.query_filters(query, validate_tenant: false)
    end

    typed =
      put_in(
        domain(),
        [:query_library, :segments, :priority_at_least, :parameters, :minimum, :type],
        :string
      )

    query =
      typed
      |> Selecto.configure!(:mock_connection)
      |> Selecto.apply_segment(:priority_at_least, minimum: "0.125")

    assert {:priority, {:gte, "0.125"}} in Selecto.query_filters(query, validate_tenant: false)

    assert_raise ArgumentError, ~r/must be :string/, fn ->
      typed
      |> Selecto.configure!(:mock_connection)
      |> Selecto.apply_segment(:priority_at_least, minimum: input)
    end
  end

  test "Decimal to float refuses bounded nonfinite, overflow and nonzero underflow inputs" do
    typed =
      put_in(
        domain(),
        [:query_library, :segments, :priority_at_least, :parameters, :minimum, :type],
        :float
      )

    for input <- [
          Decimal.new("NaN"),
          Decimal.new("Infinity"),
          Decimal.new("-Infinity"),
          Decimal.new("1e309"),
          Decimal.new("-1e309"),
          Decimal.new("1e-400"),
          Decimal.new(1, 1, 100_000_000),
          Decimal.new(1, String.to_integer(String.duplicate("9", 4097)), 0)
        ] do
      assert_raise ArgumentError, ~r/segment parameter :minimum must be :float/, fn ->
        typed
        |> Selecto.configure!(:mock_connection)
        |> Selecto.apply_segment(:priority_at_least, minimum: input)
      end
    end

    for {input, expected} <- [
          {Decimal.new("0"), 0.0},
          {Decimal.new("-0.375"), -0.375},
          {Decimal.new("0.1"), 0.1},
          {Decimal.new("1e308"), 1.0e308}
        ] do
      query =
        typed
        |> Selecto.configure!(:mock_connection)
        |> Selecto.apply_segment(:priority_at_least, minimum: input)

      assert {:priority, {:gte, expected}} in Selecto.query_filters(query,
               validate_tenant: false
             )
    end
  end

  test "keyword parameters preserve the final duplicate and reject malformed entries" do
    query =
      Selecto.apply_segment(configured(), :priority_at_least, minimum: "1", minimum: "3")

    assert {:priority, {:gte, 3}} in Selecto.query_filters(query, validate_tenant: false)

    for parameters <- [[{"minimum", "3"}], [:minimum], [{:minimum, "3", :extra}]] do
      assert_raise ArgumentError, "segment parameters must be a map or keyword list", fn ->
        Selecto.apply_segment(configured(), :priority_at_least, parameters)
      end
    end
  end

  test "domain normalization and query-contract projection retain the portable library" do
    assert {:ok, normalized, diagnostics} = Selecto.Domain.validate_runtime(domain())
    assert diagnostics.unknown_sections == []
    assert normalized.query.query_library == Definitions.query_library()

    assert {:ok, query_contract, _diagnostics} = Selecto.Domain.query_contract(domain())
    assert query_contract.query_library == Definitions.query_library()

    assert {:ok, v3_norm, _} = Selecto.Domain.validate(v3_domain())
    assert Map.has_key?(v3_norm.query.query_library, "segments")
  end

  test "domain validation rejects missing fields and missing composed definitions" do
    invalid =
      put_in(domain(), [:query_library, :projections, :broken], %{fields: [:missing_field]})

    assert {:error, diagnostics} = Selecto.Domain.validate_runtime(invalid)

    assert Enum.any?(diagnostics.errors, fn error ->
             error.code == :query_field_not_found and
               error.path == [:query_library, :projections, :broken, :fields, 0]
           end)

    invalid_v3 =
      put_in(v3_domain(), ["query_library", "projections", "broken"], %{
        "fields" => ["missing_field"]
      })

    assert {:error, diagnostics} = Selecto.Domain.validate(invalid_v3)
    assert Enum.any?(diagnostics.errors, &(&1.code == "query_field_not_found"))

    invalid =
      put_in(domain(), [:query_library, :views, :broken], %{segments: [:missing_segment]})

    assert {:error, diagnostics} = Selecto.Domain.validate_runtime(invalid)
    assert Enum.any?(diagnostics.errors, &(&1.code == :query_definition_not_found))

    invalid_v3 =
      put_in(v3_domain(), ["query_library", "views", "broken"], %{
        "segments" => ["missing_segment"]
      })

    assert {:error, diagnostics} = Selecto.Domain.validate(invalid_v3)
    assert Enum.any?(diagnostics.errors, &(&1.code == "query_library_not_found"))

    invalid =
      put_in(
        domain(),
        [:query_library, :projections, :project_summary, :projections],
        [:missing_projection]
      )

    assert {:error, diagnostics} = Selecto.Domain.validate_runtime(invalid)
    assert Enum.any?(diagnostics.errors, &(&1.code == :query_projection_not_found))
  end

  test "segment and projection composition cycles fail closed" do
    segment_cycle =
      put_in(
        domain(),
        [:query_library, :segments, :active_projects, :segment_groups],
        [%{operator: :and, segments: [:active_priority_projects]}]
      )

    assert {:error, diagnostics} = Selecto.Domain.validate_runtime(segment_cycle)
    assert Enum.any?(diagnostics.errors, &(&1.code == :query_segment_cycle))

    v3_seg_cycle =
      put_in(
        v3_domain(),
        ["query_library", "segments", "active_projects", "segment_groups"],
        [%{"operator" => "and", "segments" => ["active_priority_projects"]}]
      )

    assert {:error, diagnostics} = Selecto.Domain.validate(v3_seg_cycle)
    assert Enum.any?(diagnostics.errors, &(&1.code == "query_library_cycle"))

    projection_cycle =
      put_in(
        domain(),
        [:query_library, :projections, :project_identity, :projections],
        [:project_summary]
      )

    assert {:error, diagnostics} = Selecto.Domain.validate_runtime(projection_cycle)
    assert Enum.any?(diagnostics.errors, &(&1.code == :query_projection_cycle))

    v3_proj_cycle =
      put_in(
        v3_domain(),
        ["query_library", "projections", "project_identity", "projections"],
        ["project_summary"]
      )

    assert {:error, diagnostics} = Selecto.Domain.validate(v3_proj_cycle)
    assert Enum.any?(diagnostics.errors, &(&1.code == "query_library_cycle"))

    invalid_xor =
      put_in(
        domain(),
        [:query_library, :segments, :active_xor_archived_projects, :segment_groups],
        [%{operator: :xor, segments: [:active_projects]}]
      )

    assert {:error, diagnostics} = Selecto.Domain.validate_runtime(invalid_xor)
    assert Enum.any?(diagnostics.errors, &(&1.code == :invalid_query_segment_group))
  end

  defp v3_domain do
    %{
      "schema_version" => 3,
      "name" => "projects",
      "source" => %{
        "source_table" => "projects",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "name" => %{"type" => "string"},
          "status" => %{"type" => "string"},
          "priority" => %{"type" => "integer"},
          "visible" => %{"type" => "boolean"},
          "inserted_at" => %{"type" => "utc_datetime"}
        }
      },
      "required_filters" => [["eq", "visible", true]],
      "query_library" => %{
        "segments" => %{
          "active_projects" => %{"filters" => [["eq", "status", "active"]]},
          "active_priority_projects" => %{
            "segment_groups" => [%{"operator" => "and", "segments" => ["active_projects"]}]
          }
        },
        "projections" => %{
          "project_identity" => %{"fields" => ["id", "name"]},
          "project_summary" => %{"projections" => ["project_identity"]}
        },
        "orderings" => %{
          "highest_priority" => %{"order_by" => [["priority", "desc"], ["id", "asc"]]}
        },
        "views" => %{
          "active_project_summaries" => %{
            "segments" => ["active_priority_projects"],
            "projection" => "project_summary",
            "ordering" => "highest_priority"
          }
        }
      }
    }
  end

  test "segment and ordering introspection reuse native resolution without host predicates" do
    authored = put_in(domain(), [:required_order_by], [{:inserted_at, :desc}])
    query = authored |> Selecto.configure!(:mock_connection) |> Selecto.filter(priority: 99)

    for input <- [authored, query],
        name <- [:active_priority_projects, "active_priority_projects"] do
      assert Selecto.QueryLibrary.segment_filters(input, [name]) == [
               {:eq, :status, "active"},
               {:gte, :priority, {:param, :minimum}}
             ]

      assert Selecto.QueryLibrary.segment_filters(input, [:active_or_archived_projects]) == [
               {:or, [{:eq, :status, "active"}, {:eq, :status, "archived"}]}
             ]

      assert Selecto.QueryLibrary.segment_filters(input, []) == []

      assert Selecto.QueryLibrary.ordering_entries(input, "highest_priority") ==
               [{:priority, :desc}, {:id, :asc}]
    end

    assert {"visible", true} in Selecto.query_filters(query, validate_tenant: false)
    assert {:priority, 99} in Selecto.query_filters(query, validate_tenant: false)
  end

  test "introspection refuses unknown names and cyclic declarations" do
    assert_raise ArgumentError, fn ->
      Selecto.QueryLibrary.segment_filters(domain(), [:missing])
    end

    assert_raise ArgumentError, fn ->
      Selecto.QueryLibrary.ordering_entries(domain(), :missing)
    end

    cyclic =
      put_in(domain(), [:query_library, :segments, :active_projects, :segments], [
        :active_projects
      ])

    assert_raise ArgumentError, fn ->
      Selecto.QueryLibrary.segment_filters(cyclic, [:active_projects])
    end
  end

  test "segments filter redacted fields with fixed values but not with parameters" do
    domain =
      domain()
      |> put_in([:source, :redact_fields], [:priority])
      |> put_in([:query_library], %{
        segments: %{
          urgent: %{filters: [{:gte, "priority", 5}]},
          ranked: %{filters: [{:not_null, "priority"}]},
          below: %{filters: [{:lt, "id", {:ref, "priority"}}]},
          grouped: %{segment_groups: [%{operator: :or, segments: [:urgent, :named]}]},
          named: %{
            parameters: %{name: %{type: :string, required: true}},
            filters: [{:eq, "name", {:param, "name"}}]
          },
          at_least: %{
            parameters: %{minimum: %{type: :integer, required: true}},
            filters: [{:gte, "priority", {:param, "minimum"}}]
          },
          probe_group: %{segment_groups: [%{operator: :or, segments: [:at_least, :urgent]}]}
        }
      })

    query = Selecto.configure!(domain, :mock_connection) |> Selecto.select(["id"])

    for {segments, params, fragment} <- [
          {["urgent"], %{}, "priority >="},
          {["ranked"], %{}, "priority is not null"},
          {["below"], %{}, "priority"},
          {["grouped"], %{"name" => "Ada"}, "priority >="}
        ] do
      {sql, _params} =
        query |> Selecto.QueryLibrary.apply_segments(segments, params) |> Selecto.to_sql()

      assert String.downcase(sql) =~ fragment
    end

    # A parameter compared with a redacted field could probe its value.
    for {segments, params} <- [
          {["at_least"], %{"minimum" => 1}},
          {["probe_group"], %{"minimum" => 1}}
        ] do
      assert_raise ArgumentError, ~r/priority/, fn ->
        query |> Selecto.QueryLibrary.apply_segments(segments, params) |> Selecto.to_sql()
      end
    end

    # Callers cannot claim a segment's resolution, nor filter the field directly.
    assert_raise ArgumentError, ~r/internal to Selecto/, fn ->
      Selecto.filter(query, {:selecto_domain_filter, "forged", {"priority", 5}})
    end

    assert_raise ArgumentError, ~r/priority/, fn ->
      query |> Selecto.filter({"priority", 5}) |> Selecto.to_sql()
    end

    assert Selecto.QueryLibrary.parameterized_fields(query, ["probe_group", "named"]) ==
             ["priority", "name"]

    assert Selecto.QueryLibrary.parameterized_fields(domain, ["urgent", "below"]) == []
  end

  defp configured do
    Selecto.configure!(domain(), :mock_connection)
  end

  defp assert_segment_filter(segment, expected) do
    filters =
      configured()
      |> Selecto.apply_segment(segment)
      |> Selecto.query_filters(validate_tenant: false)

    assert {"visible", true} in filters
    assert expected in filters
  end

  defp domain do
    %{
      name: "Query Library Projects",
      source: %{
        source_table: "projects",
        primary_key: :id,
        fields: [:id, :name, :status, :priority, :visible, :inserted_at],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          name: %{type: :string},
          status: %{type: :string},
          priority: %{type: :integer},
          visible: %{type: :boolean},
          inserted_at: %{type: :utc_datetime}
        },
        associations: %{
          items: %{
            queryable: :items,
            field: :items,
            owner_key: :id,
            related_key: :project_id
          }
        }
      },
      schemas: %{
        items: %{
          source_table: "items",
          primary_key: :id,
          fields: [:id, :name, :project_id],
          redact_fields: [],
          columns: %{
            id: %{type: :integer},
            name: %{type: :string},
            project_id: %{type: :integer}
          },
          associations: %{}
        }
      },
      joins: %{items: %{name: "Items", type: :left}},
      required_filters: [{"visible", true}],
      required_selected: [:id],
      required_order_by: [{:id, :asc}],
      query_library: Definitions.query_library()
    }
  end
end
