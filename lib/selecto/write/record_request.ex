defmodule Selecto.Write.RecordRequest do
  @moduledoc """
  Portable request for one protected root record used to form an update or
  upsert candidate.

  The request is supplied only inside a prepared-write transaction. Its command
  carries the scoped predicate and its field list names the record values the
  consumer needs to merge with submitted assignments before candidate rules run.

  `metadata` is that of the command whose row is read, or the part of it that says
  how the predicate compares (`tenant_fields`, `field_types`, `caller_predicates`).
  An adapter compiles the predicate with it, so that it reads no row that the
  command itself would not reach.

  `candidate: false` says that the row is only compared, and forms no candidate.

  `lock: false` asks for the row as it is, for somebody to look at. An adapter may lock it
  all the same.
  """

  @enforce_keys [:operation, :relation, :predicate, :fields]
  defstruct format: "selecto.record_state_request",
            format_version: 1,
            operation: nil,
            relation: nil,
            predicate: nil,
            context: %{},
            fields: [],
            metadata: %{},
            ownership: nil,
            candidate: true,
            lock: true

  @type t :: %__MODULE__{
          format: String.t(),
          format_version: pos_integer(),
          operation: :update | :upsert | String.t(),
          relation: atom() | String.t(),
          predicate: term(),
          context: map(),
          fields: [String.t()],
          metadata: map(),
          ownership: map() | nil,
          candidate: boolean(),
          lock: boolean()
        }
end
