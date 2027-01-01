defmodule Selecto.SQL.TypedParam do
  @moduledoc """
  A bound value its comparison casts: `{:param, %TypedParam{value: v, cast: :uuid}}`
  binds `v` and asks the adapter's `parameter_placeholder/2` to render the cast
  around the placeholder (DuckDB: `CAST($n AS UUID)`). The parameter list holds
  the plain value.

  The other casts are the same on every database. An adapter may render the
  placeholder in them:

    * `:decimal` - a number that its column's type would round
    * `:session_instant` - a datetime without a zone, read in the session's. An
      adapter that can ask for that zone binds `instant/2` instead
    * `:session_seconds`, `:session_milliseconds` - the same as an epoch

  `day?` marks a date in one of the last three: it starts at its first midnight.
  """

  @enforce_keys [:value, :cast]
  defstruct [:value, :cast, day?: false]

  @type t :: %__MODULE__{value: term(), cast: cast(), day?: boolean()}
  @type cast ::
          :uuid | :decimal | :session_instant | :session_seconds | :session_milliseconds

  @doc """
  The instant of a `:session_instant` in a session of that zone. A read binds the
  same value, so the two compare alike with a column of any type.
  """
  @spec instant(t(), String.t()) :: DateTime.t()
  def instant(%__MODULE__{cast: :session_instant, value: value, day?: day?}, zone),
    do: Selecto.Temporal.from_local(value, Selecto.ReadClock.session_zone_name(zone), true, day?)

  @doc false
  # The SQL of the parameter, or nil for a cast that the adapter renders.
  @spec sql(t(), iodata()) :: iodata() | nil
  def sql(%__MODULE__{cast: :uuid}, _placeholder), do: nil

  def sql(%__MODULE__{cast: :decimal}, placeholder),
    do: ["CAST(", placeholder, " AS DECIMAL(38, 6))"]

  # As Selecto.Builder.Instant.local_start/4 writes it.
  def sql(%__MODULE__{cast: :session_instant, day?: true} = day, placeholder) do
    before = [
      "CAST(CAST(",
      placeholder,
      " AS TIMESTAMP) - INTERVAL '1 microsecond' AS TIMESTAMP)"
    ]

    [
      ["LEAST(", sql(%{day | day?: false}, placeholder), ", CAST(", before],
      " AS TIMESTAMP WITH TIME ZONE) + INTERVAL '1 microsecond')"
    ]
  end

  def sql(%__MODULE__{cast: :session_instant}, placeholder),
    do: ["CAST(CAST(", placeholder, " AS TIMESTAMP) AS TIMESTAMP WITH TIME ZONE)"]

  def sql(%__MODULE__{cast: cast, value: value} = typed, placeholder)
      when cast in [:session_seconds, :session_milliseconds] do
    {scale, unit} = if cast == :session_seconds, do: {"", 1_000_000}, else: {" * 1000", 1_000}
    instant = sql(%{typed | cast: :session_instant}, placeholder)
    epoch = ["EXTRACT(EPOCH FROM ", instant, ")", scale]

    # A whole number compares with an integer column through its index.
    if rem(elem(value.microsecond, 0), unit) == 0,
      do: ["CAST(", epoch, " AS BIGINT)"],
      else: ["(", epoch, ")"]
  end
end
