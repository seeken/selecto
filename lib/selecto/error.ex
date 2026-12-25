defmodule Selecto.Error do
  @moduledoc """
  The error and exception returned at Selecto's public engine boundaries.

  Match `code` for the refusal identity, `type` for the existing error family,
  and `details` for safe contextual information. Codes have two namespaces:
  Selecto-owned refusal codes are the finite atoms returned by `known_codes/0`;
  external driver conditions remain strings, including `"unique_violation"`,
  `"serialization_failure"` and `"query_canceled"`. External codes never create
  atoms. Match a driver's retryable conditions as strings, for example:

      case Selecto.execute(query) do
        {:error, %Selecto.Error{code: code}}
        when code in ["serialization_failure", "deadlock_detected"] -> :retry
        result -> result
      end

  The host decides whether an operation is safe to retry. Never replay a write
  that failed with `:transaction_outcome_unknown`: its `COMMIT` got no answer, so it may
  have been saved. The native
  `:missing_tenant_scope` code also recognizes the legacy required-read spelling
  `tenant_scope_missing`; its wire detail spelling remains unchanged.

  Safe configuration, reads, bundled write/action execution and transactions
  return `{:error, error}`. Bang configuration and lazy stream refusals raise
  this same exception. Unexpected host callback exceptions and native process
  cancellation retain their identity after transaction cleanup.

      case Selecto.execute(query) do
        {:ok, result} -> result
        {:error, %Selecto.Error{code: :missing_tenant_scope}} -> :scope_required
        {:error, %Selecto.Error{code: external}} when is_binary(external) ->
          {:unknown_refusal, external}
        {:error, error} -> {:error, error}
      end

  Read families include `:connection_error`, `:query_error`, `:validation_error`,
  `:configuration_error`, `:no_results`, `:multiple_results` and `:timeout_error`.
  Write families retain their existing atoms (for example `:validation` and
  `:authorization`). Driver failures omit raw messages, SQL, parameters and
  credentials. Diagnostic helpers may explicitly attach native `query`/`params`;
  canonical transport serializers retain their established field mapping.
  """

  defexception [:code, :type, :message, :details, :query, :params, :field]

  @impl true
  def exception(%__MODULE__{} = error), do: normalize(error)
  def exception(opts) when is_list(opts), do: __MODULE__ |> struct!(opts) |> normalize()
  def exception(message) when is_binary(message), do: new(:query_error, message)

  @doc "Returns the finite Selecto-owned refusal codes, represented as atoms."
  @spec known_codes() :: [atom()]
  defdelegate known_codes(), to: Selecto.Error.Codes, as: :all

  @doc "Normalize a code without creating atoms. Unknown external codes stay strings."
  @spec normalize_code(term()) :: atom() | String.t()
  defdelegate normalize_code(code), to: Selecto.Error.Codes, as: :normalize

  @doc "Build a typed error without changing its wire family or details."
  @spec new(atom(), String.t(), keyword()) :: t()
  def new(type, message, opts \\ []) do
    normalize(%__MODULE__{
      type: type,
      message: message,
      code: Keyword.get(opts, :code),
      field: Keyword.get(opts, :field),
      details: Keyword.get(opts, :details, %{})
    })
  end

  @doc "Normalize an internal or adapter refusal to the single public error identity."
  @spec normalize(term()) :: t()
  def normalize(%__MODULE__{type: type, details: %{sqlstate: sqlstate}} = error)
      when type in [:candidate_state_load_failed, :record_state_load_failed, :query_error] and
             sqlstate in ["40001", "40P01"] do
    category = if sqlstate == "40P01", do: "deadlock_detected", else: "serialization_failure"

    %{
      error
      | code: category,
        message: "Transaction aborted",
        details: Map.merge(error.details, %{category: category, retryable: true})
    }
  end

  def normalize(%__MODULE__{} = error) do
    details = if is_map(error.details), do: error.details, else: %{}
    code = error.code || Map.get(details, :code) || Map.get(details, "code") || error.type

    %{
      error
      | code: normalize_code(code),
        message: safe_message(error.message),
        details: details
    }
  end

  def normalize(%{__struct__: module, type: type, message: message} = error)
      when module in [SelectoUpdato.Error, Selecto.Write.Error] do
    normalize(%__MODULE__{
      type: type,
      message: message,
      field: Map.get(error, :field),
      details: Map.get(error, :details, %{})
    })
  end

  def normalize({type, message, details})
      when is_atom(type) and is_binary(message) and is_map(details),
      do: normalize(%__MODULE__{type: type, message: message, details: details})

  def normalize(%{code: code} = error), do: normalize_external(error, code)
  def normalize(%{"code" => code} = error), do: normalize_external(error, code)

  def normalize(reason), do: reason |> from_reason() |> normalize()

  defp normalize_external(error, code) do
    normalize(%__MODULE__{
      code: code,
      type: external_type(Map.get(error, :type) || Map.get(error, "type")),
      message: "Adapter refused the operation",
      details: safe_details(Map.get(error, :details) || Map.get(error, "details", %{}))
    })
  end

  @doc """
  Serialize the established write-error envelope without changing wire fields.

  Native callers pattern-match `code`; the canonical wire boundary retains its
  established `type` and detail-code precedence.
  """
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = error) do
    errors =
      case error do
        %{type: :validation, details: %{errors: errors}} when is_map(errors) -> errors
        _ -> %{}
      end

    %{type: error.type, message: error.message, errors: errors, details: error.details}
    |> Map.reject(fn {_key, value} -> value == nil or value == %{} end)
  end

  @doc false
  def public_result({:error, reason}), do: {:error, normalize(reason)}
  def public_result(result), do: result

  @doc false
  def public_result(engine, result) do
    result = public_result(result)
    Selecto.Transaction.observe(engine, result)
    result
  end

  # Bound only untrusted external diagnostics, independently from their code.
  # Already admitted engine errors keep their established wire payloads.
  @private_keys ~w(password passwd secret credentials connection connection_input query sql params exception postgres mysql mssql statement)a
  @private_key_strings Enum.map(@private_keys, &Atom.to_string/1)
  defp safe_message(message) when is_binary(message), do: message
  defp safe_message(_message), do: "Operation refused"

  defp external_type(type) when is_atom(type) and not is_nil(type), do: type
  defp external_type(_type), do: :query_error

  defp safe_details(details) when is_map(details),
    do: Map.merge(safe_value(details, 0), Map.take(details, [:code, "code"]))

  defp safe_details(_details), do: %{}
  defp safe_value(_value, depth) when depth > 12, do: :redacted
  defp safe_value(%{__struct__: _module}, _depth), do: :redacted

  defp safe_value(value, depth) when is_map(value) do
    value
    |> Enum.reject(fn {key, _value} ->
      key in @private_keys or key in @private_key_strings
    end)
    |> Enum.take(128)
    |> Map.new(fn {key, item} -> {key, safe_value(item, depth + 1)} end)
  end

  defp safe_value(value, depth) when is_list(value),
    do: value |> Enum.take(128) |> Enum.map(&safe_value(&1, depth + 1))

  defp safe_value(value, depth) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&safe_value(&1, depth + 1)) |> List.to_tuple()

  defp safe_value(value, _depth) when is_binary(value), do: String.slice(value, 0, 4096)
  defp safe_value(value, _depth) when is_atom(value) or is_number(value), do: value
  defp safe_value(_value, _depth), do: :redacted

  # Driver exceptions carry the server's message and fields such as the query,
  # statement or connection id; DBConnection's own exceptions can quote bound
  # parameters. Either kind can carry SQL text, parameters and server detail.
  @driver_exception_fields [:connection_id, :query, :statement, :postgres, :mysql, :mssql]
  @dbconnection_exceptions [
    DBConnection.ConnectionError,
    DBConnection.EncodeError,
    DBConnection.TransactionError
  ]

  @driver_error_types [:query_error, :connection_error, :timeout_error]

  @sqlstate_categories %{
    "23505" => :unique_violation,
    "23503" => :foreign_key_violation,
    "23502" => :not_null_violation,
    "23514" => :check_violation,
    "57014" => :query_canceled,
    "40001" => :serialization_failure,
    "40P01" => :deadlock_detected
  }

  # Adapter categories without a portable SQLSTATE: a value that does not fit
  # its column, a lock wait that timed out, a session whose settings the
  # adapter refuses, and a stored temporal value outside years 1-9999
  # (MySQL family).
  @driver_categories [
    :database_error,
    :data_violation,
    :lock_timeout,
    :invalid_session,
    :fulltext_index_missing,
    :datetime_field_overflow | Map.values(@sqlstate_categories)
  ]
  @recoverable_categories [:unique_violation, :foreign_key_violation, :not_null_violation]

  @type t :: %__MODULE__{
          code: atom() | String.t(),
          type: error_type(),
          field: atom() | String.t() | nil,
          message: String.t(),
          details: map() | nil,
          query: String.t() | nil,
          params: [term()] | nil
        }

  @type error_type :: atom()

  @doc """
  Creates a connection error.
  """
  @spec connection_error(String.t(), map()) :: t()
  def connection_error(message, details \\ %{}) do
    new(:connection_error, message, details: details)
  end

  @doc """
  Creates a query execution error with SQL context.
  """
  @spec query_error(String.t(), String.t() | nil, [term()], map()) :: t()
  def query_error(message, query \\ nil, params \\ [], details \\ %{}) do
    %{new(:query_error, message, details: details) | query: query, params: params}
  end

  @doc """
  Creates a validation error.
  """
  @spec validation_error(String.t(), map()) :: t()
  def validation_error(message, details \\ %{}) do
    new(:validation_error, message, details: details)
  end

  @doc """
  Creates a configuration error.
  """
  @spec configuration_error(String.t(), map()) :: t()
  def configuration_error(message, details \\ %{}) do
    new(:configuration_error, message, details: details)
  end

  @doc """
  Creates a no results error for execute_one/2.
  """
  @spec no_results_error(String.t()) :: t()
  def no_results_error(message \\ "Query returned no results") do
    new(:no_results, message)
  end

  @doc """
  Creates a multiple results error for execute_one/2.
  """
  @spec multiple_results_error(String.t()) :: t()
  def multiple_results_error(message \\ "Query returned multiple results when one expected") do
    new(:multiple_results, message)
  end

  @doc """
  Creates a timeout error.
  """
  @spec timeout_error(String.t(), map()) :: t()
  def timeout_error(message, details \\ %{}) do
    new(:timeout_error, message, details: details)
  end

  @doc """
  Creates the error of a write whose `COMMIT` got no definite answer.

  Its code and type are `:transaction_outcome_unknown` and its details are
  `%{transaction_state: :unknown}`. See `Selecto.Write.Error.transaction_outcome_unknown/0`.
  """
  @spec transaction_outcome_unknown() :: t()
  def transaction_outcome_unknown,
    do: normalize(Selecto.Write.Error.transaction_outcome_unknown())

  @doc """
  Creates a query generation error.
  """
  @spec query_generation_error(String.t(), map()) :: t()
  def query_generation_error(message, details \\ %{}) do
    new(:query_error, message, details: details)
  end

  @doc """
  Creates a field resolution error with context.
  """
  @spec field_resolution_error(String.t(), term(), map()) :: t()
  def field_resolution_error(message, field_ref, context \\ %{}) do
    new(:field_resolution_error, message,
      details: Map.merge(context, %{field_reference: field_ref})
    )
  end

  @doc """
  Creates a transformation error for output format processing.
  """
  @spec transformation_error(String.t(), map()) :: t()
  def transformation_error(message, details \\ %{}) do
    new(:transformation_error, message, details: details)
  end

  @doc """
  Converts various error types to standardized Selecto.Error.

  Driver exceptions and raw driver reasons become `from_driver/2` errors, and
  connection handles, connection options and exit reasons are not kept, so the
  result never carries SQL, parameters, server detail or credentials.
  """
  @spec from_reason(term()) :: t()
  def from_reason(%__MODULE__{} = error), do: normalize(error)

  def from_reason({:invalid_connection, _connection}) do
    connection_error("Invalid adapter connection", %{reason: :invalid_connection})
  end

  def from_reason({:invalid_connection_options, reason}) do
    connection_error("Invalid adapter connection options", %{
      reason: if(is_atom(reason), do: reason, else: :invalid_connection_options)
    })
  end

  def from_reason({:exit, reason}) do
    connection_error("Database connection failed", exit_details(reason))
  end

  def from_reason(%Selecto.Builder.ScopeRefusal{error: %__MODULE__{} = error, reason: reason}),
    do: normalize(%{error | details: Map.put_new(error.details || %{}, :reason, reason)})

  def from_reason(%Selecto.Builder.ScopeRefusal{message: message, reason: reason}) do
    new(:query_enforcement, message, details: %{code: :query_rule_not_evaluable, reason: reason})
  end

  def from_reason(%{__exception__: true} = exception) do
    if driver_exception?(exception),
      do: from_driver(exception),
      else: query_error("Operation failed", nil, [], %{reason: reason_kind(exception)})
  end

  def from_reason(:no_results) do
    no_results_error()
  end

  def from_reason(:multiple_results) do
    multiple_results_error()
  end

  def from_reason(reason) when is_binary(reason) do
    query_error(reason)
  end

  def from_reason(reason) when is_atom(reason) do
    query_error("Execution failed", nil, [], %{reason: reason})
  end

  def from_reason(reason), do: from_driver(reason)

  @doc false
  # The error a non-stream entry point returns for an adapter failure
  # (Selecto.Executor normalizes it the same way), for an adapter to raise as
  # Selecto.Error while a stream is enumerated, where no
  # {:error, _} can be returned. `reason` is the raw failure, as the adapter's
  # non-stream path would return it, or {:adapter_raised, exception} for one
  # the non-stream path raises.
  def stream_failure(adapter, {:adapter_raised, exception}),
    do: adapter_raised(adapter, exception)

  def stream_failure(adapter, reason),
    do: from_driver(reason, Selecto.AdapterSupport.normalize_error(adapter, reason))

  @doc false
  # What an execute entry point returns when the adapter raised: the
  # exception's kind, never its message or fields (they can quote values).
  def adapter_raised(adapter, exception) do
    connection_error("Adapter execution failed", %{
      adapter: adapter,
      reason: reason_kind(exception)
    })
  end

  @doc false
  def raise_stream_failure!(adapter, reason),
    do: raise(normalize(stream_failure(adapter, reason)))

  @doc """
  Builds the caller-facing error for a failure the database or its driver
  reported. `reason` is the raw driver reason and `normalized` the adapter's
  `normalize_error/1` result, when there is one.

  Driver messages and fields can carry SQL text, bound parameters, server
  detail such as `Key (email)=(x) already exists.`, and table, column and
  constraint names, so none of them is kept. The error keeps its type, a
  fixed message, and `details` with a safe `category`, the driver's
  `sqlstate` when it reports one, `recoverable?`, and the `reason` kind (an
  atom or the driver exception's module name). An adapter error of any other
  type than `:query_error`, `:connection_error` or `:timeout_error` is the
  adapter's own and is returned unchanged.
  """
  @spec from_driver(term(), t() | nil) :: t()
  def from_driver(reason, normalized \\ nil)

  def from_driver(_reason, %__MODULE__{type: type} = normalized)
      when type not in @driver_error_types,
      do: normalize(normalized)

  def from_driver(reason, normalized) do
    sqlstate = sqlstate(reason, normalized)
    type = driver_error_type(reason, normalized)
    category = driver_category(normalized, sqlstate)

    details =
      %{
        category: category,
        reason: reason_kind(reason),
        recoverable?: category in @recoverable_categories
      }
      |> then(fn details ->
        if sqlstate, do: Map.put(details, :sqlstate, sqlstate), else: details
      end)
      |> Map.merge(server_code(normalized))

    error = new(type, driver_message(type, category), details: details)
    code = specific_adapter_code(normalized) || adapter_code(reason) || adapter_code(normalized)
    if code, do: %{error | code: normalize_code(code)}, else: error
  end

  defp specific_adapter_code(%__MODULE__{code: code, type: type}) when code == type, do: nil
  defp specific_adapter_code(normalized), do: adapter_code(normalized)

  defp adapter_code(%{code: code}) when is_binary(code) or (is_atom(code) and not is_nil(code)),
    do: code

  defp adapter_code(%{"code" => code})
       when is_binary(code) or (is_atom(code) and not is_nil(code)),
       do: code

  defp adapter_code(%{details: %{code: code}}) when is_binary(code) or is_atom(code), do: code

  defp adapter_code(%{"details" => %{"code" => code}}) when is_binary(code) or is_atom(code),
    do: code

  defp adapter_code(_error), do: nil

  # The numeric code a server reported (MySQL family, which has no useful
  # SQLSTATE for most errors), so a cancellation or a timeout stays itself.
  defp server_code(%__MODULE__{details: %{code: code}}) when is_integer(code), do: %{code: code}
  defp server_code(_normalized), do: %{}

  @doc false
  # A safe summary of a raw failure reason: an atom, a tagged tuple's tag, or
  # an exception's module name.
  @spec reason_kind(term()) :: atom() | String.t()
  def reason_kind(%__MODULE__{type: type}), do: type
  def reason_kind(%{__struct__: module}) when is_atom(module), do: inspect(module)
  def reason_kind({kind, _details}) when is_atom(kind), do: kind
  def reason_kind({kind, _left, _right}) when is_atom(kind), do: kind
  def reason_kind(reason) when is_atom(reason), do: reason
  def reason_kind(_reason), do: :adapter_rejected

  @doc false
  # Exit reasons can hold call arguments such as SQL and parameters; only an
  # atom reason or a tagged reason's tag is kept.
  @spec exit_details(term()) :: map()
  def exit_details(reason) when is_atom(reason), do: %{exit_reason: reason}
  def exit_details({kind, _details}) when is_atom(kind), do: %{exit_reason: kind}
  def exit_details(_reason), do: %{}

  defp driver_exception?(%{__struct__: module} = exception),
    do:
      module in @dbconnection_exceptions or
        Enum.any?(@driver_exception_fields, &Map.has_key?(exception, &1))

  defp driver_error_type(_reason, %__MODULE__{type: type}), do: type
  defp driver_error_type(%DBConnection.ConnectionError{}, _normalized), do: :connection_error
  defp driver_error_type(_reason, _normalized), do: :query_error

  defp driver_category(%__MODULE__{details: %{category: :database_error}}, sqlstate),
    do: Map.get(@sqlstate_categories, sqlstate, :database_error)

  defp driver_category(%__MODULE__{details: %{category: category}}, _sqlstate)
       when category in @driver_categories,
       do: category

  defp driver_category(_normalized, sqlstate),
    do: Map.get(@sqlstate_categories, sqlstate, :database_error)

  # The SQLSTATE an adapter reports in `details.sqlstate`, or one a driver
  # error map carries as `sqlstate` or `pg_code`.
  defp sqlstate(reason, normalized) do
    normalized_details =
      case normalized do
        %__MODULE__{details: details} when is_map(details) -> [details]
        _ -> []
      end

    driver_fields = if is_map(reason), do: Enum.filter(Map.values(reason), &is_map/1), else: []

    (normalized_details ++ driver_fields)
    |> Enum.flat_map(&[Map.get(&1, :sqlstate), Map.get(&1, :pg_code)])
    |> Enum.find(&(is_binary(&1) and &1 =~ ~r/\A[0-9A-Z]{5}\z/))
  end

  defp driver_message(:connection_error, _category), do: "Database connection failed"
  defp driver_message(:timeout_error, _category), do: "Query timed out"
  defp driver_message(_type, :unique_violation), do: "Query violates a unique constraint"

  defp driver_message(_type, :foreign_key_violation),
    do: "Query violates a foreign key constraint"

  defp driver_message(_type, :not_null_violation), do: "Query violates a not-null constraint"
  defp driver_message(_type, :check_violation), do: "Query violates a check constraint"
  defp driver_message(_type, :query_canceled), do: "Query was canceled by the database"
  defp driver_message(_type, _category), do: "Query execution failed"

  @doc """
  Deprecated alias for `normalize/1`. `Selecto.Error` already is an exception;
  raise the error directly when it has already been normalized.
  """
  @deprecated "Use normalize/1, or raise an already-normalized Selecto.Error directly"
  @spec to_exception(t()) :: Exception.t()
  def to_exception(%__MODULE__{} = error), do: normalize(error)

  @doc """
  Creates a user-friendly error message for display.
  """
  @spec to_display_message(t()) :: String.t()
  def to_display_message(%__MODULE__{type: :connection_error, message: message}) do
    "Database connection failed: #{message}"
  end

  def to_display_message(%__MODULE__{type: :query_error, message: message}) do
    "Query execution failed: #{message}"
  end

  def to_display_message(%__MODULE__{type: :validation_error, message: message}) do
    "Validation error: #{message}"
  end

  def to_display_message(%__MODULE__{type: :configuration_error, message: message}) do
    "Configuration error: #{message}"
  end

  def to_display_message(%__MODULE__{type: :no_results}) do
    "No results found"
  end

  def to_display_message(%__MODULE__{type: :multiple_results}) do
    "Expected one result, but got multiple"
  end

  def to_display_message(%__MODULE__{type: :timeout_error, message: message}) do
    "Query timeout: #{message}"
  end

  def to_display_message(%__MODULE__{type: :field_resolution_error, message: message}) do
    "Field resolution error: #{message}"
  end

  def to_display_message(%__MODULE__{type: :transformation_error, message: message}) do
    "Output format transformation error: #{message}"
  end

  def to_display_message(%__MODULE__{message: message}) do
    message
  end
end
