defmodule Selecto.DomainTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain.Sections
  alias Selecto.Domain.WriteContract
  alias Selecto.Rule.Legacy

  alias Selecto.Domain

  defmodule ComposeExtension do
    @behaviour Selecto.Extension

    @impl true
    def merge_domain(domain, opts) do
      filter_id = Keyword.get(opts, :filter_id, "extension_filter")

      Selecto.Extensions.deep_merge(domain, %{
        filters: %{
          filter_id => %{field: :status, source: :extension}
        }
      })
    end
  end

  describe "normalize/1" do
    test "normalizes a minimal query domain and infers schema_version" do
      {:ok, normalized, diagnostics} = Domain.normalize(minimal_query_domain())

      assert normalized.schema_version == 1
      assert normalized.domain.schema_version == 1
      assert normalized.authored_domain == minimal_query_domain()
      assert normalized.source.source_table == "orders"
      assert normalized.schemas == %{}
      assert normalized.joins == %{}
      refute Map.has_key?(normalized.domain, :columns)

      assert diagnostics.schema_version == 1
      assert diagnostics.schema_version_inferred
      assert :source in diagnostics.canonical_sections
      assert :schemas in diagnostics.canonical_sections
      assert :joins in diagnostics.canonical_sections
      assert diagnostics.projection_sections == []
      assert diagnostics.proposed_sections == []
      assert diagnostics.unknown_sections == []
      assert :schema_version_inferred in warning_codes(diagnostics)
    end

    test "preserves optional domain_version metadata as canonical authored-domain version" do
      domain = Map.put(minimal_query_domain(), :domain_version, "0.5.0")

      {:ok, normalized, diagnostics} = Domain.normalize(domain)
      {:ok, inspection, _diagnostics} = Domain.describe(normalized)

      assert normalized.domain_version == "0.5.0"
      assert normalized.domain.domain_version == "0.5.0"
      assert :domain_version in diagnostics.canonical_sections
      assert diagnostics.unknown_sections == []
      assert inspection.domain_version == "0.5.0"

      assert %{domain_version: "0.5.0"} = Domain.project(normalized, :query)
      assert %{domain_version: "0.5.0"} = Domain.project(normalized, :query_contract)
    end

    test "preserves optional domain_fingerprint metadata as canonical authored-domain identity" do
      domain = Map.put(minimal_query_domain(), :domain_fingerprint, "sha256:abc123")

      {:ok, normalized, diagnostics} = Domain.normalize(domain)
      {:ok, inspection, _diagnostics} = Domain.describe(normalized)

      assert normalized.domain_fingerprint == "sha256:abc123"
      assert normalized.domain.domain_fingerprint == "sha256:abc123"
      assert :domain_fingerprint in diagnostics.canonical_sections
      assert diagnostics.unknown_sections == []
      assert inspection.domain_fingerprint == "sha256:abc123"

      assert %{domain_fingerprint: "sha256:abc123"} = Domain.project(normalized, :query)

      assert %{domain_fingerprint: "sha256:abc123"} =
               Domain.project(normalized, :query_contract)
    end

    test "warns on invalid domain_version shape without changing schema_version" do
      domain = Map.put(minimal_query_domain(), :domain_version, %{release: "0.5.0"})

      {:ok, normalized, diagnostics} = Domain.normalize(domain)

      assert normalized.schema_version == 1
      assert normalized.domain_version == nil
      assert :domain_version in diagnostics.canonical_sections

      assert %{
               code: :invalid_section_shape,
               section: :domain_version,
               expected: "non-empty atom, string, or integer",
               actual: :map
             } = Enum.find(diagnostics.warnings, &(&1.code == :invalid_section_shape))
    end

    test "warns on invalid domain_fingerprint shape without changing schema_version" do
      domain = Map.put(minimal_query_domain(), :domain_fingerprint, [:sha256, "abc123"])

      {:ok, normalized, diagnostics} = Domain.normalize(domain)

      assert normalized.schema_version == 1
      assert normalized.domain_fingerprint == nil
      assert :domain_fingerprint in diagnostics.canonical_sections

      assert %{
               code: :invalid_section_shape,
               section: :domain_fingerprint,
               expected: "non-empty string",
               actual: :list
             } = Enum.find(diagnostics.warnings, &(&1.section == :domain_fingerprint))
    end

    test "classifies generated-style query sections without making them unknown" do
      {:ok, normalized, diagnostics} = Domain.normalize(generated_style_domain())

      assert normalized.query.default_selected == [:id, :name]
      assert normalized.query.filters["name"].type == :string
      assert normalized.projection.custom_columns["name_upper"].type == :string
      assert normalized.projection.pagination.default_limit == 50
      assert normalized.projection.retarget == %{default_target: :customers}

      assert :custom_columns in diagnostics.projection_sections
      assert :pagination in diagnostics.projection_sections
      assert :retarget in diagnostics.projection_sections
      assert :subfilters in diagnostics.projection_sections
      assert :window_functions in diagnostics.projection_sections
      assert diagnostics.unknown_sections == [:pivot]
      assert :projection_sections in warning_codes(diagnostics)
      assert :unknown_sections in warning_codes(diagnostics)
    end

    test "exposes proposed writes and flags old write-like top-level sections as unknown" do
      {:ok, normalized, diagnostics} = Domain.normalize(write_style_domain())

      assert normalized.writes.operations.insert.fields == [:status, :total]
      assert normalized.writes.fields.status.required_on_insert

      assert :writes in diagnostics.proposed_sections

      assert diagnostics.unknown_sections == [
               :required_on_insert,
               :soft_delete_field,
               :transitions,
               :writable
             ]

      assert :proposed_sections in warning_codes(diagnostics)
      assert :unknown_sections in warning_codes(diagnostics)
    end

    test "keeps current detail_actions as a canonical compatibility section" do
      {:ok, normalized, diagnostics} = Domain.normalize(detail_action_domain())

      assert normalized.detail_actions.profile.type == :modal
      assert normalized.detail_actions.docs.type == :iframe_modal
      assert normalized.detail_actions.external.type == :external_link
      assert normalized.detail_actions.live.type == :live_component

      assert :detail_actions in diagnostics.canonical_sections
      assert diagnostics.unknown_sections == []
    end

    test "keeps component state exposure policy as canonical UI metadata" do
      domain = Map.put(minimal_query_domain(), :components, %{query_params: false})

      assert {:ok, normalized, diagnostics} = Domain.normalize(domain)
      assert normalized.components == %{query_params: false}
      assert :components in diagnostics.canonical_sections
      assert diagnostics.unknown_sections == []
      assert Domain.project(normalized, :ui).components == %{query_params: false}
      refute Map.has_key?(Domain.project(normalized, :query), :components)
    end

    test "exposes the finite known section vocabulary for documentation tooling" do
      sections = Sections.sections()

      assert "components" in sections.canonical
      assert "co_domains" in sections.canonical
      assert "domain_dependencies" in sections.canonical
      assert "experiences" in sections.canonical
      assert "imports" in sections.canonical
      assert "operations" in sections.canonical
      assert "query_library" in sections.canonical
      assert "columns" in sections.projection
      assert "writes" in sections.proposed
      refute "co_domains" in sections.proposed

      assert Enum.all?(Map.values(sections), fn entries ->
               entries == Enum.sort(entries) and Enum.all?(entries, &is_binary/1)
             end)
    end

    test "normalizes and validates canonical consumer contract registries" do
      domain =
        minimal_query_domain()
        |> Map.merge(%{
          domain_dependencies: [
            %{
              provider: :billing,
              contract: "invoice_summary_v1",
              accepts: "~> 1.0",
              expected_fingerprint: "sha256:surface",
              uses: %{
                fields: [:invoice_id],
                filters: ["status_picker"],
                query_members: [:recent_invoices]
              },
              satisfies: [:tenant_id]
            }
          ],
          operations: %{approve: %{version: "1.0.0"}},
          experiences: %{"order-editor" => %{kind: :form}}
        })

      assert {:ok, normalized, diagnostics} = Domain.validate(domain)
      assert diagnostics.unknown_sections == []
      assert normalized.domain_dependencies == domain.domain_dependencies
      assert normalized.operations == domain.operations
      assert normalized.experiences == domain.experiences

      assert {:ok, inspection, _diagnostics} = Domain.describe(normalized)
      assert inspection.counts.domain_dependencies == 1
      assert inspection.counts.operations == 1
      assert inspection.counts.experiences == 1
      assert inspection.registries.operations == [:approve]
      assert inspection.registries.experiences == ["order-editor"]
    end

    test "rejects malformed canonical consumer contract registries" do
      domain =
        minimal_query_domain()
        |> Map.merge(%{
          domain_dependencies: [
            %{
              provider: "",
              contract: nil,
              surface: :retired_alias,
              uses: %{fields: :invoice_id, future: []},
              satisfies: [123]
            }
          ],
          operations: %{"" => :approve},
          experiences: []
        })

      assert {:error, diagnostics} = Domain.validate(domain)
      codes = MapSet.new(diagnostics.errors, & &1.code)

      assert MapSet.member?(codes, :invalid_domain_dependency_identifier)
      assert MapSet.member?(codes, :unknown_domain_dependency_key)
      assert MapSet.member?(codes, :invalid_domain_dependency_reference_list)
      assert MapSet.member?(codes, :invalid_domain_dependency_reference)
      assert MapSet.member?(codes, :invalid_consumer_registry_id)
      assert MapSet.member?(codes, :invalid_consumer_registry_entry)
      assert MapSet.member?(codes, :invalid_section_shape)
    end

    test "the normative schema lists every recognized top-level section" do
      schema = File.read!(Path.expand("../docs/domain_schema_v1.md", __DIR__))

      [_, top_level_sections] = String.split(schema, "## Top-Level Sections", parts: 2)

      [top_level_sections, _] =
        String.split(top_level_sections, "## Normalized Envelope", parts: 2)

      documented_sections =
        ~r/^- `([^`]+)`$/m
        |> Regex.scan(top_level_sections, capture: :all_but_first)
        |> List.flatten()
        |> MapSet.new()

      recognized_sections =
        Sections.sections()
        |> Map.values()
        |> List.flatten()
        |> MapSet.new()

      assert documented_sections == recognized_sections
    end

    test "keeps query_members in the query registry" do
      {:ok, normalized, diagnostics} = Domain.normalize(query_member_domain())

      assert normalized.query.query_members.ctes.delivered_orders.columns == ["id", "total"]
      assert normalized.query.query_members.values.status_lookup.as == "status_lookup"
      assert normalized.query.query_members.subqueries.high_value_orders.type == :inner
      assert normalized.query.query_members.laterals.expand_tags.as == "tag_rows"
      assert normalized.query.query_members.unnests.tags.ordinality == "tag_position"

      assert :query_members in diagnostics.canonical_sections
      assert diagnostics.unknown_sections == []
    end

    test "classifies future sections as proposed and leaves truly unknown sections visible" do
      {:ok, normalized, diagnostics} = Domain.normalize(future_section_domain())

      refute diagnostics.schema_version_inferred
      assert normalized.schema_version == 2
      assert normalized.capabilities["invoice.view"].operations == [:select, :detail]
      assert normalized.actions.approve_invoice.type == :transition
      assert normalized.source_relationships.customer.target_domain == :customers
      assert normalized.choice_sources.customer_choices.domain == :customers

      assert :unsupported_schema_version in warning_codes(diagnostics)
      assert :actions in diagnostics.proposed_sections
      assert :capabilities in diagnostics.proposed_sections
      assert :choice_sources in diagnostics.proposed_sections
      assert :source_relationships in diagnostics.proposed_sections
      assert :future_runtime_metadata in diagnostics.unknown_sections
      assert :proposed_sections in warning_codes(diagnostics)
      assert :unknown_sections in warning_codes(diagnostics)
    end

    test "normalizes field-level choice source shorthand into canonical registries" do
      domain = choice_source_shorthand_domain()

      assert {:ok, normalized, diagnostics} = Domain.normalize(domain)

      assert normalized.authored_domain == domain
      assert normalized.source.columns.customer_id.choice_source == :customer_choices

      assert normalized.source.columns.customer_id.reference == %{
               choice_source: :customer_choices,
               value_source: "customers.id",
               caption_source: "customers.name"
             }

      assert normalized.source_relationships.customer == %{
               target_domain: :customers,
               source_field: :customer_id,
               target_field: "id",
               source_path: "customers",
               virtual_join: [
                 %{working_field: :customer_id, source_field: "customers.id", required: true}
               ],
               filters: [{:eq, "customers.tenant_id", {:context, :tenant_id}}]
             }

      assert normalized.choice_sources.customer_choices == %{
               domain: :customers,
               source_relationship: :customer,
               value_source: "customers.id",
               caption_source: "customers.name",
               value_field: "id",
               label_field: "name",
               source_path: "customers",
               filters: [{:eq, "customers.active", true}],
               order_by: ["customers.name"],
               presentation: %{control: :select}
             }

      assert diagnostics.proposed_sections == []
      assert {:ok, _normalized, _diagnostics} = Domain.validate(domain)
    end

    test "generates deterministic string ids for choice source shorthand" do
      domain =
        choice_source_shorthand_domain()
        |> update_in([:source, :columns, :customer_id, :choice_source], fn shorthand ->
          shorthand
          |> Map.delete(:id)
          |> update_in([:source_relationship], &Map.delete(&1, :id))
        end)

      assert {:ok, normalized, _diagnostics} = Domain.normalize(domain)

      assert normalized.source.columns.customer_id.choice_source == "customer_id_choice_source"

      assert Map.has_key?(normalized.choice_sources, "customer_id_choice_source")
      assert Map.has_key?(normalized.source_relationships, "customer_id_source_relationship")

      assert normalized.choice_sources["customer_id_choice_source"].source_relationship ==
               "customer_id_source_relationship"

      assert {:ok, _normalized, _diagnostics} = Domain.validate(domain)
    end

    test "normalizes colocated source column write policy into writes.fields" do
      domain =
        minimal_query_domain()
        |> put_in([:source, :columns, :status, :write], %{
          insertable: true,
          updatable: true,
          required_on: [:insert]
        })
        |> put_in([:source, :columns, :total, :write], %{updatable: true})
        |> Map.put(:writes, %{
          operations: %{
            insert: %{enabled: true},
            update: %{enabled: true, require_filter: true}
          }
        })

      assert {:ok, normalized, diagnostics} = Domain.normalize(domain)
      assert diagnostics.errors == []

      refute Map.has_key?(normalized.source.columns.status, :write)
      refute Map.has_key?(normalized.source.columns.total, :write)

      assert normalized.writes.fields == %{
               status: %{insertable: true, updatable: true, required_on: [:insert]},
               total: %{updatable: true}
             }

      assert {:ok, contract} = WriteContract.compile(domain)
      assert WriteContract.writable?(contract, :insert, :status)
      assert WriteContract.writable?(contract, :update, :total)
      refute WriteContract.writable?(contract, :insert, :id)
    end

    test "accepts a portable legacy format validator without crashing unsafe-term checks" do
      domain =
        minimal_query_domain()
        |> put_in([:source, :columns, :status, :write], %{
          insertable: true,
          validators: [{:format, ~r/[a-z]+/}]
        })
        |> Map.put(:writes, %{operations: %{insert: %{enabled: true}}})

      assert {:ok, _normalized, _diagnostics} = Domain.validate(domain)
      assert {:ok, _contract} = WriteContract.compile(domain)

      assert {:ok, %{"op" => "text.pattern"}} =
               Legacy.field_test({:format, ~r/[a-z]+/})
    end

    test "normalizes colocated source association write policy into writes.relationships" do
      child_domain =
        minimal_query_domain()
        |> put_in([:source, :source_table], "order_items")
        |> put_in([:source, :fields], [:id, :order_id, :status])
        |> put_in([:source, :columns], %{
          id: %{type: :integer},
          order_id: %{type: :integer},
          status: %{type: :string, write: %{insertable: true, updatable: true}}
        })
        |> Map.put(:writes, %{operations: %{insert: %{enabled: true}}})

      domain =
        minimal_query_domain()
        |> put_in([:source, :associations, :items], %{
          queryable: :items,
          field: :items,
          owner_key: :id,
          related_key: :order_id,
          cardinality: :many,
          write: %{
            enabled: true,
            ownership: :owned,
            allowed_ops: [:insert],
            domain: child_domain,
            identity_fields: [:id],
            strategy: :sync,
            delete_missing: true
          }
        })
        |> Map.put(:writes, %{operations: %{insert: %{enabled: true}}})

      assert {:ok, normalized, diagnostics} = Domain.normalize(domain)
      assert diagnostics.errors == []
      refute Map.has_key?(normalized.source.associations.items, :write)

      assert normalized.writes.relationships.items.cardinality == :many
      assert normalized.writes.relationships.items.parent_key == :id
      assert normalized.writes.relationships.items.child_key == :order_id
      assert normalized.writes.relationships.items.ownership == :owned
      assert normalized.writes.relationships.items.domain == child_domain
    end

    test "duplicate colocated and canonical write policy fails closed" do
      domain =
        minimal_query_domain()
        |> put_in([:source, :columns, :status, :write], %{updatable: true})
        |> put_in([:source, :associations, :items], %{
          queryable: :items,
          write: %{enabled: true, cardinality: :many, ownership: :owned}
        })
        |> Map.put(:writes, %{
          operations: %{update: %{enabled: true}},
          fields: %{"status" => %{updatable: true}},
          relationships: %{"items" => %{enabled: true, cardinality: :many, ownership: :owned}}
        })

      assert {:ok, normalized, diagnostics} = Domain.normalize(domain)
      assert Enum.count(diagnostics.errors, &(&1.code == :duplicate_write_authoring)) == 2
      refute Map.has_key?(normalized.writes.fields, :status)
      refute Map.has_key?(normalized.writes.fields, "status")
      refute Map.has_key?(normalized.writes.relationships, :items)
      refute Map.has_key?(normalized.writes.relationships, "items")

      assert {:error, diagnostics} = Domain.validate(domain)
      assert Enum.count(diagnostics.errors, &(&1.code == :duplicate_write_authoring)) == 2

      assert {:error, %Selecto.Write.Error{type: :invalid_domain}} =
               WriteContract.compile(domain)
    end

    test "read-only columns and associations do not grant write authority" do
      domain =
        minimal_query_domain()
        |> put_in([:source, :associations, :items], %{
          queryable: :items,
          owner_key: :id,
          related_key: :order_id,
          cardinality: :many
        })
        |> Map.put(:writes, %{operations: %{update: %{enabled: true}}})

      assert {:ok, normalized, diagnostics} = Domain.normalize(domain)
      assert diagnostics.errors == []
      refute Map.has_key?(normalized.writes, :fields)
      refute Map.has_key?(normalized.writes, :relationships)

      assert {:ok, contract} = WriteContract.compile(domain)
      refute contract.fields_declared?
      refute WriteContract.writable?(contract, :update, :status)

      assert {:error, %Selecto.Write.Error{type: :write_policy_missing}} =
               WriteContract.require_write_policy(contract, :update)
    end

    test "merges colocated policy with non-overlapping canonical write fields" do
      domain =
        minimal_query_domain()
        |> put_in([:source, :columns, :status, :write], %{updatable: true})
        |> Map.put(:writes, %{
          operations: %{update: %{enabled: true}},
          fields: %{total: %{updatable: true}}
        })

      assert {:ok, normalized, diagnostics} = Domain.normalize(domain)
      assert diagnostics.errors == []

      assert normalized.writes.fields == %{
               status: %{updatable: true},
               total: %{updatable: true}
             }
    end

    test "returns diagnostics for non-map input" do
      assert {:error, diagnostics} = Domain.normalize(:not_a_domain)

      assert [%{code: :invalid_domain}] = diagnostics.errors
    end

    test "warns on invalid schema_version and uses the current version" do
      domain = Map.put(minimal_query_domain(), :schema_version, "draft")

      {:ok, normalized, diagnostics} = Domain.normalize(domain)

      assert normalized.schema_version == 1
      refute diagnostics.schema_version_inferred

      assert %{
               code: :invalid_schema_version,
               value: "draft",
               schema_version: 1
             } = warning_for(diagnostics, :invalid_schema_version)
    end

    test "warns on malformed current section shapes without failing normalization" do
      domain =
        minimal_query_domain()
        |> Map.merge(%{
          name: %{bad: :name},
          source: :orders,
          schemas: [],
          joins: "bad",
          filters: [],
          default_selected: :id,
          custom_columns: [],
          extensions: :not_a_list_or_map
        })

      {:ok, normalized, diagnostics} = Domain.normalize(domain)

      assert normalized.source == :orders

      assert invalid_shape_sections(diagnostics) == [
               :custom_columns,
               :default_selected,
               :extensions,
               :filters,
               :joins,
               :name,
               :schemas,
               :source
             ]
    end

    test "warns on malformed proposed section shapes without deep validation" do
      domain =
        minimal_query_domain()
        |> Map.merge(%{
          writes: [],
          actions: [],
          capabilities: [],
          source_relationships: [],
          choice_sources: []
        })

      {:ok, normalized, diagnostics} = Domain.normalize(domain)

      assert normalized.writes == []

      assert invalid_shape_sections(diagnostics) == [
               :actions,
               :capabilities,
               :choice_sources,
               :source_relationships,
               :writes
             ]
    end
  end

  describe "compose/2" do
    test "null overlay entries delete nested keys before validation" do
      base =
        minimal_query_domain()
        |> put_in([:source, :columns, :total, :label], "Old")
        |> Map.put(:filters, %{"old" => %{field: :total, label: "Old"}})

      overlay = %{source: %{columns: %{total: %{label: nil}}}, filters: %{"old" => nil}}
      assert {:ok, normalized, _} = Domain.compose(base, overlay)
      refute Map.has_key?(normalized.source.columns.total, :label)
      assert normalized.query.filters == %{}
      assert base.source.columns.total.label == "Old"
      assert {:error, _} = Domain.compose(base, %{source: %{columns: %{total: nil}}})
    end

    test "deep-merges overlays with explicit list semantics" do
      base =
        minimal_query_domain()
        |> put_in([:source, :redact_fields], [:internal_notes])
        |> put_in([:filters], %{
          "status" => %{field: :status, label: "Status"}
        })

      overlay_one = %{
        source: %{
          columns: %{
            total: %{label: "Total"}
          },
          redact_fields: [:tenant_secret]
        },
        filters: %{
          "status" => %{label: "Order Status"}
        }
      }

      overlay_two = %{
        source: %{
          columns: %{
            total: %{format: :currency}
          },
          redact_fields: [:tenant_secret, :audit_token]
        },
        required_selected: [:id, :status]
      }

      assert {:ok, normalized, diagnostics} = Domain.compose(base, [overlay_one, overlay_two])

      assert normalized.source.columns.total == %{
               type: :decimal,
               label: "Total",
               format: :currency
             }

      assert normalized.source.redact_fields == [:internal_notes, :tenant_secret, :audit_token]
      assert normalized.query.filters["status"] == %{field: :status, label: "Order Status"}
      assert normalized.query.required_selected == [:id, :status]

      refute :domain_composition_collision in warning_codes(diagnostics)
    end

    test "applies extension merge_domain callbacks after overlay composition" do
      overlay = %{
        extensions: [
          {ComposeExtension, filter_id: "extension_status"}
        ]
      }

      assert {:ok, normalized, _diagnostics} = Domain.compose(minimal_query_domain(), overlay)

      assert normalized.extensions == [{ComposeExtension, [filter_id: "extension_status"]}]

      assert normalized.query.filters["extension_status"] == %{
               field: :status,
               source: :extension
             }
    end

    test "deep-merges declarative extension metadata and editor overlays" do
      base =
        minimal_query_domain()
        |> Map.put(:extensions, %{reporting: %{enabled: true, color: "blue"}})
        |> Map.put(:writes, %{
          operations: %{update: %{enabled: true}},
          fields: %{status: %{updatable: true}}
        })
        |> Map.put(:editors, %{order: %{fields: [:status], description: "Original"}})

      overlay = %{
        extensions: %{reporting: %{color: "green", size: "wide"}},
        editors: %{order: %{label: "Details"}}
      }

      assert {:ok, normalized, _} = Domain.compose(base, overlay)
      assert normalized.extensions == %{reporting: %{enabled: true, color: "green", size: "wide"}}
      assert normalized.editors.order.fields == [%{field: :status}]
      assert normalized.editors.order.description == "Original"
      assert normalized.editors.order.label == "Details"

      assert {:error, _} =
               Domain.compose(base, %{editors: %{order: %{fields: %{status: %{help: "invalid"}}}}})

      assert Selecto.Extensions.from_domain(normalized.domain) == []
    end

    test "warns when overlays update existing reference registry entries" do
      base =
        minimal_query_domain()
        |> Map.put(:choice_sources, %{
          customer_choices: %{domain: :customers, value_field: :id, label_field: :name}
        })

      overlay = %{
        choice_sources: %{
          "customer_choices" => %{presentation: %{control: :autocomplete}}
        }
      }

      assert {:ok, normalized, diagnostics} = Domain.compose(base, overlay)

      assert normalized.choice_sources.customer_choices == %{
               domain: :customers,
               value_field: :id,
               label_field: :name,
               presentation: %{control: :autocomplete}
             }

      assert %{
               code: :domain_composition_collision,
               section: :choice_sources,
               key: "customer_choices",
               overlay_index: 0
             } = warning_for(diagnostics, :domain_composition_collision)
    end

    test "returns diagnostics for invalid overlays" do
      assert {:error, diagnostics} = Domain.compose(minimal_query_domain(), [:not_an_overlay])

      assert [
               %{
                 code: :invalid_domain_overlay,
                 overlay_index: 0,
                 actual: :atom
               }
             ] = diagnostics.errors
    end

    test "rejects duplicate colocated and canonical policy in an overlay" do
      overlay = %{
        source: %{columns: %{status: %{write: %{updatable: true}}}},
        writes: %{fields: %{status: %{updatable: true}}}
      }

      assert {:error, diagnostics} = Domain.compose(minimal_query_domain(), overlay)

      assert [
               %{
                 code: :duplicate_write_authoring,
                 overlay_index: 0,
                 path: [:source, :columns, :status, :write]
               }
             ] = diagnostics.errors
    end
  end

  describe "describe/1" do
    test "returns structured inspection output for normalized domains" do
      domain =
        choice_source_shorthand_domain()
        |> Map.put(:capabilities, %{
          "customer.choose" => %{operations: [:choice_source]}
        })
        |> Map.put(:actions, %{
          choose_customer: %{type: :choice_source, capability: "customer.choose"}
        })
        |> Map.put(:writes, %{
          operations: %{update: %{require_filter: true}},
          fields: %{customer_id: %{updatable: true}},
          relationships: %{line_items: %{writable: true, cardinality: :many}},
          scope: %{tenant: %{required: true, field: :customer_id}},
          hooks: %{before_validate: [{__MODULE__, :inspect_test_hook}]},
          transitions: %{status: %{"open" => ["closed"]}}
        })

      assert {:ok, normalized, _diagnostics} = Domain.normalize(domain)
      assert {:ok, inspection, diagnostics} = Domain.describe(normalized)

      assert inspection.schema_version == 1
      assert inspection.name == "Orders"
      assert inspection.projections == [:query, :write, :ui, :api, :import, :query_contract]
      assert inspection.diagnostics.error_count == 0
      assert inspection.counts.source_fields == 4
      assert inspection.counts.choice_sources == 1
      assert inspection.counts.source_relationships == 1
      assert inspection.counts.field_choice_bindings == 1
      assert inspection.counts.writes.operations == 1
      assert inspection.counts.writes.fields == 1
      assert inspection.counts.writes.relationships == 1
      assert inspection.counts.writes.scope == 1
      assert inspection.counts.writes.hooks == 1
      assert inspection.counts.actions == 1
      assert inspection.counts.capabilities == 1
      assert inspection.counts.capability_usages == 1

      assert inspection.registries.source_fields == ["customer_id", "id", "status", "total"]
      assert inspection.registries.choice_sources == [:customer_choices]
      assert inspection.writes.transitions == [:status]
      assert inspection.writes.relationships == [:line_items]
      assert inspection.writes.scope == %{tenant: %{required: true, field: :customer_id}}

      assert [
               %{
                 id: "before_validate",
                 runtime: :host_code,
                 portable: false,
                 count: 1,
                 refs: [
                   %{
                     kind: :module_function,
                     module: "Selecto.DomainTest",
                     function: "inspect_test_hook",
                     extra_args: 0
                   }
                 ]
               }
             ] = inspection.writes.hooks

      assert [
               %{
                 id: :customer,
                 target_domain: :customers,
                 source_field: :customer_id,
                 target_field: "id",
                 source_path: "customers",
                 virtual_join_count: 1,
                 filters_count: 1
               }
             ] = inspection.source_relationships

      assert [
               %{
                 id: :customer_choices,
                 domain: :customers,
                 source_relationship: :customer,
                 value_field: "id",
                 label_field: "name",
                 source_path: "customers",
                 filters_count: 1,
                 order_by_count: 1,
                 presentation: %{control: :select}
               }
             ] = inspection.choice_sources

      assert [
               %{
                 field: :customer_id,
                 choice_source: :customer_choices,
                 compact?: true,
                 reference?: true,
                 path: [:source, :columns, :customer_id]
               }
             ] = inspection.field_choice_bindings

      assert [
               %{id: "customer.choose", operations: [:choice_source], action: nil}
             ] = inspection.capabilities

      assert %{
               format_version: 1,
               summary: %{
                 catalog_count: 1,
                 referenced_count: 1,
                 unreferenced_capabilities: [],
                 undeclared_references: [],
                 runtime_policy: :not_sampled
               },
               defaults: %{
                 undeclared_capability: :allow,
                 declared_without_resolver: :inspect_only,
                 runtime_decision_source: :none
               },
               catalog: [
                 %{
                   id: "customer.choose",
                   operations: ["choice_source"],
                   referenced_by: [
                     %{
                       capability: "customer.choose",
                       section: "actions",
                       role: "action",
                       id: "choose_customer",
                       path: "actions.choose_customer.capability"
                     }
                   ],
                   runtime_samples: []
                 }
               ],
               references: [
                 %{
                   capability: "customer.choose",
                   section: "actions",
                   role: "action",
                   id: "choose_customer",
                   path: "actions.choose_customer.capability"
                 }
               ]
             } = inspection.capability_visibility

      assert [
               %{
                 section: :actions,
                 count: 1,
                 items: [:choose_customer],
                 reason: "business command definitions and execution surfaces"
               },
               %{
                 section: :capabilities,
                 count: 1,
                 items: ["customer.choose"],
                 reason: "authorization capability catalog"
               },
               %{
                 section: :choice_sources,
                 count: 1,
                 items: [:customer_choices],
                 reason: "cross-domain choices and constraint policy"
               },
               %{
                 section: :source_relationships,
                 count: 1,
                 items: [:customer],
                 reason: "cross-domain source bindings"
               },
               %{
                 section: :writes,
                 count: 6,
                 items: %{
                   operations: [:update],
                   fields: [:customer_id],
                   relationships: [:line_items],
                   transitions: [:status],
                   validations_count: 0,
                   constraints_count: 0,
                   scope: %{tenant: %{required: true, field: :customer_id}},
                   hooks: [
                     %{
                       id: "before_validate",
                       runtime: :host_code,
                       portable: false,
                       count: 1,
                       refs: [
                         %{
                           kind: :module_function,
                           module: "Selecto.DomainTest",
                           function: "inspect_test_hook",
                           extra_args: 0
                         }
                       ]
                     }
                   ]
                 },
                 reason:
                   "write operations, fields, relationships, scope, hooks, validations, constraints, and transitions"
               }
             ] = inspection.security_review

      assert [
               %{
                 capability: "customer.choose",
                 section: :actions,
                 role: :action,
                 id: :choose_customer,
                 path: [:actions, :choose_customer, :capability]
               }
             ] = inspection.capability_usage

      assert [
               %{id: :choose_customer, type: :choice_source, capability: "customer.choose"}
             ] = inspection.actions

      assert diagnostics.schema_version == 1
    end

    test "lists capability usage across query and operation surfaces" do
      domain =
        query_contract_domain()
        |> put_in([:source, :columns, :total, :capability], "order.total")
        |> put_in([:capabilities, "order.total"], %{operations: [:select]})
        |> Map.put(:detail_actions, %{
          order_detail: %{
            type: :external_link,
            capability: "order.view",
            payload: %{url_template: "/orders/{{id}}"}
          }
        })
        |> Map.put(:actions, %{
          choose_customer: %{type: :choice_source, capability: "customer.choose"}
        })

      assert {:ok, inspection, _diagnostics} = Domain.describe(domain)

      assert inspection.counts.capability_usages == 9

      assert %{
               capability: "order.total",
               section: :source,
               role: :field,
               field: :total,
               path: [:source, :columns, :total, :capability]
             } in inspection.capability_usage

      assert %{
               capability: "order.filter",
               section: :filters,
               role: :query_filter,
               id: "status_filter",
               path: [:filters, "status_filter", :capability]
             } in inspection.capability_usage

      assert %{
               capability: "order.rank",
               section: :functions,
               role: :query_function,
               id: "similarity",
               path: [:functions, "similarity", :capability]
             } in inspection.capability_usage

      assert %{
               capability: "order.member",
               section: :query_members,
               role: :query_member,
               group: :values,
               id: :status_lookup,
               path: [:query_members, :values, :status_lookup, :capability]
             } in inspection.capability_usage

      assert %{
               capability: "order.view",
               section: :published_views,
               role: :published_view,
               id: "order_rollup",
               path: [:published_views, "order_rollup", :capability]
             } in inspection.capability_usage

      assert %{
               capability: "order.view",
               section: :detail_actions,
               role: :detail_action,
               id: :order_detail,
               path: [:detail_actions, :order_detail, :capability]
             } in inspection.capability_usage

      assert %{
               capability: "customer.choose",
               section: :actions,
               role: :action,
               id: :choose_customer,
               path: [:actions, :choose_customer, :capability]
             } in inspection.capability_usage

      assert %{
               capability: "customer.choose",
               section: :choice_sources,
               role: :choice_source,
               id: :customer_choices,
               path: [:choice_sources, :customer_choices, :capability]
             } in inspection.capability_usage

      assert %{
               capability: "customer.view",
               section: :schemas,
               role: :field,
               field: :name,
               path: [:schemas, :customers, :columns, :name, :capability]
             } in inspection.capability_usage
    end

    test "accepts authored domains and includes normalization diagnostics" do
      assert {:ok, inspection, diagnostics} = Domain.describe(generated_style_domain())

      assert inspection.registries.filters == ["name"]
      assert inspection.registries.custom_columns == ["name_upper"]
      assert inspection.counts.query_members == 0
      assert :schema_version_inferred in inspection.diagnostics.warning_codes
      assert :unknown_sections in inspection.diagnostics.warning_codes
      assert diagnostics.schema_version_inferred
    end

    test "returns diagnostics for invalid inspection inputs" do
      assert {:error, diagnostics} = Domain.describe(:not_a_domain)

      assert [%{code: :invalid_domain}] = diagnostics.errors
    end
  end

  describe "project/2" do
    test "projects a query-facing domain without unknown or write sections" do
      {:ok, normalized, _diagnostics} = Domain.normalize(generated_style_domain())

      projection = Domain.project(normalized, :query)

      assert projection.schema_version == 1
      assert projection.name == "Orders"
      assert projection.source.source_table == "orders"
      assert projection.default_selected == [:id, :name]
      assert projection.filters["name"].type == :string
      assert projection.custom_columns["name_upper"].type == :string
      assert projection.pagination.default_limit == 50
      assert projection.retarget == %{default_target: :customers}

      refute Map.has_key?(projection, :pivot)
      refute Map.has_key?(projection, :writes)
      refute Map.has_key?(projection, :actions)
      refute Map.has_key?(projection, :detail_actions)
    end

    test "projects a write-facing domain without old top-level write keys" do
      {:ok, normalized, _diagnostics} = Domain.normalize(write_style_domain())

      projection = Domain.project(normalized, :write)

      assert projection.schema_version == 1
      assert projection.columns.status.type == :string
      assert projection.writes.operations.insert.fields == [:status, :total]
      assert projection.actions == %{}
      assert projection.capabilities == %{}
      assert projection.source_relationships == %{}
      assert projection.choice_sources == %{}

      refute Map.has_key?(projection, :writable)
      refute Map.has_key?(projection, :required_on_insert)
      refute Map.has_key?(projection, :soft_delete_field)
      refute Map.has_key?(projection, :transitions)
      refute Map.has_key?(projection, :filters)
      refute Map.has_key?(projection, :detail_actions)
    end

    test "projects a ui-facing domain with display defaults and actions" do
      {:ok, normalized, _diagnostics} =
        detail_action_domain()
        |> Map.merge(future_sections())
        |> Domain.normalize()

      projection = Domain.project(normalized, :ui)

      assert projection.detail_actions.profile.type == :modal
      assert projection.actions.approve_invoice.type == :transition
      assert projection.capabilities["invoice.view"].operations == [:select, :detail]
      assert projection.choice_sources.customer_choices.domain == :customers
      assert projection.filters == %{}

      refute Map.has_key?(projection, :writes)
      refute Map.has_key?(projection, :query_members)
      refute Map.has_key?(projection, :source_relationships)
      refute Map.has_key?(projection, :future_runtime_metadata)
    end

    test "projects an api-facing domain with read, write, action, and reference sections" do
      {:ok, normalized, _diagnostics} =
        write_style_domain()
        |> Map.merge(future_sections())
        |> Domain.normalize()

      projection = Domain.project(normalized, :api)

      assert projection.filters == %{}
      assert projection.query_members == %{}
      assert projection.columns.status.type == :string
      assert projection.writes.operations.insert.fields == [:status, :total]
      assert projection.actions.approve_invoice.type == :transition
      assert projection.capabilities["invoice.view"].operations == [:select, :detail]
      assert projection.source_relationships.customer.target_domain == :customers
      assert projection.choice_sources.customer_choices.domain == :customers

      refute Map.has_key?(projection, :writable)
      refute Map.has_key?(projection, :future_runtime_metadata)
    end

    test "hidden columns cannot advertise public query roles or explicit operators" do
      enabled = %{
        hidden: true,
        detail_selectable: true,
        filterable: true,
        sortable: true,
        groupable: true,
        aggregatable: true,
        comparators: [:eq],
        aggregate_functions: [:sum]
      }

      for flags <- [enabled, Map.new(enabled, fn {key, value} -> {to_string(key), value} end)] do
        domain =
          query_contract_domain()
          |> update_in([:source, :columns, :total], &Map.merge(&1, flags))
          |> update_in([:schemas, :customers, :columns, :name], &Map.merge(&1, flags))
          |> update_in([:custom_columns, "status_label"], &Map.merge(&1, flags))

        assert {:ok, contract, _diagnostics} = Domain.query_contract(domain)

        for id <- ["total", "customers.name", "customer.name", "status_label"] do
          field = Enum.find(contract.fields, &(&1.id == id))
          assert field

          for role <- [:detail_selectable, :filterable, :sortable, :groupable, :aggregatable] do
            refute Map.fetch!(field, role), "hidden #{id} advertised #{role}"
          end

          assert field.comparators == []
          assert field.aggregate_functions == []
        end

        visible = Enum.find(contract.fields, &(&1.id == "customer_id"))
        assert visible.detail_selectable and visible.filterable and visible.sortable
        assert visible.groupable and visible.aggregatable
      end
    end

    test "query contracts retain authored field descriptions across sources and joins" do
      for key <- [:description, "description"] do
        domain =
          query_contract_domain()
          |> update_in([:source, :columns, :total], &Map.put(&1, key, "Order amount"))
          |> update_in(
            [:schemas, :customers, :columns, :name],
            &Map.put(&1, key, "Customer company")
          )
          |> update_in([:custom_columns, "status_label"], &Map.put(&1, key, "Operational label"))

        assert {:ok, contract, _} = Domain.query_contract(domain)
        fields = Map.new(contract.fields, &{&1.id, &1})
        assert fields["total"].description == "Order amount"
        assert fields["customers.name"].description == "Customer company"
        assert fields["customer.name"].description == "Customer company"
        assert fields["status_label"].description == "Operational label"
        refute Map.has_key?(fields["id"], :description)
      end
    end

    test "joined fields inherit schema filters without a named filter" do
      domain = Map.delete(query_contract_domain(), :filters)
      assert {:ok, contract, _} = Domain.query_contract(domain)
      fields = Map.new(contract.fields, &{&1.id, &1})
      assert fields["customer.name"].filterable
      assert :contains in fields["customer.name"].comparators
      assert fields["customer.id"].comparators == fields["customers.id"].comparators
      refute fields["status_label"].filterable

      for flags <- [
            %{filterable: false},
            %{"query_filterable" => 0},
            %{hidden: true, filterable: true},
            %{internal: true, filterable: true},
            %{"redacted" => 1}
          ] do
        column = Map.merge(%{type: :string, comparators: [:eq]}, flags)
        changed = put_in(domain, [:schemas, :customers, :columns, :name], column)
        assert {:ok, contract, _} = Domain.query_contract(changed)
        field = Enum.find(contract.fields, &(&1.id == "customer.name"))
        refute field.filterable
        assert field.comparators == []
      end
    end

    test "withheld names have no joined filters" do
      domain = query_contract_domain()

      for changed <- [
            put_in(domain, [:schemas, :customers, :redact_fields], ["name"]),
            put_in(domain, [:schemas, :customers, :hidden_fields], [:name]),
            Map.put(domain, :redact_fields, ["customer.name"])
          ] do
        assert {:ok, contract, _} = Domain.query_contract(changed)
        field = Enum.find(contract.fields, &(&1.id == "customer.name"))
        refute field.filterable
        assert field.comparators == []
      end
    end

    test "projects a constrained query contract for tools and AI" do
      {:ok, normalized, _diagnostics} = Domain.normalize(query_contract_domain())

      projection = Domain.project(normalized, :query_contract)

      assert projection.schema_version == 1
      assert projection.name == "Orders"
      assert projection.projection == :query_contract
      assert projection.source == %{source_table: "orders", primary_key: :id}
      assert projection.defaults.default_selected == [:id, "customers.name"]

      customer_id_field = Enum.find(projection.fields, &(&1.id == "customer_id"))

      assert %{
               id: "customer_id",
               source: :source,
               relation: :source,
               field: "customer_id",
               type: :integer,
               label: "Customer",
               capability_target: %{resource: :orders, action: :read},
               choice_source: :customer_choices,
               detail_selectable: true,
               filterable: true,
               sortable: true,
               groupable: true,
               aggregatable: true,
               aggregate_functions: [:count, :count_distinct, :sum, :avg, :min, :max]
             } = customer_id_field

      assert :between in customer_id_field.comparators

      assert %{id: "total", default_aggregate: :sum} =
               Enum.find(projection.fields, &(&1.id == "total"))

      assert %{
               id: "customers.name",
               capability: "customer.view",
               capability_target: %{resource: :customers, action: :read}
             } = Enum.find(projection.fields, &(&1.id == "customers.name"))

      assert %{
               id: "customers.name",
               source: :schema,
               relation: :customers,
               field: "name",
               type: :string,
               detail_selectable: true,
               filterable: true,
               sortable: true,
               groupable: true,
               aggregatable: false,
               aggregate_functions: []
             } = customers_name_field = Enum.find(projection.fields, &(&1.id == "customers.name"))

      assert %{
               id: "customer.name",
               source: :join,
               relation: :customer,
               field: "name",
               type: :string,
               detail_selectable: true,
               filterable: true
             } = customer_name_field = Enum.find(projection.fields, &(&1.id == "customer.name"))

      assert :contains in customer_name_field.comparators

      assert :contains in customers_name_field.comparators

      assert %{
               id: "inserted_at",
               type: :utc_datetime,
               filterable: true,
               sortable: true,
               groupable: true,
               aggregatable: false,
               aggregate_functions: [],
               default_grouping: :month
             } = inserted_at_field = Enum.find(projection.fields, &(&1.id == "inserted_at"))

      assert :between in inserted_at_field.comparators

      assert %{
               id: "status_label",
               source: :custom_column,
               relation: nil,
               type: :string,
               detail_selectable: true,
               filterable: false,
               sortable: true,
               groupable: true,
               aggregatable: false,
               comparators: [],
               aggregate_functions: []
             } = Enum.find(projection.fields, &(&1.id == "status_label"))

      assert [
               %{
                 id: "customer",
                 path: ["customer"],
                 parent: :source,
                 target_schema: :customers,
                 type: :left,
                 cardinality: :one,
                 fields: ["id", "name"],
                 nested_count: 0
               }
             ] = projection.joins

      assert %{
               id: "recent",
               field: nil,
               type: :boolean,
               virtual?: true,
               comparators: []
             } = Enum.find(projection.filters, &(&1.id == "recent"))

      assert %{
               id: "status_filter",
               field: "status",
               type: :string,
               capability: "order.filter",
               virtual?: false
             } = status_filter = Enum.find(projection.filters, &(&1.id == "status_filter"))

      assert :contains in status_filter.comparators

      assert %{
               id: "customer.name",
               field: "customer.name",
               type: :string,
               virtual?: false
             } =
               customer_name_filter =
               Enum.find(projection.filters, &(&1.id == "customer.name"))

      assert :contains in customer_name_filter.comparators

      assert [
               %{
                 id: "similarity",
                 kind: :scalar,
                 sql_name: "public.similarity",
                 allowed_in: [:select, :order_by],
                 capability: "order.rank",
                 args: [
                   %{name: :left, type: :string, source: :selector},
                   %{name: :right, type: :string, source: :value}
                 ]
               }
             ] = projection.functions

      assert [
               %{id: :recent_orders, columns: ["id", "status"], join?: true}
             ] = projection.query_members.ctes

      assert [
               %{
                 id: :status_lookup,
                 columns: ["status", "label"],
                 alias: "status_lookup",
                 rows_count: 1,
                 capability: "order.member"
               }
             ] = projection.query_members.values

      assert [
               %{
                 id: "order_rollup",
                 database_name: "reporting.order_rollup",
                 kind: :view,
                 columns: [%{id: "order_id", type: :integer}],
                 capability: "order.view"
               }
             ] = projection.published_views

      assert [
               %{
                 id: :customer_choices,
                 domain: :customers,
                 source_relationship: :customer,
                 value_field: "id",
                 label_field: "name",
                 capability: "customer.choose"
               }
             ] = projection.choice_sources

      assert [
               %{
                 id: :customer,
                 target_domain: :customers,
                 source_field: "customer_id",
                 target_field: "id"
               }
             ] = projection.source_relationships

      assert [
               %{
                 field: "customer_id",
                 choice_source: :customer_choices,
                 compact?: true,
                 reference?: false
               }
             ] = projection.field_choice_bindings

      assert projection.capability_ids == [
               "customer.choose",
               "customer.view",
               "order.filter",
               "order.member",
               "order.rank",
               "order.view"
             ]

      refute Map.has_key?(projection, :writes)
      refute Map.has_key?(projection, :actions)
      refute Map.has_key?(projection, :detail_actions)
      refute inspect(projection) =~ "#Function<"
    end

    test "query contracts identify joins that multiply root rows" do
      domain =
        query_contract_domain()
        |> put_in([:source, :associations, :line_items], %{
          queryable: :line_items,
          owner_key: :id,
          related_key: :order_id
        })
        |> put_in([:schemas, :line_items], %{
          source_table: "line_items",
          primary_key: :id,
          fields: [:id, :order_id, :sku],
          columns: %{
            id: %{type: :integer},
            order_id: %{type: :integer},
            sku: %{type: :string}
          },
          associations: %{}
        })
        |> put_in([:joins, :line_items], %{type: :left})

      assert {:ok, normalized, _diagnostics} = Domain.normalize(domain)
      projection = Domain.project(normalized, :query_contract)

      assert %{cardinality: :many, path: ["line_items"]} =
               Enum.find(projection.joins, &(&1.id == "line_items"))
    end

    test "raises for unknown projections and raw domains" do
      {:ok, normalized, _diagnostics} = Domain.normalize(minimal_query_domain())

      assert_raise ArgumentError, ~r/unknown Selecto domain projection :export/, fn ->
        Domain.project(normalized, :export)
      end

      assert_raise ArgumentError, ~r/expected a normalized Selecto domain/, fn ->
        Domain.project(minimal_query_domain(), :query)
      end
    end
  end

  describe "query_contract/1" do
    test "normalizes authored domains and returns query contract diagnostics" do
      assert {:ok, contract, diagnostics} = Domain.query_contract(query_contract_domain())

      assert contract.projection == :query_contract
      assert contract.source == %{source_table: "orders", primary_key: :id}
      assert Enum.any?(contract.fields, &(&1.id == "customer_id"))
      assert "order.filter" in contract.capability_ids
      assert diagnostics.schema_version_inferred
      assert :schema_version_inferred in warning_codes(diagnostics)
    end

    test "accepts normalized domains directly" do
      {:ok, normalized, _normalize_diagnostics} = Domain.normalize(query_contract_domain())

      assert {:ok, contract, diagnostics} = Domain.query_contract(normalized)

      assert contract.projection == :query_contract
      assert Enum.any?(contract.choice_sources, &(&1.id == :customer_choices))
      refute diagnostics.schema_version_inferred
      refute :schema_version_inferred in warning_codes(diagnostics)
    end

    test "retains the tenant field needed by query consumers" do
      domain =
        query_contract_domain()
        |> update_in([:source, :fields], &(&1 ++ [:tenant_id]))
        |> put_in([:source, :columns, :tenant_id], %{type: :integer, internal: true})
        |> put_in([:source, :tenant_field], :tenant_id)

      assert {:ok, contract, _diagnostics} = Domain.query_contract(domain)
      assert contract.source.tenant_field == :tenant_id
      tenant = Enum.find(contract.fields, &(&1.id == "tenant_id"))
      refute tenant.detail_selectable
      refute tenant.filterable
      assert tenant.comparators == []
      refute tenant.sortable
      refute tenant.aggregatable
    end

    test "internal fields are closed to every use, whatever the domain says of one" do
      internal = %{type: :integer, internal: true}

      open = %{
        filterable: true,
        sortable: true,
        groupable: true,
        aggregatable: true,
        comparators: [:gt],
        aggregates: [:sum]
      }

      domain =
        query_contract_domain()
        |> update_in([:source, :fields], &(&1 ++ [:secret_score, :exposed_score]))
        |> put_in([:source, :columns, :secret_score], internal)
        |> put_in([:source, :columns, :exposed_score], Map.merge(internal, open))

      assert {:ok, contract, _diagnostics} = Domain.query_contract(domain)

      for name <- ["secret_score", "exposed_score"], do: assert_closed(contract, name)

      assert_raise ArgumentError, fn ->
        domain
        |> Map.delete(:published_views)
        |> Selecto.configure!(:mock_connection)
        |> Selecto.select(["id"])
        |> Selecto.filter({"exposed_score", {:gt, 1}})
        |> Selecto.to_sql()
      end
    end

    test "a field that a list or a path withholds is closed as a marked one is" do
      domain = query_contract_domain()

      for {hide, name} <- [
            {&put_in(&1, [:source, :redact_fields], [:total]), "total"},
            {&put_in(&1, [:source, :hidden_fields], [:total]), "total"},
            {&Map.put(&1, :redact_fields, ["total"]), "total"},
            {&Map.put(&1, :columns, %{"total" => %{hidden: true}}), "total"},
            {&put_in(&1, [:schemas, :customers, :redact_fields], [:name]), "customer.name"},
            {&Map.put(&1, :redact_fields, ["customer.name"]), "customer.name"},
            {&Map.put(&1, :columns, %{"customer.name" => %{internal: true}}), "customer.name"}
          ] do
        assert {:ok, contract, _diagnostics} = Domain.query_contract(hide.(domain))
        assert_closed(contract, name)
      end
    end

    defp assert_closed(contract, name) do
      case Enum.find(contract.fields, &(&1.id == name)) do
        nil ->
          :ok

        field ->
          for role <- [:detail_selectable, :filterable, :sortable, :groupable, :aggregatable],
              do: refute(field[role], "#{name} is #{role}")

          assert {field.comparators, field.aggregate_functions} == {[], []}
      end
    end

    test "uses full paths for nested join fields" do
      domain =
        query_contract_domain()
        |> put_in([:schemas, :customers, :fields], [:id, :name, :region_id])
        |> put_in([:schemas, :customers, :columns, :region_id], %{type: :integer})
        |> put_in([:schemas, :customers, :associations, :region], %{
          queryable: :regions,
          owner_key: :region_id,
          related_key: :id
        })
        |> put_in([:schemas, :regions], %{
          source_table: "regions",
          primary_key: :id,
          fields: [:id, :name],
          columns: %{id: %{type: :integer}, name: %{type: :string}},
          associations: %{}
        })
        |> put_in([:joins, :customer, :joins], %{region: %{type: :left}})

      assert {:ok, contract, _diagnostics} = Domain.query_contract(domain)
      assert Enum.any?(contract.fields, &(&1.id == "customer.region.name" and &1.filterable))
      refute Enum.any?(contract.fields, &(&1.id == "region.name"))
      assert Enum.any?(contract.joins, &(&1.path == ["customer", "region"]))
    end

    test "returns diagnostics for invalid query contract inputs" do
      assert {:error, diagnostics} = Domain.query_contract(:not_a_domain)

      assert [%{code: :invalid_domain}] = diagnostics.errors
    end
  end

  defp warning_codes(diagnostics) do
    Enum.map(diagnostics.warnings, & &1.code)
  end

  defp warning_for(diagnostics, code) do
    Enum.find(diagnostics.warnings, &(&1.code == code))
  end

  defp invalid_shape_sections(diagnostics) do
    diagnostics.warnings
    |> Enum.filter(&(&1.code == :invalid_section_shape))
    |> Enum.map(& &1.section)
    |> Enum.sort()
  end

  defp minimal_query_domain do
    %{
      name: "Orders",
      source: %{
        source_table: "orders",
        primary_key: :id,
        fields: [:id, :status, :total],
        redact_fields: [],
        columns: %{
          id: %{type: :integer},
          status: %{type: :string},
          total: %{type: :decimal}
        },
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end

  defp generated_style_domain do
    minimal_query_domain()
    |> Map.merge(%{
      default_selected: [:id, :name],
      filters: %{
        "name" => %{name: "Name", type: :string}
      },
      domain_data: %{
        source: :fixture
      },
      extensions: [
        {ExampleExtension, []}
      ],
      custom_columns: %{
        "name_upper" => %{name: "Upper Name", select: {:func, "upper", [:name]}, type: :string}
      },
      subfilters: %{},
      window_functions: %{},
      pagination: %{
        default_limit: 50,
        max_limit: 1000
      },
      retarget: %{
        default_target: :customers
      },
      pivot: %{}
    })
  end

  defp write_style_domain do
    minimal_query_domain()
    |> Map.merge(%{
      writable: [:status, :total],
      required_on_insert: [:status],
      soft_delete_field: :deleted_at,
      columns: %{
        status: %{type: :string},
        total: %{type: :decimal}
      },
      transitions: %{
        submitted: %{to: [:paid, :cancelled]}
      },
      writes: %{
        operations: %{
          insert: %{fields: [:status, :total]},
          update: %{fields: [:status]}
        },
        fields: %{
          status: %{writable: true, required_on_insert: true},
          total: %{writable: true}
        },
        relationships: %{},
        constraints: %{}
      }
    })
  end

  defp detail_action_domain do
    minimal_query_domain()
    |> Map.put(:detail_actions, %{
      profile: %{
        name: "Profile",
        type: :modal,
        required_fields: [:id],
        payload: %{title: "Order"}
      },
      docs: %{
        name: "Docs",
        type: :iframe_modal,
        required_fields: [:id],
        payload: %{url_template: "/orders/{{id}}/docs"}
      },
      external: %{
        name: "External",
        type: :external_link,
        required_fields: [:id],
        payload: %{url_template: "https://example.test/orders/{{id}}"}
      },
      live: %{
        name: "Live",
        type: :live_component,
        required_fields: [:id],
        payload: %{module: ExampleLiveComponent}
      }
    })
  end

  defp query_member_domain do
    minimal_query_domain()
    |> Map.put(:query_members, %{
      ctes: %{
        delivered_orders: %{
          query: fn selecto -> selecto end,
          columns: ["id", "total"],
          join: [owner_key: :id, related_key: :id]
        }
      },
      values: %{
        status_lookup: %{
          rows: [["delivered", "Delivered"]],
          columns: ["status", "label"],
          as: "status_lookup"
        }
      },
      subqueries: %{
        high_value_orders: %{
          query: fn selecto -> selecto end,
          type: :inner,
          on: [%{left: "id", right: "order_id"}]
        }
      },
      laterals: %{
        expand_tags: %{
          source: {:unnest, "\"selecto_root\".\"tags\""},
          join_type: :left,
          as: "tag_rows"
        }
      },
      unnests: %{
        tags: %{
          array_field: "tags",
          as: "tag",
          ordinality: "tag_position"
        }
      }
    })
  end

  defp query_contract_domain do
    minimal_query_domain()
    |> put_in([:source, :fields], [:id, :status, :total, :customer_id, :inserted_at])
    |> put_in([:source, :columns, :customer_id], %{
      type: :integer,
      label: "Customer",
      choice_source: :customer_choices,
      capability_target: %{resource: :orders, action: :read}
    })
    |> put_in([:source, :columns, :total, :default_aggregate], :sum)
    |> put_in([:source, :columns, :inserted_at], %{
      type: :utc_datetime,
      label: "Inserted At",
      default_grouping: :month
    })
    |> put_in([:source, :associations, :customer], %{
      queryable: :customers,
      owner_key: :customer_id,
      related_key: :id
    })
    |> Map.put(:schemas, %{
      customers: %{
        source_table: "customers",
        primary_key: :id,
        fields: [:id, :name],
        columns: %{
          id: %{type: :integer},
          name: %{
            type: :string,
            capability: "customer.view",
            capability_target: %{resource: :customers, action: :read}
          }
        },
        associations: %{}
      }
    })
    |> Map.merge(%{
      joins: %{customer: %{type: :left}},
      default_selected: [:id, "customers.name"],
      filters: %{
        "customer.name" => %{
          type: :string,
          label: "Customer Name"
        },
        "recent" => %{
          type: :boolean,
          label: "Recent"
        },
        "status_filter" => %{
          field: :status,
          type: :string,
          label: "Status",
          capability: "order.filter"
        }
      },
      functions: %{
        "similarity" => %{
          kind: :scalar,
          sql_name: "public.similarity",
          allowed_in: [:select, :order_by],
          capability: "order.rank",
          args: [
            %{name: :left, type: :string, source: :selector},
            %{name: :right, type: :string, source: :value}
          ],
          returns: :float
        }
      },
      query_members: %{
        ctes: %{
          recent_orders: %{
            query: fn selecto -> selecto end,
            columns: ["id", "status"],
            join: [owner_key: :id, related_key: :id]
          }
        },
        values: %{
          status_lookup: %{
            rows: [["open", "Open"]],
            columns: ["status", "label"],
            as: "status_lookup",
            capability: "order.member"
          }
        }
      },
      published_views: %{
        "order_rollup" => %{
          database_name: "reporting.order_rollup",
          kind: :view,
          query: fn selecto -> selecto end,
          columns: %{order_id: %{type: :integer}},
          capability: "order.view"
        }
      },
      custom_columns: %{
        "status_label" => %{select: {:field, :status}, type: :string}
      },
      source_relationships: %{
        customer: %{
          target_domain: :customers,
          source_field: :customer_id,
          target_field: :id
        }
      },
      choice_sources: %{
        customer_choices: %{
          domain: :customers,
          value_field: :id,
          label_field: :name,
          source_relationship: :customer,
          capability: "customer.choose"
        }
      },
      capabilities: %{
        "customer.choose" => %{operations: [:choice_source]},
        "customer.view" => %{operations: [:query_select_field]},
        "order.filter" => %{operations: [:filter]},
        "order.member" => %{operations: [:query_member]},
        "order.rank" => %{operations: [:select]},
        "order.view" => %{operations: [:select]}
      }
    })
  end

  defp future_section_domain do
    minimal_query_domain()
    |> Map.merge(future_sections())
  end

  defp choice_source_shorthand_domain do
    minimal_query_domain()
    |> put_in([:source, :fields], [:id, :status, :total, :customer_id])
    |> put_in([:source, :columns, :customer_id], %{
      type: :integer,
      choice_source: %{
        id: :customer_choices,
        domain: :customers,
        source_relationship: %{
          id: :customer,
          virtual_join: [
            %{working_field: :customer_id, source_field: "customers.id", required: true}
          ],
          filters: [{:eq, "customers.tenant_id", {:context, :tenant_id}}]
        },
        value_source: "customers.id",
        caption_source: "customers.name",
        filters: [{:eq, "customers.active", true}],
        order_by: ["customers.name"],
        presentation: :select
      }
    })
  end

  defp future_sections do
    %{
      schema_version: 2,
      capabilities: %{
        "invoice.view" => %{operations: [:select, :detail]}
      },
      actions: %{
        approve_invoice: %{
          type: :transition,
          transition: :approve,
          required_fields: [:id]
        }
      },
      source_relationships: %{
        customer: %{
          target_domain: :customers,
          source_field: :customer_id,
          target_field: :id
        }
      },
      choice_sources: %{
        customer_choices: %{
          domain: :customers,
          value_field: :id,
          label_field: :name
        }
      },
      future_runtime_metadata: %{mode: :experimental}
    }
  end
end
