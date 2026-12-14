defmodule Selecto.Output.TypeCoercion do
  @moduledoc """
  Database-neutral coercion of raw values into canonical Elixir types.

  Native database type identities must first cross the configured adapter's
  `normalize_type/1` boundary. Without an adapter, this module recognizes only
  portable semantic types and standard SQL type names.

  ## Non-finite numbers and the scientific profile

  PostgreSQL `float8`/`float4` and `numeric` columns can hold `NaN`,
  `Infinity` and `-Infinity` (text forms `"NaN"`, `"Infinity"`,
  `"-Infinity"`; Postgrex decodes floats as `:NaN`, `:inf` and `:"-inf"`).
  Elixir floats cannot represent them, so:

  * By default (`numeric_profile: :exact`) a non-finite value is a coercion
    error: `:safe` returns the raw value unchanged, `:strict` raises
    `ArgumentError`. A non-finite value never becomes a `Decimal` NaN or
    infinity that would fail later in exact arithmetic.
  * Under the opt-in scientific profile (`numeric_profile: :scientific`) they
    are values: a `:float` column yields `:NaN`, `:inf` or `:"-inf"` (the
    representation Postgrex encodes back as a float parameter), and a
    `:decimal` column yields `Decimal` NaN / infinity.

  Text forms are matched case-insensitively and accept `nan`, `inf`,
  `infinity`, `+inf`, `+infinity`, `-inf` and `-infinity`.
  """

  @numeric_profiles [:exact, :scientific]

  # Portable semantic and standard SQL names only. Native aliases belong to
  # the adapter that owns them.
  @type_mappings %{
    # Integer types
    "integer" => :integer,
    "bigint" => :integer,
    "smallint" => :integer,

    # Numeric types
    "decimal" => :decimal,
    "numeric" => :decimal,
    "real" => :float,
    "double precision" => :float,

    # String types
    "varchar" => :string,
    "text" => :string,
    "char" => :string,

    # Boolean
    "boolean" => :boolean,

    # Date/Time types
    "date" => :date,
    "time" => :time,
    "time without time zone" => :time,
    "time with time zone" => :time_with_timezone,
    "timestamp" => :naive_datetime,
    "timestamp without time zone" => :naive_datetime,
    "timestamp with time zone" => :utc_datetime,
    "interval" => :interval,

    # JSON types
    "json" => :map,

    # Array types
    "array" => :list,

    # UUID
    "uuid" => :uuid,

    # Portable spatial families
    "geometry" => :geometry,
    "geometry(" => :geometry,
    "geography" => :geography,
    "geography(" => :geography,

    # Portable binary value
    "binary" => :binary
  }

  @doc """
  Coerce a database value to its appropriate Elixir type.

  ## Parameters

  - `value` - The raw database value
  - `column_type` - A canonical or standard SQL type (optional)
  - `strategy` - Coercion strategy (:strict, :safe, :ignore, :custom)
  - `custom_coercions` - Map of custom coercion functions

  ## Coercion Strategies

  - `:strict` - Raise on coercion errors
  - `:safe` - Return original value on coercion errors
  - `:ignore` - Skip coercion, return raw values
  - `:custom` - Use custom coercion functions

  ## Options

  - `:numeric_profile` - `:exact` (default) or `:scientific`; see the module
    documentation on non-finite numbers.
  """
  @spec coerce_value(term(), term(), atom(), map(), module() | nil, keyword()) :: term()
  def coerce_value(
        value,
        column_type \\ nil,
        strategy \\ :safe,
        custom_coercions \\ %{},
        adapter \\ nil,
        opts \\ []
      )

  # Handle NULL values
  def coerce_value(nil, _column_type, _strategy, _custom_coercions, _adapter, _opts), do: nil

  # Skip coercion if strategy is :ignore
  def coerce_value(value, _column_type, :ignore, _custom_coercions, _adapter, _opts), do: value

  # Use custom coercion if available
  def coerce_value(value, column_type, :custom, custom_coercions, adapter, opts)
      when is_map(custom_coercions) do
    case Map.get(custom_coercions, column_type) do
      nil ->
        coerce_value(value, column_type, :safe, %{}, adapter, opts)

      coercion_func when is_function(coercion_func, 1) ->
        apply_coercion_safely(coercion_func, value, :safe)

      coercion_func when is_function(coercion_func, 2) ->
        apply_coercion_safely(fn v -> coercion_func.(v, column_type) end, value, :safe)
    end
  end

  # Main coercion logic
  def coerce_value(value, column_type, strategy, _custom_coercions, adapter, opts)
      when column_type != nil do
    target_type = resolve_target_type(column_type, adapter)

    case numeric_profile!(opts) do
      :scientific when target_type in [:float, :decimal] ->
        coerce_scientific(value, target_type, strategy)

      _exact ->
        do_coerce_value(value, target_type, strategy)
    end
  end

  # Fallback to safe auto-detection if no column type provided
  def coerce_value(value, nil, strategy, _custom_coercions, _adapter, opts) do
    _ = numeric_profile!(opts)
    auto_detect_and_coerce(value, strategy)
  end

  @doc """
  Classify a value as a non-finite number: `:nan`, `:infinity`,
  `:neg_infinity`, or `nil` when it is not one.

  Recognizes the PostgreSQL text forms (case-insensitively, with `inf`
  abbreviations and an optional `+`), Postgrex's float atoms (`:NaN`, `:inf`,
  `:"-inf"`) and `Decimal` NaN / infinities.
  """
  @spec nonfinite(term()) :: :nan | :infinity | :neg_infinity | nil
  def nonfinite(value) when is_binary(value) and byte_size(value) <= 16 do
    case value |> String.trim() |> String.downcase() do
      "nan" -> :nan
      v when v in ["infinity", "+infinity", "inf", "+inf"] -> :infinity
      v when v in ["-infinity", "-inf"] -> :neg_infinity
      _ -> nil
    end
  end

  def nonfinite(:NaN), do: :nan
  def nonfinite(:inf), do: :infinity
  def nonfinite(:"-inf"), do: :neg_infinity
  def nonfinite(%Decimal{coef: :NaN}), do: :nan
  def nonfinite(%Decimal{coef: :inf, sign: -1}), do: :neg_infinity
  def nonfinite(%Decimal{coef: :inf}), do: :infinity
  def nonfinite(_value), do: nil

  defp numeric_profile!(opts) when is_list(opts) do
    case Keyword.get(opts, :numeric_profile, :exact) do
      profile when profile in @numeric_profiles ->
        profile

      other ->
        raise ArgumentError,
              "invalid :numeric_profile #{inspect(other)}; expected one of #{inspect(@numeric_profiles)}"
    end
  end

  defp numeric_profile!(opts),
    do: raise(ArgumentError, "coercion options must be a keyword list, got: #{inspect(opts)}")

  # Scientific profile: non-finite values are values.
  defp coerce_scientific(value, target_type, strategy) do
    case {nonfinite(value), target_type} do
      {nil, _} -> do_coerce_value(value, target_type, strategy)
      {:nan, :float} -> :NaN
      {:infinity, :float} -> :inf
      {:neg_infinity, :float} -> :"-inf"
      {:nan, :decimal} -> %Decimal{sign: 1, coef: :NaN, exp: 0}
      {:infinity, :decimal} -> %Decimal{sign: 1, coef: :inf, exp: 0}
      {:neg_infinity, :decimal} -> %Decimal{sign: -1, coef: :inf, exp: 0}
    end
  end

  # Private coercion functions

  # Unknown type, return as-is
  defp do_coerce_value(value, nil, _strategy), do: value

  defp do_coerce_value(value, :integer, strategy) do
    case value do
      val when is_integer(val) ->
        val

      val when is_binary(val) ->
        case Integer.parse(val) do
          {int, ""} -> int
          _ -> handle_coercion_error(value, :integer, strategy)
        end

      val when is_float(val) ->
        if val == Float.round(val),
          do: round(val),
          else: handle_coercion_error(value, :integer, strategy)

      _ ->
        handle_coercion_error(value, :integer, strategy)
    end
  end

  defp do_coerce_value(value, :float, strategy) do
    case value do
      val when is_float(val) ->
        val

      val when is_integer(val) ->
        val * 1.0

      val when is_binary(val) ->
        case Float.parse(val) do
          {float, ""} -> float
          _ -> handle_coercion_error(value, :float, strategy)
        end

      %Decimal{} = val ->
        if nonfinite(val) do
          handle_coercion_error(value, :float, strategy)
        else
          try do
            Decimal.to_float(val)
          rescue
            _ -> handle_coercion_error(value, :float, strategy)
          end
        end

      _ ->
        handle_coercion_error(value, :float, strategy)
    end
  end

  # Exact profile: a non-finite value is no exact decimal. It is refused before
  # Decimal.new/2, which would otherwise return a NaN or infinite Decimal.
  defp do_coerce_value(value, :decimal, strategy)
       when is_binary(value) or is_atom(value) or is_struct(value, Decimal) do
    if nonfinite(value),
      do: handle_coercion_error(value, :decimal, strategy),
      else: do_coerce_decimal(value, strategy)
  end

  defp do_coerce_value(value, :decimal, strategy), do: do_coerce_decimal(value, strategy)

  defp do_coerce_value(value, :boolean, strategy) do
    case value do
      val when is_boolean(val) ->
        val

      val when is_binary(val) ->
        case String.downcase(val) do
          v when v in ["true", "t", "yes", "y", "1", "on"] -> true
          v when v in ["false", "f", "no", "n", "0", "off"] -> false
          _ -> handle_coercion_error(value, :boolean, strategy)
        end

      1 ->
        true

      0 ->
        false

      _ ->
        handle_coercion_error(value, :boolean, strategy)
    end
  end

  defp do_coerce_value(value, :string, _strategy) do
    to_string(value)
  end

  defp do_coerce_value(value, :date, strategy) do
    case value do
      %Date{} = val ->
        val

      val when is_binary(val) ->
        case Date.from_iso8601(val) do
          {:ok, date} -> date
          _ -> handle_coercion_error(value, :date, strategy)
        end

      _ ->
        handle_coercion_error(value, :date, strategy)
    end
  end

  defp do_coerce_value(value, :time, strategy) do
    case value do
      %Time{} = val ->
        val

      val when is_binary(val) ->
        case Time.from_iso8601(val) do
          {:ok, time} -> time
          _ -> handle_coercion_error(value, :time, strategy)
        end

      _ ->
        handle_coercion_error(value, :time, strategy)
    end
  end

  defp do_coerce_value(value, :naive_datetime, strategy) do
    case value do
      %NaiveDateTime{} = val ->
        val

      val when is_binary(val) ->
        case NaiveDateTime.from_iso8601(val) do
          {:ok, ndt} -> ndt
          _ -> handle_coercion_error(value, :naive_datetime, strategy)
        end

      _ ->
        handle_coercion_error(value, :naive_datetime, strategy)
    end
  end

  defp do_coerce_value(value, :utc_datetime, strategy) do
    case value do
      %DateTime{} = val ->
        val

      val when is_binary(val) ->
        case DateTime.from_iso8601(val) do
          {:ok, dt, _offset} -> dt
          _ -> handle_coercion_error(value, :utc_datetime, strategy)
        end

      _ ->
        handle_coercion_error(value, :utc_datetime, strategy)
    end
  end

  defp do_coerce_value(value, :map, strategy) do
    case value do
      val when is_map(val) ->
        val

      val when is_binary(val) ->
        case Jason.decode(val) do
          {:ok, decoded} -> decoded
          _ -> handle_coercion_error(value, :map, strategy)
        end

      _ ->
        handle_coercion_error(value, :map, strategy)
    end
  end

  defp do_coerce_value(value, :list, strategy) do
    case value do
      val when is_list(val) ->
        val

      val when is_binary(val) ->
        # Try to parse as JSON array
        case Jason.decode(val) do
          {:ok, decoded} when is_list(decoded) -> decoded
          _ -> handle_coercion_error(value, :list, strategy)
        end

      _ ->
        handle_coercion_error(value, :list, strategy)
    end
  end

  defp do_coerce_value(value, {:array, _element_type}, strategy) do
    # For now, treat arrays as regular lists
    do_coerce_value(value, :list, strategy)
  end

  defp do_coerce_value(value, :uuid, strategy) do
    case value do
      val when is_binary(val) ->
        # Basic UUID format validation
        if Regex.match?(~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i, val) do
          val
        else
          handle_coercion_error(value, :uuid, strategy)
        end

      _ ->
        handle_coercion_error(value, :uuid, strategy)
    end
  end

  defp do_coerce_value(value, :binary, _strategy) do
    # Keep binary data as-is
    value
  end

  defp do_coerce_value(value, :geometry, strategy) do
    coerce_geojson_like(value, strategy)
  end

  defp do_coerce_value(value, :geography, strategy) do
    coerce_geojson_like(value, strategy)
  end

  defp do_coerce_value(value, _unknown_type, _strategy) do
    # For unknown types, return the value as-is
    value
  end

  defp do_coerce_decimal(value, strategy) do
    case Code.ensure_loaded(Decimal) do
      {:module, Decimal} ->
        try do
          case value do
            # A database text value carries every digit it has, so only
            # Decimal's exponent limit (the amplification guard) applies.
            val when is_binary(val) -> Decimal.new(val, max_digits: :infinity)
            val when is_integer(val) -> Decimal.new(val)
            val when is_float(val) -> Decimal.from_float(val)
            %Decimal{} = val -> val
            _ -> handle_coercion_error(value, :decimal, strategy)
          end
        rescue
          _ -> handle_coercion_error(value, :decimal, strategy)
        end

      {:error, _} ->
        # Decimal not available, keep as string
        to_string(value)
    end
  end

  # Auto-detection for values without column type information
  defp auto_detect_and_coerce(value, strategy) when is_binary(value) do
    cond do
      # Integer detection
      Regex.match?(~r/^-?\d+$/, value) ->
        case Integer.parse(value) do
          {int, ""} -> int
          _ -> value
        end

      # Float detection
      Regex.match?(~r/^-?\d+\.\d+$/, value) ->
        case Float.parse(value) do
          {float, ""} -> float
          _ -> value
        end

      # Boolean detection
      String.downcase(value) in ["true", "false", "t", "f", "yes", "no", "y", "n", "1", "0"] ->
        do_coerce_value(value, :boolean, strategy)

      # Date detection (YYYY-MM-DD)
      Regex.match?(~r/^\d{4}-\d{2}-\d{2}$/, value) ->
        do_coerce_value(value, :date, strategy)

      # DateTime detection (ISO 8601-ish)
      Regex.match?(~r/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/, value) ->
        do_coerce_value(value, :utc_datetime, strategy)

      # UUID detection
      Regex.match?(~r/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i, value) ->
        # Keep as string UUID
        value

      # JSON object detection
      String.starts_with?(value, "{") and String.ends_with?(value, "}") ->
        do_coerce_value(value, :map, strategy)

      # JSON array detection
      String.starts_with?(value, "[") and String.ends_with?(value, "]") ->
        do_coerce_value(value, :list, strategy)

      # Default: keep as string
      true ->
        value
    end
  end

  defp auto_detect_and_coerce(value, _strategy), do: value

  # Error handling based on strategy
  defp handle_coercion_error(value, target_type, :strict) do
    raise ArgumentError, "Cannot coerce #{inspect(value)} to #{target_type}"
  end

  defp handle_coercion_error(value, _target_type, :safe), do: value

  # The structs transformer's `:lenient` and `:preserve` strategies keep the
  # raw value as `:safe` does, rather than failing on an unmatched strategy.
  defp handle_coercion_error(value, _target_type, strategy)
       when strategy in [:lenient, :preserve],
       do: value

  defp apply_coercion_safely(coercion_func, value, fallback_strategy) do
    coercion_func.(value)
  rescue
    _ -> handle_coercion_error(value, :custom, fallback_strategy)
  end

  @doc """
  Get the canonical coercion target for a portable or adapter-native type.
  """
  def get_elixir_type(type, adapter \\ nil) do
    resolve_target_type(type, adapter) || :unknown
  end

  @doc """
  Get all portable type mappings recognized without an adapter.
  """
  def supported_types() do
    @type_mappings
  end

  @doc """
  Batch coerce a list of values with their corresponding column types.

  This is more efficient than coercing values one by one when you have
  column type information for all values.
  """
  def batch_coerce(
        values,
        column_types,
        strategy \\ :safe,
        custom_coercions \\ %{},
        adapter \\ nil,
        opts \\ []
      ) do
    values
    |> Enum.zip(column_types)
    |> Enum.map(fn {value, col_type} ->
      coerce_value(value, col_type, strategy, custom_coercions, adapter, opts)
    end)
  end

  defp resolve_target_type(column_type, adapter) do
    adapter
    |> Selecto.AdapterSupport.normalize_type(column_type)
    |> resolve_canonical_type()
  end

  defp resolve_canonical_type(column_type) when is_binary(column_type) do
    normalized = column_type |> String.trim() |> String.downcase()

    cond do
      String.starts_with?(normalized, "geometry(") -> :geometry
      String.starts_with?(normalized, "geography(") -> :geography
      true -> Map.get(@type_mappings, normalized)
    end
  end

  defp resolve_canonical_type({:array, inner}), do: {:array, resolve_canonical_type(inner)}
  defp resolve_canonical_type({:list, inner}), do: {:array, resolve_canonical_type(inner)}

  defp resolve_canonical_type(type)
       when type in [
              :integer,
              :float,
              :decimal,
              :boolean,
              :string,
              :date,
              :time,
              :time_with_timezone,
              :naive_datetime,
              :utc_datetime,
              :interval,
              :map,
              :list,
              :uuid,
              :binary,
              :geometry,
              :geography
            ],
       do: type

  defp resolve_canonical_type(:text), do: :string
  defp resolve_canonical_type(:json), do: :map
  defp resolve_canonical_type(:array), do: :list
  defp resolve_canonical_type(_type), do: nil

  defp coerce_geojson_like(value, strategy) do
    case value do
      map when is_map(map) ->
        map

      binary when is_binary(binary) ->
        case Jason.decode(binary) do
          {:ok, decoded} when is_map(decoded) -> decoded
          _ -> handle_coercion_error(value, :geometry, strategy)
        end

      _ ->
        handle_coercion_error(value, :geometry, strategy)
    end
  end
end
