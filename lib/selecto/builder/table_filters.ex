defmodule Selecto.Builder.TableFilters do
  @moduledoc false
  # A relation that states filters of its own reads its own copy of the table, from which
  # the other rows were deleted (`Selecto.Domain.TableFilters`). Where the SQL writes the
  # name of the relation's table, that is
  #
  #     (SELECT * FROM table selecto_rows WHERE filters)
  #
  # so it holds for each kind of join, in a collection, a hierarchy and a new root alike.

  alias Selecto.Builder.OwnerKey
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.Sql.Helpers
  alias Selecto.Builder.Sql.Where
  alias Selecto.Domain.JsonRuntime
  alias Selecto.Domain.TableFilters
  alias Selecto.RelatedRowFilter
  alias Selecto.Runtime.Context

  @rows "selecto_rows"

  @doc "The table of a relation, written `name`, without the rows that its filters leave out."
  @spec table(Selecto.t(), map(), iodata(), iodata()) :: iodata()
  def table(selecto, relation, name, sample \\ []) do
    case TableFilters.of(relation) do
      [] ->
        [name, sample]

      _filters ->
        condition = condition(selecto, relation, @rows)
        ["(SELECT * FROM ", name, " ", @rows, sample, " WHERE ", condition, ")"]
    end
  end

  @doc """
  The table that a join reads. One that only names a table says nothing of filters, so it
  may not name a table for which the domain states some.
  """
  @spec joined(Selecto.t(), map()) :: iodata()
  def joined(selecto, config) do
    relation = Map.get(config, :relation) || %{}
    name = Helpers.relation_identifier(selecto, config.source)

    cond do
      Map.get(relation, :source_table) == config.source ->
        table(selecto, relation, name)

      is_nil(Helpers.list_kind(selecto, to_string(config.source))) and
          TableFilters.table?(Map.get(selecto, :domain) || %{}, config.source) ->
        refuse("a join that only names the table #{config.source}, which has required_filters")

      true ->
        name
    end
  end

  @doc "The filters of a relation as one condition on the row `row`."
  @spec condition(Selecto.t(), map(), String.t()) :: iodata()
  def condition(selecto, relation, row) do
    filters = relation |> TableFilters.of() |> Enum.map(&{:selecto_scope, &1})

    source = relation |> JsonRuntime.relation() |> Map.delete(:required_filters)

    # A computed column need not be among the fields.
    fields = Enum.uniq_by(List.wrap(source[:fields]) ++ Map.keys(source.columns), &to_string/1)
    source = Map.merge(source, %{fields: fields, associations: %{}, redact_fields: []})

    # The filter of a table may read a column that a query may not.
    domain =
      RelatedRowFilter.unredacted_domain(%{
        name: "Table",
        source: source,
        schemas: %{},
        joins: %{},
        redact_fields: [],
        required_filters: TableFilters.of(relation)
      })

    runtime = selecto.runtime || Context.new(selecto.adapter, :compile_only)
    local = Selecto.configure!(domain, runtime, adapter: selecto.adapter, validate: false)

    local = %{
      local
      | set: Map.merge(local.set, Map.take(selecto.set, [:as_of, :as_of_input, :timezone]))
    }

    local = put_in(local.set[:trusted_domain_filter], true)

    {_joins, sql, _params} = Where.build(local, {:and, filters})
    OwnerKey.rename(sql, "selecto_root", row)
  end

  @doc false
  @spec refuse(String.t()) :: no_return()
  def refuse(what) do
    ScopeRefusal.unsupported!(
      Selecto.Error.validation_error("unsupported: #{what}", %{
        code: :unsupported_feature,
        unsupported_feature: :table_filters
      }),
      :unsupported_feature
    )
  end
end
