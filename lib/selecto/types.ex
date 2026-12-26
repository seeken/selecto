defmodule Selecto.Types do
  @moduledoc """
  Comprehensive type definitions for the Selecto query builder.

  This module defines all the types used throughout Selecto for better
  developer experience and Dialyzer support.
  """

  # Core primitive types
  @type atom_or_string :: atom() | String.t()
  @type field_name :: atom() | String.t()
  @type table_name :: String.t()

  # Database types
  @type column_type ::
          :integer
          | :string
          | :text
          | :boolean
          | :decimal
          | :float
          | :date
          | :time
          | :utc_datetime
          | :naive_datetime
          | :binary
          | :uuid
          | :json
          | :array
          | :geometry
          | :geography
          | :point
          | :linestring
          | :polygon
          | :multipoint
          | :multilinestring
          | :multipolygon
          | :geometrycollection

  @type column_definition :: %{
          required(:type) => column_type(),
          optional(:icon) => atom() | String.t(),
          optional(:icon_family) => atom() | String.t(),
          optional(:presentation_type) => :date | :datetime | :utc_datetime | :naive_datetime,
          optional(:default_grouping) => atom() | String.t() | map(),
          optional(:default_aggregate) => atom() | String.t() | map(),
          optional(:presentation) => %{
            optional(:semantic_type) => :measurement | :temporal | :number,
            optional(:quantity) => atom() | String.t(),
            optional(:canonical_unit) => atom() | String.t(),
            optional(:available_units) => [atom() | String.t()],
            optional(:default_unit) => atom() | String.t(),
            optional(:temporal_kind) => :instant | :local_date | :local_time | :naive_datetime,
            optional(:storage_timezone) => String.t(),
            optional(:display_timezone) => :viewer | String.t(),
            optional(:format) => map()
          },
          optional(:datetime_storage) =>
            :unix | :unix_s | :unix_seconds | :unix_ms | :unix_milliseconds | :javascript_ms,
          optional(:precision) => pos_integer(),
          optional(:scale) => non_neg_integer(),
          optional(:default) => term(),
          optional(:null) => boolean()
        }

  # Join types
  @type basic_join_type :: :left | :right | :inner | :full

  @type advanced_join_type ::
          :hierarchical
          | :tagging
          | :dimension
          | :star_dimension
          | :snowflake_dimension
          | :self_join
          | :full_outer_join

  @type join_type :: basic_join_type() | advanced_join_type()

  @type hierarchy_type :: :adjacency_list

  # Selector types for SELECT clauses
  @type basic_selector :: field_name() | number() | boolean() | nil

  @type function_selector ::
          {
            :func,
            function_name :: atom_or_string(),
            args :: [field_name() | term()]
          }
          | {:func, atom_or_string()}
          | {:func, atom_or_string(), [term()], keyword()}
          | {atom()}
          | {atom(), selector() | [selector()]}
          | {atom(), selector(), filter()}

  @type case_selector ::
          {
            :case,
            conditions :: [{condition :: term(), value :: term()}],
            else_value :: term()
          }
          | {:case, [{term(), term()}]}
          | {:case | :case_when, Selecto.Advanced.CaseExpression.Spec.t()}

  @type aliased_selector ::
          {:field, selector(), atom_or_string()}
          | {:as, selector(), atom_or_string()}

  @type literal_selector :: {:literal, term()} | {:literal_position, integer()}

  @type extract_selector :: {
          :extract,
          part :: String.t(),
          from_field :: field_name()
        }

  @type window_selector :: {
          :window,
          function_name :: String.t(),
          args :: [term()],
          window_spec :: term()
        }

  @type custom_selector :: {
          :custom,
          sql :: String.t(),
          params :: [term()]
        }

  @type selector ::
          basic_selector()
          | function_selector()
          | case_selector()
          | extract_selector()
          | window_selector()
          | custom_selector()
          | aliased_selector()
          | literal_selector()
          | {:raw_sql, String.t()}
          | {:custom_sql, String.t(), map()}
          | {:subquery, term(), [term()]}
          | {:computed_value | :computed_predicate, [term()]}
          | {:date_trunc, atom_or_string(), selector()}
          | {:date_trunc, atom_or_string(), selector(), map()}
          | {:datetime_format, selector(), String.t(), map()}
          | {:datetime_extract, selector(), atom_or_string(), map()}
          | {:text_normalize, selector(), map()}
          | {:bucket, selector(), map()}

  # Retarget feature types
  @type retarget_config :: %{
          required(:target_schema) => atom(),
          required(:join_path) => [atom()],
          optional(:preserve_filters) => boolean(),
          optional(:subquery_strategy) => :exists | :in | :join
        }

  @type retarget_join_path :: [
          %{
            required(:from_schema) => atom(),
            required(:to_schema) => atom(),
            required(:association_name) => atom(),
            required(:join_type) => join_type()
          }
        ]

  # Subselect feature types
  @type subselect_format :: :json_agg | :array_agg | :string_agg | :count | :sum

  @type subselect_selector :: %{
          required(:fields) => [field_name()],
          required(:target_schema) => atom() | String.t(),
          required(:format) => subselect_format(),
          optional(:alias) => String.t(),
          optional(:join_path) => [atom() | String.t()] | nil,
          optional(:nested) => [map()],
          optional(:joined) => [
            %{path: [atom() | String.t()], field: field_name(), key: String.t()}
          ],
          optional(:separator) => String.t(),
          optional(:order_by) => [order_spec()],
          optional(:limit) => pos_integer() | nil,
          optional(:after) => %{parent_key: integer() | String.t(), values: [term()]} | nil,
          optional(:guard) =>
            %{
              max_rows: pos_integer(),
              max_scalar_bytes: pos_integer(),
              max_projected_bytes: pos_integer()
            }
            | nil,
          optional(:text_fields) => [field_name()],
          optional(:filters) => [filter()]
        }

  @type subselect_config :: %{
          required(:target_table) => table_name(),
          required(:join_condition) => {field_name(), field_name()},
          required(:aggregation_type) => subselect_format(),
          optional(:additional_filters) => [filter()]
        }

  # Filter types for WHERE clauses
  @type comparison_operator ::
          :eq
          | :not_eq
          | :gt
          | :gte
          | :lt
          | :lte
          | :like
          | :case_insensitive_like
          | :not_like
          | :is_null
          | :not_null
          | :in
          | :not_in
          | :between
          | :not_between

  @type basic_filter :: {field_name(), term()}
  @type comparison_filter :: {field_name(), {comparison_operator(), term()}}
  @type logical_filter :: {:and | :or, [filter()]} | {:not, filter()}

  @type filter ::
          basic_filter()
          | comparison_filter()
          | logical_filter()
          | {[field_name()], {:text_search, term(), keyword()}}
          | {field_name(), comparison_operator(), term()}
          | {:array_contains | :array_contained | :array_overlap | :array_eq, field_name(),
             [term()]}
          | {:related_exists, atom() | String.t()}
          | {:related_exists, atom() | String.t(), filter()}
          | {:exists, term()}
          | {:exists, term(), [term()]}
          | {:raw_sql_filter, iodata_with_markers()}
          | {:udf, atom_or_string(), [term()]}

  # Order by types
  @type order_direction ::
          :asc | :desc | :asc_nulls_first | :asc_nulls_last | :desc_nulls_first | :desc_nulls_last
  @type order_spec ::
          selector() | {order_direction(), selector()} | {selector(), order_direction()}

  # Association types
  @type association :: %{
          required(:queryable) => atom(),
          required(:field) => atom(),
          required(:owner_key) => atom(),
          required(:related_key) => atom(),
          optional(:cardinality) => :one | :many,
          optional(:ownership) => :owned | :composition,
          optional(:key_compare) => :same,
          optional(:through) => [atom()] | map(),
          optional(:source_scope_key) => atom() | String.t(),
          optional(:target_scope_key) => atom() | String.t(),
          optional(:where) => map(),
          optional(:conditions) => [join_condition()]
        }

  # An association condition (Selecto.Domain.JoinConditions): an owner field
  # compared with a target field after the key equality.
  @type join_condition :: %{
          required(:left) => atom() | String.t(),
          required(:op) => :eq | :ne | :lt | :lte | :gt | :gte | String.t(),
          required(:right) => atom() | String.t(),
          optional(:open) => boolean() | 0 | 1
        }

  # Join configuration types
  @type basic_join_config :: %{
          required(:type) => basic_join_type(),
          optional(:name) => String.t(),
          optional(:on) => term(),
          optional(:joins) => %{atom() => join_config()}
        }

  @type hierarchical_join_config :: %{
          required(:type) => :hierarchical,
          required(:hierarchy_type) => hierarchy_type(),
          optional(:parent_field) => atom(),
          optional(:id_field) => atom(),
          optional(:depth_limit) => pos_integer(),
          optional(:joins) => %{atom() => join_config()}
        }

  @type tagging_join_config :: %{
          required(:type) => :tagging,
          optional(:tag_field) => atom(),
          optional(:joins) => %{atom() => join_config()}
        }

  @type dimension_join_config :: %{
          required(:type) => :dimension | :star_dimension | :snowflake_dimension,
          optional(:display_field) => atom(),
          optional(:dimension) => atom(),
          optional(:dimension_key) => atom(),
          optional(:display_fallback) => :dimension_key,
          optional(:joins) => %{atom() => join_config()}
        }

  @type join_config ::
          basic_join_config()
          | hierarchical_join_config()
          | tagging_join_config()
          | dimension_join_config()

  @type relation_source_kind :: :table | :view | :materialized_view

  # Schema types
  @type schema :: %{
          required(:name) => String.t(),
          required(:source_table) => table_name(),
          required(:primary_key) => atom(),
          required(:fields) => [atom()],
          required(:redact_fields) => [atom()],
          required(:columns) => %{atom() => column_definition()},
          required(:associations) => %{atom() => association()},
          optional(:source_kind) => relation_source_kind(),
          optional(:readonly) => boolean(),
          optional(:required_filters) => [filter()],
          optional(:custom_filters) => %{atom() => term()}
        }

  # Source (main table) configuration
  @type source :: %{
          required(:source_table) => table_name(),
          required(:primary_key) => atom(),
          required(:fields) => [atom()],
          required(:redact_fields) => [atom()],
          required(:columns) => %{atom() => column_definition()},
          required(:associations) => %{atom() => association()},
          optional(:source_kind) => relation_source_kind(),
          optional(:readonly) => boolean(),
          optional(:required_filters) => [filter()]
        }

  # Domain configuration
  @type query_member_registry :: %{
          optional(:ctes) => %{optional(atom() | String.t()) => map()},
          optional(:values) => %{optional(atom() | String.t()) => map()},
          optional(:subqueries) => %{optional(atom() | String.t()) => map()},
          optional(:laterals) => %{optional(atom() | String.t()) => map()},
          optional(:unnests) => %{optional(atom() | String.t()) => map()}
        }

  @type function_arg_spec :: %{
          required(:name) => atom() | String.t(),
          required(:type) => term(),
          required(:source) => :selector | :value | :literal
        }

  @type function_kind :: :scalar | :predicate | :table

  @type function_spec :: %{
          required(:kind) => function_kind(),
          required(:sql_name) => String.t(),
          optional(:args) => [function_arg_spec()],
          optional(:returns) => term(),
          optional(:allowed_in) => [atom()]
        }

  @type function_registry :: %{optional(atom() | String.t()) => function_spec()}

  @type detail_action_type :: :modal | :iframe_modal | :external_link | :live_component

  @type detail_action :: %{
          required(:name) => String.t(),
          required(:type) => detail_action_type(),
          optional(:description) => String.t(),
          optional(:required_fields) => [field_name()],
          optional(:payload) => map()
        }

  @type published_view_kind :: :view | :materialized_view

  @type published_view_spec :: %{
          required(:database_name) => String.t(),
          required(:kind) => published_view_kind(),
          required(:query) => function(),
          required(:columns) => %{optional(atom() | String.t()) => map()},
          optional(:indexes) => [map()],
          optional(:refresh) => map()
        }

  @type published_view_registry :: %{optional(atom() | String.t()) => published_view_spec()}

  @type query_library :: %{
          optional(:segments) => %{optional(atom() | String.t()) => map()},
          optional(:projections) => %{optional(atom() | String.t()) => map()},
          optional(:orderings) => %{optional(atom() | String.t()) => map()},
          optional(:views) => %{optional(atom() | String.t()) => map()}
        }

  @type domain :: %{
          required(:name) => String.t(),
          required(:source) => source(),
          required(:schemas) => %{atom() => schema()},
          required(:joins) => %{atom() => join_config()},
          optional(:default_selected) => [selector()],
          optional(:required_filters) => [filter()],
          optional(:required_selected) => [selector()],
          optional(:required_order_by) => [order_spec()],
          optional(:required_group_by) => [field_name()],
          optional(:filters) => %{String.t() => term()},
          optional(:detail_actions) => %{optional(atom() | String.t()) => detail_action()},
          optional(:imports) => map(),
          optional(:domain_data) => term(),
          optional(:extensions) => [term()],
          optional(:functions) => function_registry(),
          optional(:query_members) => query_member_registry(),
          optional(:published_views) => published_view_registry(),
          optional(:query_library) => query_library()
        }

  # Query set (mutable query state)
  @type query_set :: %{
          required(:selected) => [selector()],
          required(:filtered) => [filter()],
          optional(:required_filters) => [filter()],
          optional(:post_retarget_filters) => [filter()],
          required(:order_by) => [order_spec()],
          required(:group_by) => [field_name()],
          optional(:retarget_state) => retarget_config(),
          optional(:subselected) => [subselect_selector()],
          optional(:applied_query_library) => map()
        }

  @type tenant_context :: %{
          optional(:tenant_id) => term(),
          optional(:tenant_mode) => atom() | String.t(),
          optional(:tenant_field) => atom() | String.t(),
          optional(:prefix) => String.t(),
          optional(:namespace) => String.t(),
          optional(:required_filters) => [filter()]
        }

  # Main Selecto struct
  @type t :: %Selecto{}

  # Processed configuration (internal)
  @type processed_config :: %{
          required(:source) => source(),
          required(:source_table) => table_name(),
          required(:primary_key) => atom(),
          required(:columns) => %{String.t() => %{required(:name) => String.t()}},
          required(:joins) => %{atom() => processed_join()},
          required(:filters) => %{String.t() => term()},
          optional(:functions) => function_registry(),
          required(:domain_data) => term(),
          optional(:extensions) => [{module(), keyword()}],
          optional(:withheld) => nil | %{required(:columns) => map(), required(:joins) => map()}
        }

  @type processed_join :: %{
          required(:type) => join_type(),
          required(:source) => atom() | String.t(),
          required(:name) => String.t(),
          optional(:fields) => %{String.t() => %{required(:name) => String.t()}},
          optional(:filters) => %{String.t() => term()},
          optional(:joins) => %{atom() => processed_join()},
          optional(:parameters) => [term()],
          # Join-specific fields
          optional(:hierarchy_type) => hierarchy_type(),
          optional(:depth_limit) => pos_integer(),
          optional(:tag_field) => atom(),
          optional(:display_field) => atom(),
          optional(:dimension_key) => atom(),
          optional(:source_scope_key) => atom() | String.t(),
          optional(:target_scope_key) => atom() | String.t()
        }

  # SQL building types
  @type iodata_fragment :: iolist() | String.t()
  @type param_marker :: {:param, term()}
  @type cte_marker :: {:cte, name :: String.t(), iodata_fragment()}
  @type iodata_with_markers :: [iodata_fragment() | param_marker() | cte_marker()]

  @type sql_params :: [term()]
  @type sql_result :: {sql :: String.t(), params :: sql_params()}

  # CTE types
  @type cte_definition :: %{
          required(:name) => String.t(),
          required(:sql) => iodata_with_markers(),
          required(:params) => sql_params(),
          required(:recursive) => boolean()
        }

  # Query execution results
  @type result_aliases :: %{String.t() => String.t()} | [String.t() | nil]

  @type query_result :: {
          rows :: [[term()]],
          columns :: [String.t()],
          aliases :: result_aliases()
        }

  @type formatted_query_result ::
          query_result()
          | [map()]
          | String.t()
          | %Stream{}
          | (Enumerable.acc(), Enumerable.reducer() -> Enumerable.result())
  @type execute_result :: formatted_query_result()

  # Safe execute/2 results (tagged tuples with structured errors)
  @type execute_result_ok :: {:ok, formatted_query_result()}
  @type execute_result_error :: {:error, Selecto.Error.t()}
  @type safe_execute_result :: execute_result_ok() | execute_result_error()

  @type stream_row_result :: {
          row :: [term()],
          columns :: [String.t()],
          aliases :: [String.t()]
        }

  @type execute_stream_result_ok :: {:ok, Enumerable.t()}
  @type execute_stream_result_error :: {:error, Selecto.Error.t()}
  @type safe_execute_stream_result :: execute_stream_result_ok() | execute_stream_result_error()

  # Single row execution results
  @type single_row_result :: {row :: [term()], aliases :: result_aliases()}
  @type execute_one_result_ok :: {:ok, single_row_result()}
  @type execute_one_result_error :: {:error, Selecto.Error.t()}
  @type safe_execute_one_result :: execute_one_result_ok() | execute_one_result_error()

  # Builder types
  @type join_requirement :: {join_name :: atom(), required_for :: String.t()}
  @type join_dependencies :: [join_requirement()]

  @type builder_result :: {
          iodata_with_markers(),
          sql_params(),
          join_dependencies()
        }

  @type cte_builder_result :: {
          iodata_with_markers(),
          sql_params(),
          [cte_definition()]
        }

  # Configuration options
  @type configure_options :: [
          validate: boolean(),
          pool: boolean(),
          pool_options: keyword(),
          adapter: module(),
          rollup_sort_fix: boolean() | :auto,
          public_read_timeout: non_neg_integer()
        ]

  @type execute_options :: [
          clock: DateTime.t() | (-> DateTime.t()) | String.t(),
          default_timezone: String.t(),
          timezones: String.t(),
          db_context:
            keyword()
            | %{optional(:role) => String.t(), optional(:settings) => %{String.t() => String.t()}}
            | nil,
          timeout: timeout(),
          log: boolean(),
          max_rows: pos_integer(),
          receive_timeout: timeout(),
          queue_timeout: timeout(),
          stream_timeout: timeout(),
          analyze_complexity: boolean(),
          format: term(),
          format_options: keyword() | map(),
          cache: boolean(),
          cache_ttl: pos_integer(),
          cache_namespace: String.t(),
          stream_producer: function()
        ]

  @type sql_generation_options :: [
          emit_user_ctes: boolean(),
          unique_projection_aliases: boolean(),
          preserve_projection_aliases: boolean()
        ]

  # Option provider types for select filters
  @type static_option_provider :: %{
          type: :static,
          values: [term()]
        }

  @type domain_option_provider :: %{
          type: :domain,
          domain: atom(),
          value_field: atom(),
          display_field: atom(),
          filters: [filter()],
          order_by: [order_spec()]
        }

  @type enum_option_provider :: %{
          type: :enum,
          schema: module(),
          field: atom()
        }

  @type query_option_provider :: %{
          type: :query,
          query: String.t(),
          params: [term()]
        }

  @type option_provider ::
          static_option_provider()
          | domain_option_provider()
          | enum_option_provider()
          | query_option_provider()

  @type select_options_column :: %{
          required(:type) => :select_options,
          required(:option_provider) => option_provider(),
          required(:name) => String.t(),
          optional(:multiple) => boolean(),
          optional(:searchable) => boolean(),
          optional(:cache_ttl) => pos_integer()
        }

  # Error types
  @type sql_error :: term()

  # Utility types for better error messages
  @type maybe(t) :: {:ok, t} | {:error, term()}
  @type result(t, e) :: {:ok, t} | {:error, e}
end
