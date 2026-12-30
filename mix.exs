defmodule Selecto.MixProject do
  use Mix.Project

  def project do
    [
      app: :selecto,
      version: "0.6.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      cli: cli(),
      name: "Selecto",
      description: "Beta: governed SQL queries, typed domains, writes and actions for Elixir",
      package: package(),

      # Test coverage
      test_coverage: [tool: ExCoveralls],

      # Dialyzer configuration
      dialyzer: [
        plt_core_path: "priv/plts",
        plt_file: {:no_warn, "priv/plts/dialyzer.plt"},
        plt_add_apps: [:jason, :mix],
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters: true
      ],

      # ExDoc configuration for better documentation
      docs: [
        main: "Selecto",
        # Named in the docs, but not documented themselves.
        skip_code_autolink_to: [
          "Selecto.Builder.ScopeRefusal",
          "Selecto.Tenant.host_filter/2"
        ],
        # Their specs name a hidden type: `Selecto.Tenant.Scope.t()`, `SelectoUpdato.Limits.t()`.
        skip_undefined_reference_warnings_on: [
          "Selecto.Policy.ensure_set_operation_compatible!/2",
          "Selecto.SetOperations.Spec",
          "SelectoUpdato.Operation"
        ],
        extras: [
          "README.md",
          "LICENSE",
          "docs/architecture_layers.md",
          "docs/domain_schema_v1.md",
          "docs/confirmation.md",
          "docs/field-rules-authoring.md",
          "docs/developer_contracts.md",
          "docs/typed_field_constants.md",
          "docs/function_verification.md",
          "docs/formal_verification.md",
          "docs/telemetry.md",
          "docs/domain_check.md",
          "docs/unsafe-domains.md",
          "docs/format_3_limits.md",
          "docs/contexts.md",
          "docs/host_business_logic.md",
          "docs/selecto_and_ash.md",
          "docs/db_context.md",
          "docs/query_library.md",
          "docs/expression_dsl.md",
          "docs/related_row_filters.md",
          "docs/native_builder_migration.md",
          "docs/error_configuration_migration.md",
          "docs/document_shapes.md",
          "docs/governed-lookups.md",
          "docs/nested_composition_contract.md",
          "docs/source_query_plans.md",
          "docs/strict_mode.md",
          "docs/production_guardrails.md",
          "docs/engine_configuration.md",
          "docs/tenant_scope.md",
          "docs/read_clocks.md",
          "docs/streams.md",
          "docs/guarded_json_collections.md",
          "docs/imports_and_editors.md",
          "docs/join_families.md",
          "docs/workload_tiering_duckdb.md",
          "docs/write_adapter_protocol.md",
          "docs/updato/overview.md",
          "docs/updato/developer_action_guide.md",
          "docs/updato/integration_guide.md",
          "docs/updato/nested_write_architecture.md",
          "docs/updato/portable_write_architecture.md",
          "docs/updato/document_actions.md",
          "docs/updato/multi_tenant_usage_patterns.md",
          "guides/complex_join_patterns.md",
          "guides/olap_and_hierarchical_patterns.md",
          "guides/advanced_usage.md",
          "guides/canned_pages.md"
        ],
        groups_for_modules: [
          Core: [Selecto, Selecto.Types],
          Builders: [
            Selecto.Builder.Sql,
            Selecto.Builder.CteSql,
            Selecto.Builder.Join
          ],
          "SQL Builders": [
            Selecto.Builder.Sql.Select,
            Selecto.Builder.Sql.Where,
            Selecto.Builder.Sql.Group,
            Selecto.Builder.Sql.Order,
            Selecto.Builder.Sql.Hierarchy
          ],
          Schema: [
            Selecto.Schema,
            Selecto.Schema.Join,
            Selecto.Schema.Column
          ],
          Utilities: [
            Selecto.Capabilities,
            Selecto.Capabilities.Decision,
            Selecto.Capabilities.Request,
            Selecto.Context,
            Selecto.QueryLibrary,
            Selecto.QueryLibrary.DSL,
            Selecto.SQL.Params,
            Selecto.DomainValidator,
            Selecto.Helpers
          ]
        ]
      ]
    ]
  end

  def cli do
    [
      preferred_envs: [
        coveralls: :test,
        "coveralls.detail": :test,
        "coveralls.post": :test,
        "coveralls.html": :test,
        "coveralls.json": :test,
        precommit: :test
      ]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      mod: {Selecto.Application, []},
      extra_applications: [:logger]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:postgrex, "~> 0.22", only: :test},
      {:exqlite, "~> 0.35", only: :test},
      {:myxql, "~> 0.6", only: :test},
      {:jason, "~> 1.2"},
      {:tzdata, "~> 1.2"},
      {:nimble_options, "~> 1.1"},
      {:uuid, "~> 1.1"},
      {:telemetry, "~> 1.4"},
      {:db_connection, "~> 2.0"},
      {:decimal, "~> 3.1 and >= 3.1.2"},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ecto_sql, "~> 3.13", optional: true},
      {:stream_data, "~> 1.3", only: :test},
      {:excoveralls, "~> 0.18", only: :test}
    ]
  end

  defp aliases do
    [
      "credo.atom_audit": ["credo -C atom_audit --all-priorities --strict"],
      precommit: [
        "compile --warnings-as-errors",
        "format --check-formatted",
        "cmd scripts/check_postgresql_boundary.sh",
        "cmd scripts/check_updato_portable_boundary.sh",
        "adapter.external",
        "credo",
        "credo.atom_audit",
        "test",
        "selecto.verify",
        "selecto_updato.verify",
        "xref graph --format cycles --label compile-connected --fail-above 0"
      ],
      "adapter.external": [
        "cmd scripts/check_external_adapter_package.sh"
      ]
    ]
  end

  defp package() do
    [
      files: [
        "lib",
        "mix.exs",
        "README.md",
        "LICENSE",
        "CHANGELOG.md",
        "docs/architecture_layers.md",
        "docs/domain_schema_v1.md",
        "docs/confirmation.md",
        "docs/field-rules-authoring.md",
        "docs/developer_contracts.md",
        "docs/typed_field_constants.md",
        "docs/function_verification.md",
        "docs/formal_verification.md",
        "docs/contexts.md",
        "docs/host_business_logic.md",
        "docs/selecto_and_ash.md",
        "docs/db_context.md",
        "docs/query_library.md",
        "docs/related_row_filters.md",
        "docs/expression_dsl.md",
        "docs/native_builder_migration.md",
        "docs/error_configuration_migration.md",
        "docs/document_shapes.md",
        "docs/governed-lookups.md",
        "docs/nested_composition_contract.md",
        "docs/source_query_plans.md",
        "docs/strict_mode.md",
        "docs/production_guardrails.md",
        "docs/engine_configuration.md",
        "docs/tenant_scope.md",
        "docs/read_clocks.md",
        "docs/streams.md",
        "docs/guarded_json_collections.md",
        "docs/imports_and_editors.md",
        "docs/join_families.md",
        "docs/workload_tiering_duckdb.md",
        "docs/telemetry.md",
        "docs/write_adapter_protocol.md",
        "docs/updato",
        "priv/telemetry_events.json",
        "priv/domain_check_diagnostics.v1.json",
        "priv/schemas/domain-v3",
        "docs/domain_check.md",
        "docs/unsafe-domains.md",
        "docs/format_3_limits.md",
        "priv/query_enforced_scalar_v2_type_classes.json",
        "guides",
        ".formatter.exs"
      ],
      licenses: ["MIT"],
      links: %{
        "GitHub" => "https://github.com/seeken/selecto",
        "SQL Patterns" => "https://seeken.github.io/selecto-sql-patterns",
        "Demo (Fly)" => "https://testselecto.fly.dev"
      },
      source_url: "https://github.com/seeken/selecto"
    ]
  end
end
