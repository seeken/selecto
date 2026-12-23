defmodule Selecto.Reproducibility do
  @moduledoc """
  Reproducible statistics: governed table sampling, seeded pseudo-random
  numbers, parallel floating-point determinism and statistical provenance
  (`statistical_provenance.v1`).

  ## Sampling (`TABLESAMPLE ... REPEATABLE (seed)`)

  `Selecto.tablesample/2` samples the query's root relation. The sample is
  taken where the relation is read, before joins, filters and grouping:

      selecto
      |> Selecto.tablesample(method: :bernoulli, percent: 25, seed: 42)
      |> Selecto.select([{:avg, "latency_ms"}])

      # PostgreSQL: FROM "requests" "selecto_root" TABLESAMPLE BERNOULLI (25) REPEATABLE (42)
      # DuckDB:     FROM "requests" "selecto_root" TABLESAMPLE bernoulli(25 PERCENT) REPEATABLE (42)

  Options (see `Selecto.Reproducibility.Sample`):

    * `method:` `:bernoulli` (default; each row independently), `:system`
      (whole storage blocks; faster, clumpier) or `:reservoir` (DuckDB only:
      exactly `rows:` rows; refused on PostgreSQL)
    * `percent:` a finite number in `(0, 100]` with at most 6 fractional
      digits, or `rows:` for `:reservoir` (`1..1_000_000_000`)
    * `seed:` an integer in `[0, 2_147_483_647]`; a seeded sample is
      `REPEATABLE`. `repeatable: true` requires a seed.
    * `bind:` `:literal` (default) writes the validated numbers into the SQL;
      `:param` binds them as parameters (PostgreSQL only, which accepts
      parameters in `TABLESAMPLE` and `REPEATABLE`; DuckDB requires
      constants).

  SQLite, MySQL, MariaDB and any other adapter refuse `TABLESAMPLE`, typed
  (`query_enforcement` / reason `:sampling_dialect_unsupported`), before any
  SQL is sent.

  PostgreSQL's `REPEATABLE` sample is a function of the seed and the
  physical table: the same rows come back for the same seed as long as the
  table's storage is unchanged (an `UPDATE`, `VACUUM FULL` or reload can
  change it). DuckDB's seeded samples are deterministic only single-threaded:
  `run/3` issues `SET threads = 1` (session-scoped in DuckDB) for them.

  ## Seeded `random()` (`setseed`)

  PostgreSQL's `random()` draws from a per-session generator seeded by
  `setseed(x)` with `x` in `[-1.0, 1.0]`. `with_seed/4` opens a transaction,
  runs `SELECT setseed(...)` (after the parallel guard, so the rows reach
  `random()` in a deterministic order) and then the callback:

      Selecto.Reproducibility.with_seed(selecto, 42, fn scoped ->
        Selecto.execute(scoped)
      end)

  An integer seed in `[0, 2_147_483_647]` maps to `seed / 2147483647`, one
  correctly rounded division evaluated by the database (the protocol's
  mapping); a float is used as given and must lie in `[-1.0, 1.0]`.

  ## Parallel floating-point determinism

  IEEE-754 addition is not associative: `(a + b) + c` and `a + (b + c)` can
  differ in the last bits. A parallel PostgreSQL plan splits a scan across
  workers, each computes a partial `SUM`/`AVG`/`STDDEV` transition state over
  whichever rows it happened to read, and the leader combines the partials
  in arrival order. How many workers run, which pages each reads and when
  each finishes vary from run to run, so `double precision` aggregates are
  not bit-reproducible across runs even over identical data. (Exact
  `NUMERIC`/integer aggregation is associative and unaffected.)

  `Selecto.reproducibility/2` opts a query into a guarantee:

    * `parallel_float: :ordered` — float aggregates compile as
      `SUM(x ORDER BY x)` (or `ORDER BY` the `order_key:` fields). An
      ordered aggregate is never split into partial aggregates, and its input
      arrives as one deterministic sequence, so the result is
      bit-reproducible. Supported on PostgreSQL and DuckDB.
    * `parallel_float: :numeric` — float aggregates accumulate exactly in
      `NUMERIC` and round once:
      `CAST(SUM(CAST(x AS NUMERIC)) AS DOUBLE PRECISION)`. Bit-reproducible
      under any plan, at the cost of `NUMERIC` arithmetic. Note that
      PostgreSQL converts each `double precision` value to `NUMERIC` at 15
      significant digits (`DBL_DIG`), so the result is the exact sum of the
      15-digit values, not of the binary64 inputs; use `:ordered` when the
      IEEE sequential sum itself is wanted. PostgreSQL only (DuckDB's
      `DECIMAL` cannot hold every binary64 value).
    * `parallel_float: :single_worker` — the SQL is unchanged; `run/3`
      issues `SET LOCAL max_parallel_workers_per_gather = 0` and
      `SET LOCAL synchronize_seqscans = off` so the transaction plans
      serially and scans from the first block. This removes the dominant
      source of drift but is not a bit-reproducibility guarantee (the plan
      can still change), and provenance records it as `unconstrained`.
    * `parallel_float: :unconstrained` — the default.

  Only operands Selecto infers as `:float` are rewritten (`SUM`, `AVG`,
  `STDDEV`, `VARIANCE`, `STDDEV_SAMP`, `STDDEV_POP`, `VAR_SAMP`, `VAR_POP`).
  Plain `Selecto.execute/2` compiles the rewrite but issues no session
  settings; use `run/3` for those.

  ## Provenance

  `provenance/2` builds a `Selecto.Reproducibility.Provenance` envelope whose
  `dialect`, `sampling` and `parallel_determinism` members are read from the
  query, so the audit record states exactly what was compiled.
  """

  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Reproducibility.Error
  alias Selecto.Reproducibility.Provenance
  alias Selecto.Reproducibility.Sample
  alias Selecto.Runtime.Context
  alias Selecto.SQL.Params

  @modes [:ordered, :numeric, :single_worker, :unconstrained]
  @mode_aliases %{ordered_aggregate: :ordered, numeric_accumulation: :numeric}
  @mode_keys [:parallel_float, :order_key]
  @max_order_keys 16
  @seed_divisor 2_147_483_647

  @typedoc "A query's reproducibility mode."
  @type mode :: %{parallel_float: atom(), order_key: [String.t()] | nil}

  @typedoc "One statement of a transaction prelude."
  @type statement :: {String.t(), list()}

  # -- query state ---------------------------------------------------------------

  @doc """
  Sample the query's root relation. See the module documentation; backs
  `Selecto.tablesample/2`.
  """
  @spec tablesample(Selecto.Types.t(), keyword()) :: Selecto.Types.t()
  def tablesample(selecto, opts) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :tablesample)
    put_in(selecto.set[:tablesample], Sample.new!(opts))
  end

  @doc "The query's validated sample, or `nil`."
  @spec sample(Selecto.Types.t()) :: Sample.t() | nil
  def sample(%{set: set}) when is_map(set), do: Map.get(set, :tablesample)
  def sample(_selecto), do: nil

  @doc """
  Set the query's reproducibility mode. See the module documentation; backs
  `Selecto.reproducibility/2`.

  `order_key:` (with `:ordered`) names 1 to 16 fields of the query that
  order each float aggregate's input. It must be a total order (a unique
  key) for the result to be reproducible; by default the aggregate orders
  by its own operand, which always is one for the values summed.
  """
  @spec configure(Selecto.Types.t(), keyword()) :: Selecto.Types.t()
  def configure(selecto, opts) do
    :ok = Selecto.SetOperations.ensure_query_mutation_allowed!(selecto, :reproducibility)

    unless Keyword.keyword?(opts) and Keyword.keys(opts) -- @mode_keys == [],
      do:
        invalid!(
          :provenance_determinism_invalid,
          "reproducibility options are #{inspect(@mode_keys)}, got: #{inspect(opts)}"
        )

    mode = mode!(Keyword.get(opts, :parallel_float, :unconstrained))
    order_key = order_key!(selecto, mode, Keyword.get(opts, :order_key))
    put_in(selecto.set[:reproducibility], %{parallel_float: mode, order_key: order_key})
  end

  @doc "The query's reproducibility mode, or `nil` when none was set."
  @spec mode(Selecto.Types.t()) :: mode() | nil
  def mode(%{set: set}) when is_map(set), do: Map.get(set, :reproducibility)
  def mode(_selecto), do: nil

  @doc false
  # The sample clause written after the root relation and its alias, or [].
  # Refused, typed, on an adapter that cannot render it.
  @spec from_clause(Selecto.Types.t()) :: iodata()
  def from_clause(selecto) do
    case sample(selecto) do
      nil ->
        []

      %Sample{} = sample ->
        adapter = adapter_name(selecto)

        case Sample.clause(sample, adapter) do
          {:ok, clause} -> [" ", clause]
          {:error, code, message} -> refuse!(code, message, adapter)
        end
    end
  end

  # -- seeding ---------------------------------------------------------------------

  @doc """
  The `setseed` argument for `seed`: an integer in `[0, 2_147_483_647]` maps
  to `seed / 2147483647`; a float must lie in `[-1.0, 1.0]`.

  Raises `Selecto.Reproducibility.Error` (`:sampling_seed_out_of_range`)
  otherwise.
  """
  @spec setseed_value(integer() | float()) :: float()
  def setseed_value(seed) when is_integer(seed) do
    if seed >= Sample.min_seed() and seed <= Sample.max_seed(),
      do: seed / @seed_divisor,
      else: seed_out_of_range!(seed)
  end

  def setseed_value(seed) when is_float(seed) and seed >= -1.0 and seed <= 1.0, do: seed
  def setseed_value(seed), do: seed_out_of_range!(seed)

  @doc """
  The `SELECT setseed(...)` statement for `adapter_or_query` (a Selecto
  query or an adapter module), as `{sql, params}`.

  An integer seed is written as the validated literal division
  (`SELECT setseed(CAST(42 AS DOUBLE PRECISION) / 2147483647)` on
  PostgreSQL); a float seed is bound as a parameter. PostgreSQL and DuckDB
  only.
  """
  @spec setseed_statement(Selecto.Types.t() | module(), integer() | float()) :: statement()
  def setseed_statement(adapter_or_query, seed) do
    adapter = adapter_module(adapter_or_query)
    name = Selecto.AdapterSupport.adapter_name(adapter)
    _value = setseed_value(seed)

    double =
      case name do
        :postgresql ->
          "DOUBLE PRECISION"

        :duckdb ->
          "DOUBLE"

        other ->
          refuse!(
            :sampling_dialect_unsupported,
            "the #{other || "configured"} adapter has no governed setseed",
            other,
            :setseed
          )
      end

    if is_integer(seed) do
      sql = [
        "SELECT setseed(CAST(",
        Integer.to_string(seed),
        " AS ",
        double,
        ") / ",
        Integer.to_string(@seed_divisor),
        ")"
      ]

      {IO.iodata_to_binary(sql), []}
    else
      Params.finalize(["SELECT setseed(CAST(", {:param, seed}, " AS ", double, "))"],
        adapter: adapter
      )
    end
  end

  @doc """
  Transaction-scoped statements that pin parallel execution for `mode` on
  `adapter_or_query`.

  PostgreSQL: `:ordered` and seeded runs get
  `SET LOCAL max_parallel_workers_per_gather = 0`; `:single_worker` adds
  `SET LOCAL synchronize_seqscans = off`. DuckDB: `SET threads = 1` (which
  DuckDB scopes to the session). `:numeric` and `:unconstrained` need
  nothing.
  """
  @spec parallel_guard_statements(Selecto.Types.t() | module() | atom(), atom()) :: [statement()]
  def parallel_guard_statements(adapter_or_query, mode) do
    mode = mode!(mode)
    name = guard_adapter_name(adapter_or_query)

    case {name, mode} do
      {_name, mode} when mode in [:numeric, :unconstrained] ->
        []

      {:postgresql, :ordered} ->
        [{"SET LOCAL max_parallel_workers_per_gather = 0", []}]

      {:postgresql, :single_worker} ->
        [
          {"SET LOCAL max_parallel_workers_per_gather = 0", []},
          {"SET LOCAL synchronize_seqscans = off", []}
        ]

      {:duckdb, _mode} ->
        [{"SET threads = 1", []}]

      {other, mode} ->
        refuse!(
          :parallel_determinism_unsupported,
          "parallel_float: #{inspect(mode)} is not supported by the #{other || "configured"} adapter",
          other,
          :parallel_float
        )
    end
  end

  @doc """
  The statements `run/3` issues, in order, before its callback: the
  parallel guard (for `parallel_float:` or the query's mode, and for any
  seed), the sample's session statements, then `setseed` when `seed:` is
  given.
  """
  @spec statements(Selecto.Types.t(), keyword()) :: [statement()]
  def statements(selecto, opts \\ []) do
    seed = Keyword.get(opts, :seed)
    mode = Keyword.get_lazy(opts, :parallel_float, fn -> query_mode(selecto) end)
    name = adapter_name(selecto)

    guard_mode =
      cond do
        mode not in [nil, :unconstrained] -> mode
        not is_nil(seed) -> :ordered
        true -> :unconstrained
      end

    guard = parallel_guard_statements(selecto, guard_mode)
    sampling = Enum.map(Sample.session_statements(sample(selecto), name), &{&1, []})
    setseed = if is_nil(seed), do: [], else: [setseed_statement(selecto, seed)]

    Enum.uniq(guard ++ sampling ++ setseed)
  end

  @doc """
  Run `fun` inside a transaction after issuing `statements/2`.

  `fun` receives the query bound to the transaction connection; its return
  value is returned as `{:ok, value}`. Options: `seed:`, `parallel_float:`
  (overriding the query's mode for the session settings); the rest go to the
  adapter's transaction. A failing prelude statement rolls the transaction
  back and returns `{:error, %Selecto.Error{}}`.
  """
  @spec run(Selecto.Types.t(), (Selecto.Types.t() -> term()), keyword()) ::
          {:ok, term()} | {:error, Selecto.Error.t()}
  def run(%Selecto{} = selecto, fun, opts \\ []) when is_function(fun, 1) do
    {own, transaction_opts} = Keyword.split(opts, [:seed, :parallel_float])
    prelude = statements(selecto, own)

    Selecto.Transaction.run(
      selecto,
      fn scoped ->
        Enum.each(prelude, &execute_statement!(scoped, &1))
        fun.(scoped)
      end,
      transaction_opts
    )
  end

  @doc """
  `run/3` with `seed:` — `random()` in `fun`'s statements draws the same
  sequence for the same seed.
  """
  @spec with_seed(
          Selecto.Types.t(),
          integer() | float(),
          (Selecto.Types.t() -> term()),
          keyword()
        ) ::
          {:ok, term()} | {:error, Selecto.Error.t()}
  def with_seed(selecto, seed, fun, opts \\ []) do
    _value = setseed_value(seed)
    run(selecto, fun, Keyword.put(opts, :seed, seed))
  end

  defp execute_statement!(scoped, {sql, params}) do
    adapter = Context.adapter(scoped)
    connection = Context.connection(scoped)

    case adapter.execute(connection, sql, params, []) do
      {:ok, _result} -> :ok
      {:error, reason} -> Selecto.Transaction.rollback(scoped, Selecto.Error.from_reason(reason))
    end
  end

  # -- provenance --------------------------------------------------------------

  @doc """
  Build a `statistical_provenance.v1` envelope for one statistic of
  `selecto`. `dialect`, `sampling` and `parallel_determinism` are read from
  the query unless given; the other attributes are those of
  `Selecto.Reproducibility.Provenance.new/1`. With `values:` the counts are
  measured from the statistic's input column (see
  `Selecto.Reproducibility.Provenance.from_values/2`).
  """
  @spec provenance(Selecto.Types.t(), keyword()) :: {:ok, Provenance.t()} | {:error, Error.t()}
  def provenance(selecto, attrs) do
    {values, attrs} = Keyword.pop(attrs, :values)
    name = adapter_name(selecto)
    precision_mode = Keyword.get(attrs, :precision_mode, %{"mode" => "ieee_f64"})

    sampling =
      Keyword.get_lazy(attrs, :sampling, fn -> Sample.to_provenance(sample(selecto), name) end)

    attrs =
      attrs
      |> Keyword.put_new(:dialect, name)
      |> Keyword.put(:sampling, sampling)
      |> Keyword.put_new_lazy(:parallel_determinism, fn ->
        determinism(selecto, Keyword.get(attrs, :field), precision_mode, sampling)
      end)

    case values do
      nil -> Provenance.new(attrs)
      values -> Provenance.from_values(values, attrs)
    end
  end

  @doc """
  The `parallel_determinism` member the query's mode guarantees for an
  aggregate over `field`.
  """
  @spec determinism(Selecto.Types.t(), term(), map() | atom(), map()) :: map()
  def determinism(selecto, field, precision_mode, sampling) do
    exact? = precision_mode_name(precision_mode) != "ieee_f64"
    sampled_reproducibly? = sampling["method"] == "none" or sampling["repeatable"] == true

    base =
      case mode(selecto) do
        %{parallel_float: :ordered, order_key: keys} ->
          %{
            "mode" => "ordered_aggregate",
            "bit_reproducible" => true,
            "order_key" => keys || [to_string(field)]
          }

        %{parallel_float: :numeric} ->
          %{"mode" => "numeric_accumulation", "bit_reproducible" => true}

        %{parallel_float: :single_worker} ->
          %{"mode" => "unconstrained", "bit_reproducible" => exact?, "workers" => 1}

        _unconstrained ->
          %{"mode" => "unconstrained", "bit_reproducible" => exact?}
      end

    Map.update!(base, "bit_reproducible", &(&1 and sampled_reproducibly?))
  end

  # -- helpers -------------------------------------------------------------------

  defp query_mode(selecto) do
    case mode(selecto) do
      %{parallel_float: mode} -> mode
      nil -> nil
    end
  end

  defp mode!(mode) when mode in @modes, do: mode
  defp mode!(mode) when is_map_key(@mode_aliases, mode), do: Map.fetch!(@mode_aliases, mode)

  defp mode!(mode),
    do:
      invalid!(
        :provenance_determinism_invalid,
        "parallel_float must be one of #{inspect(@modes)}, got: #{inspect(mode)}"
      )

  defp order_key!(_selecto, _mode, nil), do: nil

  defp order_key!(selecto, :ordered, keys) when is_list(keys) and keys != [] do
    names = Selecto.PathAliases.Names.fields(selecto, Enum.map(keys, &order_key_name!/1))

    if length(names) > @max_order_keys or Enum.uniq(names) != names,
      do:
        invalid!(
          :provenance_determinism_invalid,
          "order_key takes 1 to #{@max_order_keys} unique field names"
        )

    Selecto.QueryValidator.validate_order_specs!(selecto, names)
    names
  end

  defp order_key!(_selecto, :ordered, keys),
    do:
      invalid!(
        :provenance_determinism_invalid,
        "order_key must be a non-empty list, got: #{inspect(keys)}"
      )

  defp order_key!(_selecto, mode, _keys),
    do:
      invalid!(
        :provenance_determinism_invalid,
        "order_key applies only to parallel_float: :ordered, not #{inspect(mode)}"
      )

  defp order_key_name!(key) when is_binary(key) and key != "", do: key
  defp order_key_name!(key) when is_atom(key) and not is_nil(key), do: Atom.to_string(key)

  defp order_key_name!(key),
    do:
      invalid!(
        :provenance_determinism_invalid,
        "order_key entries are field names, got: #{inspect(key)}"
      )

  defp precision_mode_name(mode) when is_atom(mode), do: Atom.to_string(mode)
  defp precision_mode_name(%{"mode" => mode}), do: to_string(mode)
  defp precision_mode_name(%{mode: mode}), do: to_string(mode)
  defp precision_mode_name(_mode), do: nil

  defp adapter_name(selecto), do: Selecto.AdapterSupport.adapter_name(adapter_module(selecto))

  defp guard_adapter_name(name) when name in [:postgresql, :duckdb, :sqlite, :mysql, :mariadb],
    do: name

  defp guard_adapter_name(other), do: adapter_name(other)

  defp adapter_module(%{adapter: adapter}) when is_atom(adapter) and not is_nil(adapter),
    do: adapter

  defp adapter_module(%{runtime: runtime}), do: Context.adapter(runtime)
  defp adapter_module(adapter) when is_atom(adapter) and not is_nil(adapter), do: adapter
  defp adapter_module(_other), do: nil

  @spec seed_out_of_range!(term()) :: no_return()
  defp seed_out_of_range!(seed),
    do:
      invalid!(
        :sampling_seed_out_of_range,
        "seed must be an integer in [#{Sample.min_seed()}, #{Sample.max_seed()}] or a float in " <>
          "[-1.0, 1.0], got: #{inspect(seed)}"
      )

  @spec refuse!(atom(), String.t(), term()) :: no_return()
  @spec refuse!(atom(), String.t(), term(), atom()) :: no_return()
  defp refuse!(code, message, adapter, feature \\ :tablesample) do
    ScopeRefusal.unsupported!(
      Selecto.Error.validation_error(message, %{
        reason: code,
        unsupported_feature: feature,
        adapter: adapter
      }),
      code
    )
  end

  defp invalid!(code, message), do: raise(Error, code: code, message: message)
end
