defmodule Selecto.Write.Capabilities do
  @moduledoc """
  Validates write-adapter capability reports and derives the capabilities a
  portable write value requires before it may be dispatched.

  Capability checks are deliberately performed in core Selecto. Updato emits
  portable intent and database adapters report what they can preserve; neither
  side is allowed to infer support from the other package's identity.
  """

  alias Selecto.Write.{Batch, Command, DocumentMutation, Error, Graph, ReferenceConditions}

  @protocol_version 1

  @type capability :: atom() | {:returning, atom()}
  @type capability_map :: %{
          required(:protocol_version) => pos_integer(),
          optional(atom()) => term()
        }

  @spec protocol_version() :: pos_integer()
  def protocol_version, do: @protocol_version

  @spec validate(term()) :: :ok | {:error, Error.t()}
  def validate(%{protocol_version: @protocol_version}), do: :ok

  def validate(%{protocol_version: version}) do
    {:error,
     Error.new(:write_protocol_mismatch, "write adapter uses an incompatible protocol version",
       details: %{expected: @protocol_version, actual: version}
     )}
  end

  def validate(capabilities) when is_map(capabilities) do
    {:error,
     Error.new(:invalid_write_capabilities, "write adapter did not report a protocol version",
       details: %{expected: @protocol_version, capabilities: capabilities}
     )}
  end

  def validate(capabilities) do
    {:error,
     Error.new(:invalid_write_capabilities, "write adapter capabilities must be a map",
       details: %{actual: capabilities}
     )}
  end

  @spec require(map(), Command.t() | Batch.t() | Graph.t()) ::
          :ok | {:error, Error.t()}
  def require(capabilities, write) do
    with :ok <- validate(capabilities) do
      required = requirements(write)

      missing =
        Enum.reject(required, &supported?(capabilities, &1)) ++ unchecked(capabilities, write)

      case missing do
        [] ->
          :ok

        _ ->
          missing(required, missing)
      end
    end
  end

  # `true` says no more than it did before the adapters named the kinds of their checks:
  # it holds for none that was added since.
  defp unnamed_kinds, do: ReferenceConditions.kinds() -- [insert: :stored, upsert: :stored]

  defp unchecked(capabilities, write) do
    known =
      case Map.get(capabilities, :reference_conditions) do
        kinds when is_list(kinds) -> kinds
        true -> unnamed_kinds()
        _none -> ReferenceConditions.kinds()
      end

    for command <- commands(write),
        kind <- ReferenceConditions.kinds(command),
        kind not in known,
        uniq: true,
        do: {:reference_conditions, kind}
  end

  defp commands(%Command{} = command), do: [command]
  defp commands(%Batch{commands: commands}), do: commands
  defp commands(%Graph{nodes: nodes}), do: for(node <- nodes, row <- node.rows, do: row.command)

  defp missing(required, missing) do
    {:error,
     Error.new(
       :write_capability_missing,
       "configured adapter cannot preserve the requested write semantics",
       details: %{required: required, missing: missing}
     )}
  end

  @doc false
  # A preparation makes its write inside the adapter's transaction. An adapter that does
  # not know this check would store the rows without it.
  def prepared(capabilities, prepare) do
    fn state ->
      result = prepare.(state)

      with {:ok, write} <- prepared_write(result),
           [_ | _] = checks <-
             Enum.filter([:reference_conditions, :stored_tenants], &(&1 in requirements(write))),
           [_ | _] = missing <-
             Enum.reject(checks, &supported?(capabilities, &1)) ++
               if(supported?(capabilities, :reference_conditions),
                 do: unchecked(capabilities, write),
                 else: []
               ) do
        missing(checks, missing)
      else
        _supported -> result
      end
    end
  end

  defp prepared_write(result)
       when is_tuple(result) and tuple_size(result) >= 2 and elem(result, 0) == :ok do
    case elem(result, 1) do
      %module{} = write when module in [Command, Batch, Graph] -> {:ok, write}
      _other -> :error
    end
  end

  defp prepared_write(_result), do: :error

  @spec requirements(Command.t() | Batch.t() | Graph.t()) :: [capability()]
  def requirements(%Command{} = command), do: command_requirements(command, true)

  def requirements(%Batch{commands: commands}) do
    [:transactions, :atomic_batch | Enum.flat_map(commands, &command_requirements(&1, true))]
    |> Enum.uniq()
  end

  def requirements(%Graph{} = graph) do
    rows = for node <- graph.nodes, row <- node.rows, do: row
    row_commands = Enum.map(rows, & &1.command)

    reference_only =
      if Enum.any?(
           rows,
           &(&1.reference_only or Map.get(&1.command.metadata, :reference_only) == true)
         ),
         do: [:reference_only_root],
         else: []

    requirements =
      [:transactions, :write_graph] ++
        reference_only ++
        Enum.flat_map(row_commands, &command_requirements(&1, false)) ++
        graph_generated_key_requirement(graph) ++ graph_returning_requirement(graph)

    Enum.uniq(requirements)
  end

  @spec supported?(map(), capability()) :: boolean()
  def supported?(capabilities, {:returning, operation})
      when is_map(capabilities) and is_atom(operation) do
    case Map.get(capabilities, :returning) do
      operations when is_map(operations) -> truthy?(Map.get(operations, operation))
      operations when is_list(operations) -> operation in operations
      value -> truthy?(value)
    end
  end

  def supported?(capabilities, capability) when is_map(capabilities) and is_atom(capability) do
    truthy?(Map.get(capabilities, capability))
  end

  defp command_requirements(command, include_returning?) do
    reference_only =
      if Map.get(command.metadata, :reference_only) == true,
        do: [:reference_only_root],
        else: []

    ([command.operation | command.required_capabilities] ++
       reference_only ++
       reference_requirements(command) ++
       stored_tenant_requirements(command) ++
       native_constraint_requirements(command) ++ document_requirements(command))
    |> maybe_require_returning(command, include_returning?)
    |> Enum.uniq()
  end

  # Derived from the checks, so that a write that is taken apart keeps the requirement.
  defp reference_requirements(command),
    do: if(ReferenceConditions.checks?(command), do: [:reference_conditions], else: [])

  # An upsert that writes a tenant updates only a row that has that tenant already.
  defp stored_tenant_requirements(%Command{metadata: %{stored_tenants: [_ | _]}}),
    do: [:stored_tenants]

  defp stored_tenant_requirements(_command), do: []

  defp document_requirements(%Command{
         metadata: %{document: %Selecto.Write.DocumentMutation{} = document},
         returning: returning
       }) do
    postimage =
      if DocumentMutation.root_patch?(document) and is_list(returning),
        do: [:document_postimage, {:returning, :update}],
        else: []

    DocumentMutation.capabilities(document) ++ postimage
  end

  defp document_requirements(%Command{metadata: %{document: _document}}),
    do: DocumentMutation.capabilities()

  defp document_requirements(_command), do: []

  defp native_constraint_requirements(%Command{native_constraints: [_ | _]}),
    do: [:native_constraint_mapping]

  defp native_constraint_requirements(_command), do: []

  defp maybe_require_returning(requirements, %Command{returning: :none}, _include?),
    do: requirements

  defp maybe_require_returning(requirements, command, true),
    do: [{:returning, command.operation} | requirements]

  defp maybe_require_returning(requirements, _command, false), do: requirements

  defp graph_generated_key_requirement(graph) do
    generated_values? =
      Enum.any?(graph.nodes, fn node ->
        Enum.any?(node.rows, fn row -> row.bindings != [] end)
      end)

    if generated_values?, do: [:generated_keys], else: []
  end

  defp graph_returning_requirement(%Graph{metadata: metadata} = graph) do
    case Map.get(metadata, :root_returning, :all) do
      :none ->
        []

      _returning ->
        case root_command(graph) do
          %Command{operation: operation} -> [{:returning, operation}]
          nil -> []
        end
    end
  end

  defp root_command(%Graph{root: {node_id, row_id}, nodes: nodes}) do
    with %{rows: rows} <- Enum.find(nodes, &(&1.id == node_id)),
         %{command: command} <- Enum.find(rows, &(&1.id == row_id)) do
      command
    else
      _ -> nil
    end
  end

  defp truthy?(value), do: value not in [nil, false]
end
