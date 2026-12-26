defmodule Selecto.Domain.Contract do
  @moduledoc """
  Canonical schema-v1 domain contract checks.

  This module validates the normalized shape produced by `Selecto.Domain`,
  including relations, joins, query metadata, query members, published views,
  detail actions, writes, capabilities, actions, source relationships, choice
  sources, co-domains, domain dependencies, consumer operation and experience
  registries, field bindings, and field descriptions. Runtime configuration separately validates
  the authored map unless a caller explicitly requests normalized validation.
  """

  use Selecto.Domain.Constants

  alias Selecto.Domain.Contract.Actions
  alias Selecto.Domain.Contract.Capabilities
  alias Selecto.Domain.Contract.ChoiceSources
  alias Selecto.Domain.Contract.CoDomains
  alias Selecto.Domain.Contract.Components
  alias Selecto.Domain.Contract.ConsumerRegistries
  alias Selecto.Domain.Contract.DetailActions
  alias Selecto.Domain.Contract.DomainDependencies
  alias Selecto.Domain.Contract.Editors
  alias Selecto.Domain.Contract.Events
  alias Selecto.Domain.Contract.FieldBindings
  alias Selecto.Domain.Contract.Imports
  alias Selecto.Domain.Contract.Joins
  alias Selecto.Domain.Contract.PublishedViews
  alias Selecto.Domain.Contract.Query
  alias Selecto.Domain.Contract.QueryMembers, as: QueryMembersValidator
  alias Selecto.Domain.Contract.Relations
  alias Selecto.Domain.Contract.Shared.Core
  alias Selecto.Domain.Contract.SourceRelationships
  alias Selecto.Domain.Contract.Writes
  alias Selecto.Domain.JoinConditions
  alias Selecto.Domain.Values
  alias Selecto.Rule.Contract, as: RuleContract
  alias Selecto.Write.SharedContract

  @required_sections [:source, :schemas]

  @type error :: %{
          required(:code) => atom(),
          required(:message) => String.t(),
          required(:path) => [term()]
        }

  @doc """
  Returns `:ok` when a normalized domain satisfies the schema-v1 contract.
  """
  @spec validate(map()) :: :ok | {:error, [error()]}
  def validate(normalized_domain) when is_map(normalized_domain) do
    case errors(normalized_domain) do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  @doc """
  Returns structured contract errors for a normalized domain.
  """
  @spec errors(map()) :: [error()]
  def errors(%{authored_domain: authored_domain} = normalized_domain) do
    source = Map.get(normalized_domain, :source)
    schemas = Map.get(normalized_domain, :schemas, %{})
    joins = Map.get(normalized_domain, :joins, %{})
    query = Map.get(normalized_domain, :query, %{})
    projection = Map.get(normalized_domain, :projection, %{})
    writes = Map.get(normalized_domain, :writes, %{})
    capabilities = Map.get(normalized_domain, :capabilities, %{})
    actions = Map.get(normalized_domain, :actions, %{})
    events = Map.get(normalized_domain, :events, %{})
    source_relationships = Map.get(normalized_domain, :source_relationships, %{})
    choice_sources = Map.get(normalized_domain, :choice_sources, %{})
    co_domains = Map.get(normalized_domain, :co_domains, %{})
    domain_dependencies = Map.get(normalized_domain, :domain_dependencies, [])
    operations = Map.get(normalized_domain, :operations, %{})
    experiences = Map.get(normalized_domain, :experiences, %{})
    detail_actions = Map.get(normalized_domain, :detail_actions, %{})
    editors = Map.get(normalized_domain, :editors, %{})
    imports = Map.get(normalized_domain, :imports, %{})
    components = Map.get(normalized_domain, :components, %{})
    field_index = Core.field_index(source, schemas, projection, joins)

    []
    |> validate_required_sections(authored_domain)
    |> validate_tenant_requirement(authored_domain)
    |> Writes.validate_shared(normalized_domain.domain)
    |> Kernel.++(Selecto.RatioMeasures.errors(normalized_domain.domain))
    |> Kernel.++(Selecto.ComputedOwnerKeys.errors(normalized_domain.domain))
    |> Kernel.++(Selecto.RelatedRowFilter.domain_errors(normalized_domain.domain))
    |> Kernel.++(SharedContract.errors(normalized_domain.domain))
    |> Kernel.++(SelectoUpdato.Confirmation.errors(normalized_domain.domain))
    |> Kernel.++(Selecto.Domain.Ownership.errors(normalized_domain.domain))
    |> Kernel.++(Selecto.Domain.TableFilters.errors(normalized_domain.domain))
    |> Kernel.++(Selecto.Domain.Synonyms.errors(authored_domain))
    |> Kernel.++(Selecto.PathAliases.errors(authored_domain))
    |> Relations.validate(source, schemas)
    |> Kernel.++(Values.validate(normalized_domain))
    |> Kernel.++(JoinConditions.errors(normalized_domain))
    |> Joins.validate(joins, source, schemas)
    |> Query.validate(
      query,
      field_index,
      Map.get(normalized_domain, :json_admission, false),
      Core.library_field_index(field_index, source, schemas)
    )
    |> QueryMembersValidator.validate(query)
    |> PublishedViews.validate(query)
    |> Writes.validate(writes, field_index, %{source: source, schemas: schemas})
    |> Kernel.++(RuleContract.errors(normalized_domain))
    |> Capabilities.validate(capabilities)
    |> Capabilities.validate_query_references(query, detail_actions, capabilities)
    |> Events.validate(events)
    |> Actions.validate(actions, capabilities, writes, events, field_index, source)
    |> Editors.validate(editors, writes, actions, source, schemas)
    |> DetailActions.validate(detail_actions, field_index, editors, source)
    |> Imports.validate(imports, source, writes, actions)
    |> SourceRelationships.validate(source_relationships, field_index, capabilities)
    |> ChoiceSources.validate(choice_sources, source_relationships, capabilities)
    |> CoDomains.validate(co_domains)
    |> DomainDependencies.validate(domain_dependencies)
    |> ConsumerRegistries.validate(:operations, operations)
    |> ConsumerRegistries.validate(:experiences, experiences)
    |> FieldBindings.validate(source, schemas, projection, choice_sources, field_index)
    |> Components.validate(components)
    |> Enum.reverse()
  end

  def errors(_normalized_domain) do
    [
      Core.error(
        :invalid_normalized_domain,
        [],
        "expected a normalized Selecto domain from Selecto.Domain.normalize/1"
      )
    ]
  end

  # `tenant_required` and its alias `require_tenant` are booleans, or 0/1 (a
  # number or a "0"/"1" string); when both are present they must agree.
  @doc false
  def tenant_requirement_errors(domain), do: validate_tenant_requirement([], domain)

  defp validate_tenant_requirement(errors, authored_domain) do
    values =
      for key <- [:tenant_required, :require_tenant],
          not is_nil(Core.map_value(authored_domain, key)) do
        {key, Selecto.Tenant.requirement_value(Core.map_value(authored_domain, key))}
      end

    errors =
      Enum.reduce(values, errors, fn
        {key, :error}, errors ->
          [
            Core.error(:invalid_tenant_requirement, [key], "domain #{key} must be boolean")
            | errors
          ]

        _value, errors ->
          errors
      end)

    case values do
      [{_, {:ok, left}}, {_, {:ok, right}}] when left != right ->
        [
          Core.error(
            :invalid_tenant_requirement,
            [:require_tenant],
            "domain requirement aliases conflict"
          )
          | errors
        ]

      _ ->
        errors
    end
  end

  defp validate_required_sections(errors, authored_domain) do
    Enum.reduce(@required_sections, errors, fn section, acc ->
      if Core.has_key?(authored_domain, section) do
        acc
      else
        [
          Core.error(
            :missing_required_section,
            [section],
            "required domain section #{inspect(section)} is missing",
            section: section
          )
          | acc
        ]
      end
    end)
  end
end
