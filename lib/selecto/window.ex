defmodule Selecto.Window do
  @moduledoc """
  Window functions provide portable analytical query intent with adapter-aware rendering.

  Window functions allow you to perform calculations across a set of table rows
  that are related to the current row. Unlike aggregate functions, window functions
  do not group rows into a single output row — they retain individual row identity.

  ## Examples

      # Ranking functions
      selecto
      |> Selecto.window_function(:row_number, over: [partition_by: ["category"], order_by: ["sales_date"]])
      |> Selecto.window_function(:rank, over: [partition_by: ["region"], order_by: [{"total_sales", :desc}]])
      
      # Offset functions  
      selecto
      |> Selecto.window_function(:lag, ["sales_amount", 1], over: [partition_by: ["customer_id"], order_by: ["sales_date"]])
      |> Selecto.window_function(:lead, ["sales_amount"], over: [order_by: ["sales_date"]], as: "next_month_sales")
      
      # Aggregate window functions
      selecto  
      |> Selecto.window_function(:sum, ["sales_amount"], over: [partition_by: ["region"], order_by: ["sales_date"]])
      |> Selecto.window_function(:avg, ["sales_amount"], over: [order_by: ["sales_date"], frame: {:rows, :unbounded_preceding, :current_row}])

      # GROUPS frames and frame exclusion
      selecto
      |> Selecto.window_function(:sum, ["amount"],
        over: [order_by: ["day"], frame: {:groups, {:preceding, 1}, {:following, 1}, exclude: :current_row}])

      # Expression arguments, FILTER and null treatment
      selecto
      |> Selecto.window_function(:sum, [{:computed_value, ["multiply", ["field", "price"], ["field", "qty"]]}],
        over: [partition_by: ["region"]], filter: [{"status", "paid"}], as: "paid_revenue")
      |> Selecto.window_function(:last_value, ["reading"],
        over: [order_by: ["taken_at"]], nulls: :ignore, as: "last_reading")

      # Named windows and QUALIFY
      selecto
      |> Selecto.window(:by_region, partition_by: ["region"], order_by: [{"amount", :desc}])
      |> Selecto.window_function(:row_number, over: :by_region, as: "rn")
      |> Selecto.qualify([{"rn", {:<=, 3}}])

  ## Frames

  A frame is `{mode, start, end}` or `{mode, start, end, exclude: exclusion}`,
  where `mode` is `:rows`, `:range` or `:groups`; `exclusion` is
  `:current_row`, `:group`, `:ties` or `:no_others`. The exclusion may also be
  given as `over: [exclude: exclusion]`. `GROUPS` needs an `ORDER BY` (its
  own or its named window's); interval offsets are `RANGE` offsets only.

  ## Null treatment

  `nulls: :ignore` (or `:respect`) writes `IGNORE NULLS` / `RESPECT NULLS` for
  `lag`, `lead`, `first_value`, `last_value` and `nth_value`. PostgreSQL
  accepts it from version 19; DuckDB takes it inside the call's parentheses.

  ## QUALIFY

  `Selecto.qualify/2` filters on window results by their `as:` alias. DuckDB
  writes a native `QUALIFY`; other adapters wrap the query in a derived table
  filtered by the predicate, with its ordering and pagination applied
  outside. There, an `order_by` must name a selected column or a window alias.
  """

  alias Selecto.Builder.FunctionHeads
  alias Selecto.PathAliases.Names
  alias Selecto.Window.{Frame, Spec}

  @type direction ::
          :asc
          | :desc
          | :asc_nulls_first
          | :asc_nulls_last
          | :desc_nulls_first
          | :desc_nulls_last

  defmodule Spec do
    @moduledoc """
    Specification for a window function operation.
    """
    defstruct [
      # Unique identifier for the window function
      :id,
      # Window function type (:row_number, :rank, :sum, etc.)
      :function,
      # Arguments to the function (e.g., ["sales_amount"] for SUM)
      :arguments,
      # Fields to partition by
      :partition_by,
      # Fields and directions to order by
      :order_by,
      # Window frame specification
      :frame,
      # Output column alias
      :alias,
      # Named window this window refers to (`OVER w` / `OVER (w ...)`)
      :window,
      # Aggregate FILTER (WHERE ...) filters
      :filter,
      # :ignore | :respect | nil (IGNORE NULLS / RESPECT NULLS)
      :null_treatment,
      # Additional options
      :opts
    ]

    @type window_function ::
            :row_number
            | :rank
            | :dense_rank
            | :percent_rank
            | :ntile
            | :lag
            | :lead
            | :first_value
            | :last_value
            | :nth_value
            | :cume_dist
            | :sum
            | :avg
            | :count
            | :min
            | :max
            | :stddev
            | :variance
            | :stddev_samp
            | :stddev_pop
            | :var_samp
            | :var_pop
            | :corr
            | :covar_samp
            | :covar_pop
            | :regr_slope
            | :regr_intercept
            | :regr_r2
            | :regr_count

    @type t :: %__MODULE__{
            id: String.t(),
            function: window_function(),
            arguments: [String.t()] | nil,
            partition_by: [String.t()] | nil,
            order_by: [String.t() | {String.t(), Selecto.Window.direction()}] | nil,
            frame: Frame.t() | nil,
            alias: String.t() | nil,
            window: String.t() | nil,
            filter: term(),
            null_treatment: :ignore | :respect | nil,
            opts: keyword()
          }
  end

  defmodule Named do
    @moduledoc """
    A named window, written in the query's `WINDOW name AS (...)` clause.
    """
    defstruct [:name, :window, :partition_by, :order_by, :frame]

    @type t :: %__MODULE__{
            name: String.t(),
            window: String.t() | nil,
            partition_by: [term()] | nil,
            order_by: [{term(), Selecto.Window.direction()}] | nil,
            frame: Selecto.Window.Frame.t() | nil
          }
  end

  defmodule Frame do
    @moduledoc """
    Window frame specification (ROWS, RANGE or GROUPS), with an optional
    frame exclusion.

    Defines which rows within the partition are included in the window frame
    for the current row's calculation.
    """
    defstruct [
      # :rows or :range
      :type,
      # Frame start boundary
      :start,
      # Frame end boundary
      :end,
      # :current_row | :group | :ties | :no_others | nil
      :exclude
    ]

    @type frame_type :: :rows | :range | :groups
    @type exclusion :: :current_row | :group | :ties | :no_others
    @type boundary ::
            :unbounded_preceding
            | :current_row
            | :unbounded_following
            | {:preceding, integer()}
            | {:following, integer()}
            | {:interval, String.t()}

    @type t :: %__MODULE__{
            type: frame_type(),
            start: boundary(),
            end: boundary(),
            exclude: exclusion() | nil
          }
  end

  @doc """
  Add a window function to the Selecto query.

  ## Parameters

  - `selecto` - The Selecto struct
  - `function` - Window function type (atom)
  - `arguments` - Arguments for the function (optional for ranking functions).
    The field an aggregate, value or offset function reads must be a field of
    the query, as in `Selecto.select/2`, a number, or `"*"` for `:count`. Give
    a declared name as it is, without quotes, whatever its case or characters.
    SQL text is refused.
  - `options` - Window function options

  ## Options

  - `:over` - Window specification (required)
    - `:partition_by` - Fields to partition by
    - `:order_by` - Fields and directions to order by: `:asc`, `:desc`, or one of
      these with `_nulls_first` or `_nulls_last`
    - `:frame` - Window frame specification
  - `:as` - Output column alias

  ## Examples

      # Row number within each category, ordered by date
      selecto |> Selecto.window_function(:row_number, 
        over: [partition_by: ["category"], order_by: ["created_at"]])
        
      # Running total of sales by customer
      selecto |> Selecto.window_function(:sum, ["amount"], 
        over: [partition_by: ["customer_id"], order_by: ["date"]], 
        as: "running_total")
        
      # Previous month's sales for comparison
      selecto |> Selecto.window_function(:lag, ["amount", 1], 
        over: [partition_by: ["customer_id"], order_by: ["month"]], 
        as: "prev_month")
  """
  def add_window_function(selecto, function, arguments \\ [], options) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :window_function)

    window_spec =
      Names.specifications(selecto, build_window_spec(function, arguments, options))

    Selecto.QueryValidator.validate_window_spec!(selecto, window_spec)

    current_windows = Map.get(selecto.set, :window_functions, [])
    updated_windows = current_windows ++ [window_spec]

    put_in(selecto.set[:window_functions], updated_windows)
  end

  @null_treatment_functions [:lag, :lead, :first_value, :last_value, :nth_value]

  @aggregate_functions FunctionHeads.window_aggregates()
  @bivariate_functions FunctionHeads.window_bivariates()

  @exclusions [:current_row, :group, :ties, :no_others]

  @over_options [:partition_by, :order_by, :frame, :exclude, :window]

  @window_name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/

  @doc "Aggregate window functions, which accept `filter:`."
  def aggregate_functions, do: @aggregate_functions ++ @bivariate_functions

  @doc "Bivariate aggregate window functions (`fun(y, x) OVER ...`)."
  def bivariate_functions, do: @bivariate_functions

  @doc "Window functions that accept `nulls: :ignore | :respect`."
  def null_treatment_functions, do: @null_treatment_functions

  @doc false
  # The window function that a `{:window, {function, ...arguments}, options}`
  # expression calls. Its window is given as `over:`, or by the options of `over:`
  # themselves.
  @spec expression_spec(tuple(), keyword()) :: Spec.t()
  def expression_spec(call, options) when is_tuple(call) and tuple_size(call) > 0 do
    [function | arguments] = Tuple.to_list(call)
    {over, options} = Keyword.split(options, @over_options)

    options =
      cond do
        over == [] -> options
        Keyword.has_key?(options, :over) -> raise ArgumentError, "give a window once, in over:"
        true -> Keyword.put(options, :over, over)
      end

    build_window_spec(function, arguments, options)
  end

  # Build window function specification from parameters
  defp build_window_spec(function, arguments, options) do
    {window, over_options} = parse_over(Keyword.get(options, :over, []))
    order_by = normalize_order_by(Keyword.get(over_options, :order_by))
    partition_by = normalize_partition_by(Keyword.get(over_options, :partition_by))

    if window && partition_by,
      do:
        raise(
          ArgumentError,
          "a window that refers to named window #{inspect(window)} cannot set its own partition_by"
        )

    frame =
      over_options
      |> Keyword.get(:frame)
      |> parse_frame()
      |> put_exclusion(Keyword.get(over_options, :exclude))

    if frame && frame.type == :groups && is_nil(order_by) && is_nil(window),
      do: raise(ArgumentError, "a GROUPS frame requires an order_by")

    arguments = normalize_arguments(arguments)
    refuse_sql_text!(arguments)

    %Spec{
      id: generate_window_id(function, arguments || []),
      function: function,
      arguments: arguments,
      partition_by: partition_by,
      order_by: order_by,
      frame: frame,
      alias: Keyword.get(options, :as),
      window: window,
      filter: parse_filter(function, Keyword.get(options, :filter)),
      null_treatment: parse_null_treatment(function, options),
      opts: Keyword.drop(options, [:over, :as, :filter, :nulls, :ignore_nulls])
    }
  end

  defp parse_over(name) when is_atom(name) and not is_nil(name) and not is_boolean(name),
    do: {window_name!(name), []}

  defp parse_over(name) when is_binary(name), do: {window_name!(name), []}

  defp parse_over(options) when is_list(options) do
    case Keyword.get(options, :window) do
      nil -> {nil, options}
      name -> {window_name!(name), options}
    end
  end

  defp parse_over(other),
    do: raise(ArgumentError, "invalid over specification: #{inspect(other, limit: 5)}")

  defp parse_filter(_function, nil), do: nil
  defp parse_filter(_function, []), do: nil

  defp parse_filter(function, filter) do
    unless function in @aggregate_functions or function in @bivariate_functions,
      do:
        raise(
          ArgumentError,
          "filter: applies to aggregate window functions only, not #{inspect(function)}"
        )

    List.wrap(filter)
  end

  defp parse_null_treatment(function, options) do
    treatment =
      case {Keyword.get(options, :nulls), Keyword.get(options, :ignore_nulls)} do
        {nil, nil} -> nil
        {nil, true} -> :ignore
        {nil, false} -> :respect
        {treatment, nil} when treatment in [:ignore, :respect] -> treatment
        other -> raise ArgumentError, "invalid null treatment: #{inspect(other)}"
      end

    if treatment && function not in @null_treatment_functions,
      do:
        raise(
          ArgumentError,
          "nulls: #{inspect(treatment)} applies to #{inspect(@null_treatment_functions)} only, not #{inspect(function)}"
        )

    treatment
  end

  # A window argument is a field of the query, a number or a governed
  # selector expression (`{:computed_value, ...}`, `{:coalesce, [...]}`, ...).
  # SQL text, at any depth, is refused.
  @sql_text_heads [:raw_sql, :custom_sql, :subquery, :raw_sql_filter]

  defp refuse_sql_text!(nil), do: :ok

  defp refuse_sql_text!(term) when is_list(term), do: Enum.each(term, &refuse_sql_text!/1)

  defp refuse_sql_text!(term) when is_tuple(term) and tuple_size(term) > 0 do
    if elem(term, 0) in @sql_text_heads,
      do: raise(ArgumentError, "a window argument cannot be SQL text: #{inspect(term, limit: 5)}")

    term |> Tuple.to_list() |> Enum.each(&refuse_sql_text!/1)
  end

  defp refuse_sql_text!(%{} = map) when not is_struct(map),
    do: map |> Map.values() |> Enum.each(&refuse_sql_text!/1)

  defp refuse_sql_text!(_term), do: :ok

  @doc """
  Define a named window, written in the query's `WINDOW name AS (...)` clause.

  `options` are those of `window_function/4`'s `:over`: `:partition_by`,
  `:order_by`, `:frame` (with `:exclude`), and `:window` to build on another
  named window. A window function refers to it with `over: name`, or extends it
  with `over: [window: name, order_by: ..., frame: ...]`.
  """
  def define_window(selecto, name, options \\ []) when is_list(options) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :window_function)
    name = window_name!(name)
    existing = Map.get(selecto.set, :named_windows, [])

    if Enum.any?(existing, &(&1.name == name)),
      do: raise(ArgumentError, "named window #{inspect(name)} is already defined")

    base =
      case Keyword.get(options, :window) do
        nil -> nil
        base -> window_name!(base)
      end

    # SQL resolves a WINDOW clause's base window among the entries before it.
    if base && not Enum.any?(existing, &(&1.name == base)),
      do:
        raise(
          ArgumentError,
          "named window #{inspect(name)} refers to #{inspect(base)}, which must be defined first"
        )

    partition_by = normalize_partition_by(Keyword.get(options, :partition_by))

    if base && partition_by,
      do:
        raise(
          ArgumentError,
          "named window #{inspect(name)} refers to #{inspect(base)} and cannot set its own partition_by"
        )

    named = %Named{
      name: name,
      window: base,
      partition_by: partition_by,
      order_by: normalize_order_by(Keyword.get(options, :order_by)),
      frame:
        options
        |> Keyword.get(:frame)
        |> parse_frame()
        |> put_exclusion(Keyword.get(options, :exclude))
    }

    if named.frame && named.frame.type == :groups && is_nil(named.order_by) && is_nil(base),
      do: raise(ArgumentError, "a GROUPS frame requires an order_by")

    named = Names.specifications(selecto, named)
    Selecto.QueryValidator.validate_named_window!(selecto, named)
    put_in(selecto.set[:named_windows], existing ++ [named])
  end

  @doc """
  Filter rows on window function results (`QUALIFY`).

  Each filter names a window function by its `as:` alias:

      {"rn", 1}                      # rn = 1
      {"rn", {:<=, 3}}               # <, <=, >, >=, =, != (or :<>)
      {"rn", {:between, 2, 5}}
      {"rn", {:in, [1, 2]}}          # also {"rn", [1, 2]}
      {"running_total", :not_null}   # :null / :not_null
      {:or, [filter, ...]}  {:and, [filter, ...]}  {:not, filter}

  A list of filters is ANDed, and successive calls add to it. Values are bound
  parameters.
  """
  def add_qualify(selecto, filters) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :window_function)
    filters = List.wrap(filters)
    Enum.each(filters, &validate_qualify!/1)
    put_in(selecto.set[:qualify], Map.get(selecto.set, :qualify, []) ++ filters)
  end

  @qualify_operators [:=, :==, :!=, :<>, :<, :<=, :>, :>=]

  @doc false
  def qualify_operators, do: @qualify_operators

  defp validate_qualify!({logic, filters}) when logic in [:and, :or] and is_list(filters),
    do: Enum.each(filters, &validate_qualify!/1)

  defp validate_qualify!({:not, filter}), do: validate_qualify!(filter)

  defp validate_qualify!({name, condition}) when is_binary(name) or is_atom(name) do
    case condition do
      {op, _value} when op in @qualify_operators ->
        :ok

      {op, _value} when is_binary(op) ->
        validate_qualify!({name, {qualify_op!(op), nil}})

      {:between, _low, _high} ->
        :ok

      {:in, values} when is_list(values) and values != [] ->
        :ok

      values when is_list(values) and values != [] ->
        :ok

      flag when flag in [:null, :not_null] ->
        :ok

      value when is_tuple(value) ->
        raise ArgumentError, "invalid qualify condition: #{inspect(value, limit: 5)}"

      _scalar ->
        :ok
    end
  end

  defp validate_qualify!(filter),
    do: raise(ArgumentError, "invalid qualify filter: #{inspect(filter, limit: 5)}")

  @doc false
  def qualify_op!(op) when op in @qualify_operators, do: op

  def qualify_op!(op) when is_binary(op) do
    case op do
      "=" -> :=
      "==" -> :==
      "!=" -> :!=
      "<>" -> :<>
      "<" -> :<
      "<=" -> :<=
      ">" -> :>
      ">=" -> :>=
      _ -> raise ArgumentError, "invalid qualify operator: #{inspect(op)}"
    end
  end

  def qualify_op!(op), do: raise(ArgumentError, "invalid qualify operator: #{inspect(op)}")

  @doc false
  def window_name!(name) when is_atom(name) and not is_nil(name) and not is_boolean(name),
    do: window_name!(Atom.to_string(name))

  def window_name!(name) when is_binary(name) do
    if Regex.match?(@window_name, name),
      do: name,
      else:
        raise(
          ArgumentError,
          "a window name must be a plain identifier (letters, digits, underscores), got: #{inspect(name)}"
        )
  end

  def window_name!(name),
    do: raise(ArgumentError, "a window name must be an atom or string, got: #{inspect(name)}")

  @doc false
  # A column that an adapter's own window lowering names by table alias and
  # column, as SQLite's LATERAL does. The window builder quotes each part. It
  # carries Selecto's internal mark, so a caller's data cannot stand for it.
  def column_reference(table, column) do
    Selecto.Builder.Provenance.internal_selector({:column, to_string(table), to_string(column)})
  end

  # Generate unique ID for window function. An argument that has no text form,
  # such as a tuple, could never be one, so it is refused here as the check
  # would refuse it.
  defp generate_window_id(function, arguments) do
    args_part =
      case arguments do
        [] -> ""
        args when is_list(args) -> "_" <> Enum.map_join(args, "_", &id_part/1)
        _ -> "_args"
      end

    "#{function}#{args_part}_#{:erlang.unique_integer([:positive])}"
  end

  defp id_part(part) when is_tuple(part), do: "expr"

  defp id_part(part) do
    to_string(part)
  rescue
    Protocol.UndefinedError ->
      reraise ArgumentError,
              "a window field must be a field name or a number, got: #{inspect(part, limit: 5)}",
              __STACKTRACE__
  end

  # Normalize arguments to list format
  defp normalize_arguments([]), do: nil
  defp normalize_arguments(args) when is_list(args), do: args
  defp normalize_arguments(arg), do: [arg]

  defp normalize_partition_by(nil), do: nil
  defp normalize_partition_by(fields), do: List.wrap(fields)

  # Normalize order by specifications
  defp normalize_order_by(nil), do: nil

  @directions [
    :asc,
    :desc,
    :asc_nulls_first,
    :asc_nulls_last,
    :desc_nulls_first,
    :desc_nulls_last
  ]

  defp normalize_order_by(orders) when is_list(orders) do
    Enum.map(orders, fn
      {field, direction} when direction in @directions -> {field, direction}
      field when is_binary(field) -> {field, :asc}
      _ -> raise ArgumentError, "Invalid order_by specification"
    end)
  end

  defp normalize_order_by(order), do: normalize_order_by([order])

  # Parse window frame specification
  defp parse_frame(nil), do: nil

  defp parse_frame({type, start_bound, end_bound}),
    do: parse_frame({type, start_bound, end_bound, []})

  defp parse_frame({type, start_bound, end_bound, exclusion}) when exclusion in @exclusions,
    do: parse_frame({type, start_bound, end_bound, [exclude: exclusion]})

  defp parse_frame({type, start_bound, end_bound, opts})
       when type in [:rows, :range, :groups] and is_list(opts) do
    unless Keyword.keyword?(opts) and Keyword.keys(opts) -- [:exclude] == [],
      do: raise(ArgumentError, "invalid frame options: #{inspect(opts)}")

    frame = %Frame{
      type: type,
      start: parse_boundary(start_bound),
      end: parse_boundary(end_bound)
    }

    validate_frame!(frame)
    put_exclusion(frame, Keyword.get(opts, :exclude))
  end

  defp parse_frame(frame_spec) do
    raise ArgumentError, "Invalid frame specification: #{inspect(frame_spec)}"
  end

  defp put_exclusion(frame, nil), do: frame

  defp put_exclusion(nil, exclusion),
    do: raise(ArgumentError, "exclude: #{inspect(exclusion)} requires a frame")

  defp put_exclusion(%Frame{} = frame, exclusion) when exclusion in @exclusions do
    if frame.exclude && frame.exclude != exclusion,
      do:
        raise(
          ArgumentError,
          "conflicting frame exclusions: #{inspect(frame.exclude)} and #{inspect(exclusion)}"
        )

    %{frame | exclude: exclusion}
  end

  defp put_exclusion(_frame, exclusion),
    do:
      raise(
        ArgumentError,
        "invalid frame exclusion #{inspect(exclusion)}; expected one of #{inspect(@exclusions)}"
      )

  defp validate_frame!(%Frame{type: type, start: start_bound, end: end_bound}) do
    if start_bound == :unbounded_following,
      do: raise(ArgumentError, "a frame cannot start at UNBOUNDED FOLLOWING")

    if end_bound == :unbounded_preceding,
      do: raise(ArgumentError, "a frame cannot end at UNBOUNDED PRECEDING")

    if type != :range and (interval_boundary?(start_bound) or interval_boundary?(end_bound)),
      do:
        raise(
          ArgumentError,
          "interval offsets are RANGE frame offsets; a #{String.upcase(to_string(type))} frame takes row or group counts"
        )

    :ok
  end

  defp interval_boundary?({:interval, _}), do: true
  defp interval_boundary?({:interval, _, _}), do: true
  defp interval_boundary?(_), do: false

  # Parse frame boundaries
  defp parse_boundary(:unbounded_preceding), do: :unbounded_preceding
  defp parse_boundary(:current_row), do: :current_row
  defp parse_boundary(:unbounded_following), do: :unbounded_following
  defp parse_boundary({:preceding, n}) when is_integer(n) and n > 0, do: {:preceding, n}
  defp parse_boundary({:following, n}) when is_integer(n) and n > 0, do: {:following, n}

  defp parse_boundary({:preceding, {:interval, interval}}) when is_binary(interval),
    do: {:interval, interval, :preceding}

  defp parse_boundary({:following, {:interval, interval}}) when is_binary(interval),
    do: {:interval, interval, :following}

  defp parse_boundary({:interval, interval}) when is_binary(interval),
    do: {:interval, interval}

  defp parse_boundary({:interval, interval, direction})
       when is_binary(interval) and direction in [:preceding, :following],
       do: {:interval, interval, direction}

  defp parse_boundary(boundary) do
    raise ArgumentError, "Invalid frame boundary: #{inspect(boundary)}"
  end

  @doc """
  Parse a window frame specification.

  Public function for testing frame parsing.
  """
  def parse_frame_public(frame_spec) do
    parse_frame(frame_spec)
  end
end
