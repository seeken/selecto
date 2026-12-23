defmodule Selecto.Reproducibility.Sample do
  @moduledoc """
  A governed table sample on the query's root relation (`TABLESAMPLE`).

  Built by `Selecto.tablesample/2`; see `Selecto.Reproducibility` for the
  semantics. Every member is validated before it is stored: the method is one
  of `:bernoulli`, `:system` or `:reservoir`; `percent` is a finite number in
  `(0, 100]` with at most 6 fractional digits; `rows` is an integer in
  `[1, 1_000_000_000]`; `seed` is an integer in `[0, 2_147_483_647]` (the
  `statistical_provenance.v1` seed domain, shared by PostgreSQL and DuckDB).
  Nothing a caller passes is ever written into SQL as text: sizes and seeds
  are rendered from the validated numbers (or bound as parameters with
  `bind: :param` on PostgreSQL).

  ## Rendering

  | adapter    | clause                                                     |
  |------------|------------------------------------------------------------|
  | PostgreSQL | `TABLESAMPLE BERNOULLI (25) REPEATABLE (42)`                |
  | PostgreSQL | `TABLESAMPLE SYSTEM (50) REPEATABLE (42)`                   |
  | DuckDB     | `TABLESAMPLE bernoulli(10 PERCENT) REPEATABLE (42)`         |
  | DuckDB     | `TABLESAMPLE reservoir(100 ROWS) REPEATABLE (42)`           |

  `:reservoir` is refused on PostgreSQL (core PostgreSQL has no reservoir
  `TABLESAMPLE` method), and every other adapter (SQLite, MySQL, MariaDB, ...)
  refuses `TABLESAMPLE` altogether, typed, before any SQL is sent.
  """

  alias Selecto.Reproducibility.Error

  @methods [:bernoulli, :system, :reservoir]
  @option_keys [:method, :percent, :rows, :seed, :repeatable, :bind]
  @min_seed 0
  @max_seed 2_147_483_647
  @max_rows 1_000_000_000
  @max_fraction_digits 6

  @enforce_keys [:method, :repeatable]
  defstruct method: nil, percent: nil, rows: nil, seed: nil, repeatable: false, bind: :literal

  @type t :: %__MODULE__{
          method: :bernoulli | :system | :reservoir,
          percent: Decimal.t() | nil,
          rows: pos_integer() | nil,
          seed: non_neg_integer() | nil,
          repeatable: boolean(),
          bind: :literal | :param
        }

  @doc "Smallest accepted seed."
  def min_seed, do: @min_seed

  @doc "Largest accepted seed (`2^31 - 1`)."
  def max_seed, do: @max_seed

  @doc """
  Validate sampling options and return the normalized sample.

  Raises `Selecto.Reproducibility.Error` (with a `statistical_provenance.v1`
  refusal `code`) for a malformed request.
  """
  @spec new!(keyword() | map()) :: t()
  def new!(opts) when is_map(opts), do: opts |> Map.to_list() |> new!()

  def new!(opts) when is_list(opts) do
    unless Keyword.keyword?(opts),
      do: invalid!(:sampling_invalid, "sampling options must be a keyword list")

    case Keyword.keys(opts) -- @option_keys do
      [] ->
        :ok

      unknown ->
        invalid!(:sampling_invalid, "unknown sampling option(s): #{inspect(unknown)}")
    end

    method = method!(Keyword.get(opts, :method, :bernoulli))
    {percent, rows} = size!(method, Keyword.get(opts, :percent), Keyword.get(opts, :rows))
    seed = seed!(Keyword.get(opts, :seed))
    repeatable = repeatable!(Keyword.get(opts, :repeatable), seed)
    bind = bind!(Keyword.get(opts, :bind, :literal))

    %__MODULE__{
      method: method,
      percent: percent,
      rows: rows,
      seed: seed,
      repeatable: repeatable,
      bind: bind
    }
  end

  def new!(other),
    do:
      invalid!(
        :sampling_invalid,
        "sampling options must be a keyword list, got: #{inspect(other)}"
      )

  @doc """
  The governed `TABLESAMPLE` clause for `adapter_name` (`:postgresql`,
  `:duckdb`, ...), as iodata that may carry `{:param, value}` markers.

  Returns `{:ok, iodata}` or `{:error, code, message}`.
  """
  @spec clause(t(), atom() | nil) :: {:ok, iodata()} | {:error, atom(), String.t()}
  def clause(%__MODULE__{} = sample, adapter_name) do
    case {adapter_name, sample.method} do
      {:postgresql, :reservoir} ->
        {:error, :sampling_method_unsupported,
         "PostgreSQL core has no reservoir TABLESAMPLE method; use :bernoulli or :system"}

      {:postgresql, method} ->
        {:ok, postgresql_clause(sample, method)}

      {:duckdb, _method} when sample.bind == :param ->
        {:error, :sampling_invalid,
         "DuckDB requires constant TABLESAMPLE sizes and seeds; use bind: :literal"}

      {:duckdb, :reservoir} ->
        {:ok,
         ["TABLESAMPLE reservoir(", Integer.to_string(sample.rows), " ROWS)", repeatable(sample)]}

      {:duckdb, method} ->
        {:ok,
         [
           "TABLESAMPLE ",
           Atom.to_string(method),
           "(",
           percent_text(sample.percent),
           " PERCENT)",
           repeatable(sample)
         ]}

      {other, _method} ->
        {:error, :sampling_dialect_unsupported,
         "the #{other || "configured"} adapter does not support TABLESAMPLE"}
    end
  end

  @doc """
  Audit copy of the clause for `adapter_name` with every value written as
  its validated literal (the `sampling.clause` member of a provenance
  envelope), or `nil` when the adapter refuses the sample.
  """
  @spec audit_clause(t(), atom() | nil) :: String.t() | nil
  def audit_clause(%__MODULE__{} = sample, adapter_name) do
    case clause(%{sample | bind: :literal}, adapter_name) do
      {:ok, iodata} -> IO.iodata_to_binary(iodata)
      {:error, _code, _message} -> nil
    end
  end

  @doc """
  Statements the session must run before a seeded sample is reproducible.

  DuckDB's seeded samples are deterministic only single-threaded
  (`SET threads = 1`, which is session-scoped in DuckDB). PostgreSQL's
  `REPEATABLE` sampling hashes each block/tuple with the seed and needs
  nothing.
  """
  @spec session_statements(t() | nil, atom() | nil) :: [String.t()]
  def session_statements(%__MODULE__{repeatable: true}, :duckdb), do: ["SET threads = 1"]
  def session_statements(_sample, _adapter_name), do: []

  @doc "The `sampling` member of a `statistical_provenance.v1` envelope."
  @spec to_provenance(t() | nil, atom() | nil) :: map()
  def to_provenance(nil, _adapter_name), do: %{"method" => "none", "repeatable" => false}

  def to_provenance(%__MODULE__{} = sample, adapter_name) do
    %{"method" => Atom.to_string(sample.method), "repeatable" => sample.repeatable}
    |> put_present("percent", sample.percent && percent_text(sample.percent))
    |> put_present("rows", sample.rows)
    |> put_present("seed", sample.seed)
    |> put_present("clause", audit_clause(sample, adapter_name))
  end

  @doc "The validated percent as the decimal text it is rendered with."
  @spec percent_text(Decimal.t()) :: String.t()
  def percent_text(%Decimal{} = percent),
    do: percent |> Decimal.normalize() |> Decimal.to_string(:normal)

  # -- rendering ---------------------------------------------------------------

  defp postgresql_clause(sample, method) do
    keyword = if method == :bernoulli, do: "BERNOULLI", else: "SYSTEM"

    [
      "TABLESAMPLE ",
      keyword,
      " (",
      postgresql_value(sample, :percent),
      ")",
      postgresql_repeatable(sample)
    ]
  end

  # PostgreSQL types the size argument `real` and the seed `double precision`:
  # bound values are sent as floats so the driver encodes them as such.
  defp postgresql_value(%{bind: :param, percent: percent}, :percent),
    do: {:param, Decimal.to_float(percent)}

  defp postgresql_value(%{percent: percent}, :percent), do: percent_text(percent)

  defp postgresql_repeatable(%{repeatable: false}), do: []

  defp postgresql_repeatable(%{bind: :param, seed: seed}),
    do: [" REPEATABLE (", {:param, seed * 1.0}, ")"]

  defp postgresql_repeatable(sample), do: repeatable(sample)

  defp repeatable(%{repeatable: true, seed: seed}),
    do: [" REPEATABLE (", Integer.to_string(seed), ")"]

  defp repeatable(_sample), do: []

  # -- validation --------------------------------------------------------------

  defp method!(method) when method in @methods, do: method

  defp method!(method) when is_binary(method) do
    case Enum.find(@methods, &(Atom.to_string(&1) == String.downcase(method))) do
      nil -> unsupported_method!(method)
      known -> known
    end
  end

  defp method!(method), do: unsupported_method!(method)

  @spec unsupported_method!(term()) :: no_return()
  defp unsupported_method!(method),
    do:
      invalid!(
        :sampling_method_unsupported,
        "sampling method must be one of #{inspect(@methods)}, got: #{inspect(method)}"
      )

  defp size!(:reservoir, nil, rows), do: {nil, rows!(rows)}

  defp size!(:reservoir, _percent, _rows),
    do: invalid!(:sampling_invalid, "reservoir sampling takes rows:, not percent:")

  defp size!(method, _percent, rows) when not is_nil(rows),
    do: invalid!(:sampling_invalid, "#{method} sampling takes percent:, not rows:")

  defp size!(method, nil, nil),
    do: invalid!(:sampling_invalid, "#{method} sampling requires percent:")

  defp size!(_method, percent, nil), do: {percent!(percent), nil}

  defp rows!(rows) when is_integer(rows) and rows >= 1 and rows <= @max_rows, do: rows

  defp rows!(rows),
    do:
      invalid!(
        :sampling_invalid,
        "reservoir rows must be an integer in [1, #{@max_rows}], got: #{inspect(rows)}"
      )

  defp percent!(percent) when is_integer(percent),
    do: percent |> Decimal.new() |> percent_range!()

  defp percent!(percent) when is_float(percent),
    do: percent |> Decimal.from_float() |> percent_range!()

  defp percent!(%Decimal{} = percent) do
    unless finite?(percent),
      do:
        invalid!(
          :sampling_percent_out_of_range,
          "percent must be finite, got: #{inspect(percent)}"
        )

    percent_range!(percent)
  end

  defp percent!(percent),
    do:
      invalid!(
        :sampling_invalid,
        "percent must be a finite number in (0, 100], got: #{inspect(percent)}"
      )

  defp percent_range!(percent) do
    normalized = Decimal.normalize(percent)

    unless Decimal.gt?(normalized, 0) and not Decimal.gt?(normalized, 100),
      do:
        invalid!(
          :sampling_percent_out_of_range,
          "percent must be in (0, 100], got: #{Decimal.to_string(normalized, :normal)}"
        )

    if normalized.exp < -@max_fraction_digits,
      do:
        invalid!(
          :sampling_invalid,
          "percent must have at most #{@max_fraction_digits} fractional digits, got: " <>
            Decimal.to_string(normalized, :normal)
        )

    normalized
  end

  defp finite?(%Decimal{coef: coef}), do: is_integer(coef)

  defp seed!(nil), do: nil
  defp seed!(seed) when is_integer(seed) and seed >= @min_seed and seed <= @max_seed, do: seed

  defp seed!(seed) when is_integer(seed),
    do:
      invalid!(
        :sampling_seed_out_of_range,
        "seed must be an integer in [#{@min_seed}, #{@max_seed}], got: #{seed}"
      )

  defp seed!(seed),
    do:
      invalid!(
        :sampling_seed_out_of_range,
        "seed must be an integer in [#{@min_seed}, #{@max_seed}], got: #{inspect(seed)}"
      )

  defp repeatable!(nil, seed), do: not is_nil(seed)
  defp repeatable!(true, nil), do: invalid!(:sampling_invalid, "repeatable: true requires seed:")
  defp repeatable!(true, _seed), do: true
  defp repeatable!(false, nil), do: false

  defp repeatable!(false, _seed),
    do: invalid!(:sampling_invalid, "a seeded sample is repeatable; drop repeatable: false")

  defp repeatable!(other, _seed),
    do: invalid!(:sampling_invalid, "repeatable must be a boolean, got: #{inspect(other)}")

  defp bind!(bind) when bind in [:literal, :param], do: bind

  defp bind!(bind),
    do: invalid!(:sampling_invalid, "bind must be :literal or :param, got: #{inspect(bind)}")

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp invalid!(code, message), do: raise(Error, code: code, message: message)
end
