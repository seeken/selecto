defmodule Selecto.Dialect.TimeText do
  @moduledoc """
  Timestamps in a database that keeps them as text, such as SQLite.

  The same time can be stored as `2026-01-12 00:00:00`, `2026-01-12T00:00:00.000Z`
  or `2026-01-12T01:00:00+01:00`, which are different text. A dialect with
  `c:Selecto.DB.Dialect.render_time_text/2` compares the times instead.

  `kind` is `:instant` for a column of instants, whose text without an offset is
  UTC, and `:clock` for one of readings without a zone, whose offsets are ignored,
  as PostgreSQL ignores them.

    * `:key` - `expression` as a value that compares by time, NULL for no time.
    * `:compare` - `expression`, compared with each of `values` by `operator`:
      `=`, `!=`, `<`, `<=`, `>`, `>=`, `IN` or `NOT IN`. With `column?`, the
      expression is a stored column whose index should stay usable.
    * `:tag` and `:untag` - the text with its key in front, for `MIN` and `MAX`,
      and the text again.
    * `:canonical` - the text in one form for each time, for `DISTINCT` inside an
      aggregate; text that is no time stays as it is.
    * `:guard` - a condition that follows from the equality of the two columns in
      `values`, for their indexes.
  """
  @enforce_keys [:operation]
  defstruct [:operation, :expression, :operator, kind: :instant, values: [], column?: false]

  @type kind :: :instant | :clock
  @type t :: %__MODULE__{
          operation: :key | :compare | :tag | :untag | :canonical | :guard,
          kind: kind(),
          expression: iodata() | nil,
          operator: String.t() | nil,
          values: [DateTime.t() | NaiveDateTime.t() | nil | iodata()],
          column?: boolean()
        }
end
