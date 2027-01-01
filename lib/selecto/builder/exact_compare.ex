defmodule Selecto.Builder.ExactCompare do
  @moduledoc false

  # Tenant and site identity must compare exactly. MySQL and MariaDB compare
  # text under the column's collation: under the default ones (
  # utf8mb4_0900_ai_ci, utf8mb4_uca1400_ai_ci, *_general_ci, *_unicode_ci) a
  # tenant column matches case- and accent-insensitively, and under PAD SPACE
  # collations it ignores trailing spaces, so tenant 't1' would read and pair
  # rows of 'T1' and 't1 '. SQL Server does the same under its default
  # collations, and SQLite does it for a column declared COLLATE NOCASE or
  # RTRIM. PostgreSQL compares exactly, except for citext and a column whose
  # collation is not deterministic. DuckDB ignores case under COLLATE NOCASE and
  # accents under NOACCENT, on the column or as default_collation.
  #
  # Adapters declaring `:exact_tenant_compare` (MySQL, MariaDB) get every
  # tenant/site comparison as
  #
  #     (<col> = ? AND CAST(CONVERT(<col> USING utf8mb4) AS BINARY) = CAST(? AS BINARY))
  #
  # which keeps the column's index usable and decides on the stored bytes.
  # Every other adapter gets the plain comparison, byte-identical to before.
  #
  # A column takes the exact form when its name is a tenant or site column the
  # domain declares (the root's tenant_field, its writes.scope tenant field,
  # its tenant_columns, and every schema's tenant_field), unless every
  # declaration of that name in the domain gives it a type that compares
  # exactly already (integer, decimal, boolean, temporal, binary). A column
  # whose type is not declared takes the exact form: it is correct for numbers
  # too.
  #
  # The form is a mode: `true` converts the column to utf8mb4 before taking
  # its bytes (text, of any character set); `:bytes` takes the stored bytes
  # as they are. UUID types (:uuid, :binary_id) get `:bytes`: stored as
  # BINARY(16) the bytes are the value (CONVERT would mangle them), stored as
  # CHAR(36) text they are its ASCII bytes, so 'A0EE...' and a trailing-space
  # 'a0ee... ' never equal 'a0ee...'. `false` is the plain comparison.
  #
  # SQLite and SQL Server declare the feature too, but have neither CONVERT
  # ... USING nor COLLATION(). dialect_mode/2 turns the mode above into theirs:
  #
  # - :sqlite compares B(x) = CASE WHEN typeof(x) = 'text' THEN
  #   CAST(x AS BLOB) ELSE x END. The stored class decides, so text compares
  #   by its bytes under any collation and numeric keys stay numeric. The CASE
  #   has no affinity, so it never converts the other side.
  # - :mssql compares B(x) = CAST(CAST(x AS NVARCHAR(MAX)) + N'#' AS
  #   VARBINARY(MAX)). SQL Server ignores trailing zero bytes when it compares
  #   VARBINARY values; the sentinel makes every length significant.
  # - :mssql_guarded (undeclared, uuid and custom types) also accepts a native
  #   UNIQUEIDENTIFIER, whose text form is upper case.
  # - :postgresql adds same_bytes/3, a comparison under COLLATE "C" in a form that
  #   the planner takes for true: a second equality of one column would make it
  #   expect a single row and choose a slow plan. Under NULL it is true or NULL,
  #   so that a negated limit admits no row without a tenant.
  # - :postgresql_guarded (undeclared and custom types) also accepts equal numbers.
  # - :duckdb compares encode(CAST(x AS VARCHAR)), unless the server says that
  #   both sides are of a type without a collation.
  #   A column declared as a uuid compares plainly in both: it has their own type.

  alias Selecto.AdapterSupport
  alias Selecto.Builder.Provenance
  alias Selecto.Builder.ScopeRefusal
  alias Selecto.Builder.SetOperations
  alias Selecto.Domain.Contract.ComputedPredicates
  alias Selecto.Domain.Contract.ComputedValues
  alias Selecto.SqlName

  @feature :exact_tenant_compare

  # Three-way type classification (ADDENDUM 6), on the normalised type name
  # (lowercased, trimmed, without a `(...)` suffix or charset/collate clause):
  # known text compares by converted bytes, known non-text keeps the plain
  # comparison, and everything else (undeclared, uuid, custom names) is
  # guarded: the server decides by the column's collation.
  # Known text names, normalised (spaces become underscores). Only these are
  # exact: a custom name that merely contains "char" or "text" (charge_amount,
  # context_ts) is guarded, since it may name a numeric or temporal column.
  @text_types ~w(string text tinytext mediumtext longtext char character nchar
                 national_char national_character varchar char_varying character_varying
                 nvarchar national_varchar national_char_varying national_character_varying
                 nchar_varying citext clob enum set bpchar)
  @non_text_types ~w(id integer bigint smallint tinyint mediumint serial bigserial int
                     float double real decimal numeric money boolean bool date time time_usec
                     datetime naive_datetime naive_datetime_usec utc_datetime
                     utc_datetime_usec timestamp timestamptz epoch_datetime json jsonb map
                     binary bytes blob bytea varbinary)

  # Zone-independent TIMESTAMP identity. MySQL stores a
  # TIMESTAMP as UTC but compares it in the session's time_zone, and a stored
  # function a view calls can switch time_zone mid-statement and back, so a
  # host `ts < '2024-01-01 00:00:00'` would admit an out-of-scope row while
  # the session looks unchanged before and after. An adapter that loads the
  # storage types of the domain's relations before a read
  # (`prepare_read/2`, MySQL and MariaDB) puts them in
  # `selecto.set.storage_column_types` (lower-cased column name => data
  # types); a host, trusted, required or tenant comparison, or an association
  # `where` pin, on a column stored as TIMESTAMP then compiles as
  # `UNIX_TIMESTAMP(col) <op> <epoch computed here>` (UTC, which the session
  # check requires before every statement). A declared temporal column the
  # lookup did not resolve is refused. Without loaded types (compile-only
  # contexts, other adapters) nothing changes.

  @temporal_types ~w(date datetime naive_datetime naive_datetime_usec utc_datetime
                     utc_datetime_usec timestamp timestamptz epoch_datetime)

  @scope_key {__MODULE__, :scope}
  @nested_key {__MODULE__, :nested_scope}
  @sense_key {__MODULE__, :sense}
  @storage_context {__MODULE__, :storage}

  @doc false
  # Compiles `fun` as scope (a required, trusted, engine, evidence or member
  # filter, by provenance).
  def in_scope(fun),
    do: with_key(@scope_key, fn -> with_key(@sense_key, :admits, fun) end)

  @doc false
  # As in_scope/1, for a filter that is scope because the filter around its query is: it
  # keeps the sense of that filter.
  def in_host_filter(fun), do: if(in_scope?(), do: fun.(), else: in_scope(fun))

  @doc false
  def in_scope?, do: Process.get(@scope_key) == true

  @doc false
  # Compiles the query nested in a filter. In a scope filter it decides which
  # rows the host admits, so each of its own comparisons is scope too.
  def in_nested_query(fun), do: if(in_scope?(), do: with_key(@nested_key, fun), else: fun.())

  @doc false
  def in_scope_query?, do: Process.get(@nested_key) == true

  @doc false
  # What a comparison that holds does for its row: it admits it, or under an odd number of
  # :not it refuses it (narrowing/2).
  def turned(fun) do
    case Process.get(@sense_key, :admits) do
      :admits -> with_key(@sense_key, :refuses, fun)
      :refuses -> with_key(@sense_key, :admits, fun)
      :either -> fun.()
    end
  end

  @doc false
  # A condition inside a value of a scope filter (a CASE, an aggregate) may do either.
  def in_value(fun), do: if(in_scope?(), do: with_key(@sense_key, :either, fun), else: fun.())

  defp with_key(key, value \\ true, fun) do
    previous = Process.get(key)
    Process.put(key, value)

    try do
      fun.()
    after
      if previous, do: Process.put(key, previous), else: Process.delete(key)
    end
  end

  @doc false
  # The storage types of the read being compiled, for nested compiles
  # (query members, set operands) whose own selecto does not carry them.
  def with_storage_context(selecto, fun) do
    storage =
      Map.take(Map.get(selecto, :set) || %{}, SetOperations.storage_keys())

    if map_size(storage) == 0 or Process.get(@storage_context) do
      fun.()
    else
      Process.put(@storage_context, storage)

      try do
        fun.()
      after
        Process.delete(@storage_context)
      end
    end
  end

  @doc false
  # The read's own storage keys, over those of the compile's context
  # (nested compiles: members, set operands).
  def storage_set(selecto) do
    set = Map.get(selecto, :set) || %{}
    Map.merge(Process.get(@storage_context) || %{}, set)
  end

  @doc false
  # How a scope comparison on `column` of `table` must compile, from the
  # storage types an adapter loaded before the read (prepare_read/2), keyed
  # by relation and column: a same-named column of another relation
  # never decides.
  #
  # - nil: no storage types were loaded (compile-only contexts, adapters
  #   without the hook); everything compiles as before;
  # - DuckDB (`identity_text_bytes`): :duck_text for a VARCHAR column (its
  #   UTF-8 bytes, under every operator), else :plain (native);
  # - MySQL-family (`zone_independent_timestamps`): :timestamp for a column
  #   stored as TIMESTAMP (epoch compares), :mysql_text for one
  #   stored as character data (utf8mb4 bytes), :plain for any
  #   other storage. A column the lookup did not resolve is :mysql_text when
  #   declared text, :plain when declared a known non-temporal type, and
  #   :unresolved (refused) when declared temporal or of an unknown type.
  def storage_kind(selecto, table, column, declared_type \\ nil)

  def storage_kind(selecto, table, column, declared_type) when is_map(selecto) do
    case storage_set(selecto) do
      %{storage_column_types: types} = set when is_map(types) ->
        storage_kind_in(set, types, table, column, declared_type)

      _ ->
        nil
    end
  end

  def storage_kind(_selecto, _table, _column, _declared_type), do: nil

  defp storage_kind_in(set, types, table, column, declared_type) do
    found =
      with table when not is_nil(table) <- table,
           {:ok, columns} <- Map.fetch(types, to_string(table)),
           {:ok, column_types} <- Map.fetch(columns, storage_key(column)) do
        {:ok, column_types}
      else
        _ -> :error
      end

    cond do
      Map.get(set, :identity_text_bytes) == true ->
        identity_text_storage_kind(found)

      Map.get(set, :zone_independent_timestamps) == true ->
        case found do
          {:ok, column_types} -> mysql_kind(column_types)
          :error -> unresolved_kind(declared_type)
        end

      true ->
        nil
    end
  end

  @doc false
  # refuses a literal a scope comparison binds against
  # a non-text storage type that cannot represent it exactly (the native
  # cast would round it). Integer families take integers and canonical
  # integer strings; DECIMAL(p,s) takes integers, Decimals and decimal
  # strings with at most s fractional digits. Floats against either are
  # refused. Other types, and compiles without loaded types, are unchanged.
  def exact_literals!(selecto, table, column, values) do
    case storage_types(selecto, table, column) do
      {:ok, types} ->
        Enum.each(types, fn type ->
          validate_exact_literals!(type, values)
        end)

      :error ->
        :ok
    end
  end

  defp storage_types(selecto, table, column) when is_map(selecto) and not is_nil(table) do
    with %{storage_column_types: types} = set when is_map(types) <- storage_set(selecto),
         true <-
           Map.get(set, :identity_text_bytes) == true or
             Map.get(set, :zone_independent_timestamps) == true,
         {:ok, columns} <- Map.fetch(types, to_string(table)),
         {:ok, column_types} <- Map.fetch(columns, storage_key(column)) do
      {:ok, column_types}
    else
      _ -> :error
    end
  end

  defp storage_types(_selecto, _table, _column), do: :error

  @integer_type ~r/\A(u?(tiny|small|medium|big|huge)?int(eger)?\d*|int\d+|serial|bigserial)( unsigned)?\z/
  @decimal_type ~r/\A(decimal|numeric)(\((\d+)\s*,\s*(\d+)\))?( unsigned)?\z/

  defp numeric_kind(type) do
    cond do
      Regex.match?(@integer_type, type) ->
        :integer

      match = Regex.run(@decimal_type, type) ->
        case match do
          [_, _, _, _precision, scale | _] -> {:decimal, String.to_integer(scale)}
          # DECIMAL without a scale: MySQL's is 0, DuckDB's 3; the smaller
          # one fails closed.
          _ -> {:decimal, 0}
        end

      true ->
        nil
    end
  end

  defp exact_literal?(_kind, nil), do: true
  defp exact_literal?(_kind, value) when is_integer(value), do: true
  defp exact_literal?(:integer, value) when is_boolean(value), do: true

  defp exact_literal?(:integer, %Decimal{} = value),
    do: Decimal.integer?(value)

  defp exact_literal?(:integer, value) when is_binary(value),
    do: Regex.match?(~r/\A(0|-?[1-9][0-9]*)\z/, value)

  # 2 FINAL: text must be plain notation (optional '-', digits,
  # optional '.' and digits; no exponent, whitespace, '+' or '-0') whose
  # value the type represents exactly: at most s non-zero fractional digits
  # for DECIMAL(p,s) ('1.010' and '10' accepted for DECIMAL(10,2), '1.005'
  # refused).
  defp exact_literal?({:decimal, scale}, value) when is_binary(value) do
    case Regex.run(~r/\A-?(0|[1-9][0-9]*)(?:\.([0-9]+))?\z/, value) do
      [_, _] ->
        not String.starts_with?(value, "-0")

      [_, _, fraction] ->
        String.trim_trailing(
          binary_part(
            fraction,
            min(scale, byte_size(fraction)),
            max(byte_size(fraction) - scale, 0)
          ),
          "0"
        ) == "" and
          not Regex.match?(~r/\A-0(\.0+)?\z/, value)

      nil ->
        false
    end
  end

  defp exact_literal?({:decimal, scale}, %Decimal{coef: coef} = value) when is_integer(coef) do
    case Selecto.DecimalText.normalize(value) do
      {:ok, %Decimal{exp: exp}} -> -exp <= scale
      :error -> false
    end
  end

  defp exact_literal?(_kind, _value), do: false

  @mysql_text_types ~w(char varchar tinytext text mediumtext longtext enum set)

  defp mysql_kind(column_types) do
    cond do
      # A view's temporal column the adapter could not prove is a base
      # column taken as is.
      "selecto_unproven_temporal" in column_types -> :unresolved
      "selecto_unproven_view_column" in column_types -> :unresolved
      Enum.all?(column_types, &(&1 == "timestamp")) -> :timestamp
      Enum.all?(column_types, &(&1 in @mysql_text_types)) -> :mysql_text
      Enum.any?(column_types, &(&1 == "timestamp" or &1 in @mysql_text_types)) -> :unresolved
      true -> :plain
    end
  end

  defp unresolved_kind(declared_type) do
    cond do
      zone_type_name(declared_type) in @temporal_types -> :unresolved
      declared_type == nil -> :unresolved
      type_class(declared_type) == :text -> :mysql_text
      type_class(declared_type) == :non_text -> :plain
      true -> :unresolved
    end
  end

  @doc false
  # Whether a computed value reads a TIMESTAMP-stored column as a value
  # (outside CASE conditions), directly or through other computed columns;
  # an unresolved column counts (fails closed)..
  def computed_reads_timestamp?(selecto, expression, visited \\ MapSet.new()) do
    expression =
      case ComputedValues.normalize(expression) do
        {:ok, normalized} -> normalized
        _ -> expression
      end

    {_conditions, fields} = value_parts(expression)

    Enum.any?(fields, fn field ->
      conf =
        try do
          Selecto.field(selecto, field)
        rescue
          _ -> nil
        end

      cond do
        MapSet.member?(visited, field) ->
          false

        match?(%{select: {:computed_value, _}}, conf) ->
          {:computed_value, inner} = conf.select
          computed_reads_timestamp?(selecto, inner, MapSet.put(visited, field))

        is_map(conf) ->
          storage_kind(
            selecto,
            field_relation(selecto, conf),
            Map.get(conf, :field) || field,
            Map.get(conf, :type)
          ) in [:timestamp, :unresolved]

        true ->
          storage_kind(selecto, nil, field, nil) in [:timestamp, :unresolved]
      end
    end)
  end

  @doc false
  def declared_type_of(relation, field), do: declared_type(relation, field)

  @doc false
  # The storage map key of a column name (case-insensitive in every
  # backend); relations are keyed exactly as the domain names them.
  def storage_key(name), do: name |> to_string() |> String.downcase()

  @doc false
  # The relation a field reads: the root's source table, or the source
  # table of the join it requires.
  def field_relation(selecto, conf) when is_map(conf) do
    join = Map.get(conf, :source_join) || Map.get(conf, :requires_join)
    config = Map.get(selecto, :config) || %{}

    case join do
      root when root in [nil, :selecto_root] ->
        get(Map.get(selecto, :domain) || %{}, :source) |> relation_table()

      join ->
        case config |> Map.get(:joins, %{}) |> Map.get(join) do
          %{source: source} when is_binary(source) or is_atom(source) -> to_string(source)
          _ -> nil
        end
    end
  end

  def field_relation(selecto, _conf),
    do: get(Map.get(selecto, :domain) || %{}, :source) |> relation_table()

  @doc false
  def relation_table(relation) when is_map(relation) do
    case get(relation, :source_table) do
      nil -> nil
      table -> to_string(table)
    end
  end

  def relation_table(_relation), do: nil

  @doc false
  # Whether a host, trusted, required or engine predicate names `field`
  # under ANY operator (ranges included): the comparisons that must not move
  # with the session's time_zone.
  def host_scope_field?(selecto, field) when is_binary(field),
    do: field in host_scope_fields(selecto)

  def host_scope_field?(_selecto, _field), do: false

  @doc false
  # Every field a host, trusted, required or engine predicate names, under
  # any operator.
  # The columns a host-named computed column reads count too: its predicate
  # body and CASE conditions decide which rows the host admits.
  def host_scope_fields(selecto) do
    filters = host_scope_filters(selecto)

    Enum.flat_map(filters, &scope_fields/1) ++
      computed_body_fields(selecto, filters, &scope_fields/1)
  end

  @doc false
  # The host, trusted, required and engine predicates of a query.
  def host_scope_filters(selecto) do
    set = Map.get(selecto, :set) || %{}
    domain = Map.get(selecto, :domain) || %{}
    context = Map.get(selecto, :tenant) || %{}

    List.wrap(get(domain, :required_filters)) ++
      List.wrap(Map.get(set, :required_filters)) ++
      List.wrap(get(context, :required_filters)) ++
      List.wrap(Map.get(set, :host_filtered)) ++ Selecto.Tenant.engine_filters(selecto)
  end

  @doc false
  def bytes_compare(column, operator, value),
    do: [
      " encode(",
      column,
      ") ",
      operator,
      " encode(CAST(",
      {:param, value},
      " AS VARCHAR)) "
    ]

  defp scope_fields([op | _] = filter) when is_atom(op) or is_binary(op),
    do: scope_fields(Selecto.Expr.normalize_filter(filter))

  defp scope_fields({:related_exists, _path}), do: []

  defp scope_fields({:related_exists, path, condition}),
    do: Enum.map(scope_fields(condition), &(to_string(path) <> "." <> &1))

  defp scope_fields({conj, filters}) when conj in [:and, :or] and is_list(filters),
    do: Enum.flat_map(filters, &scope_fields/1)

  defp scope_fields({:not, filter}), do: scope_fields(filter)

  defp scope_fields({field, _value})
       when is_binary(field) or (is_atom(field) and not is_nil(field)),
       do: [to_string(field)]

  defp scope_fields({field, _op, _value})
       when is_binary(field) or (is_atom(field) and not is_nil(field)),
       do: [to_string(field)]

  defp scope_fields(_filter), do: []

  @doc false
  # An exact, zone-independent comparison of a TIMESTAMP column:
  #
  #     CASE WHEN <col> = 0 THEN <col> <op> ? ELSE UNIX_TIMESTAMP(<col>) <op> <epoch> END
  #
  # A stored TIMESTAMP is UTC, so its epoch does not move with the session's
  # time_zone; the epoch of the bound value is computed here as UTC (the
  # session check requires UTC before every statement). A zero date
  # ('0000-00-00 00:00:00' is 0 in every zone) keeps the server's native
  # comparison, and NULL stays NULL. The expression is exact on its own, so
  # it stays exact under NOT, CASE ... ELSE, coalesce, <> and `= false`: no polarity needs tracking.
  def unix_compare(column, operator, value) do
    case epoch(value) do
      {:ok, epoch} ->
        [
          " (CASE WHEN ",
          column,
          " = 0 THEN ",
          column,
          " ",
          operator,
          " ",
          {:param, value},
          " ELSE UNIX_TIMESTAMP(",
          column,
          ") ",
          operator,
          " ",
          {:param, epoch},
          " END) "
        ]

      :error ->
        refuse(
          :timestamp_value,
          "a scope comparison on a TIMESTAMP column needs a date or time value"
        )
    end
  end

  @doc false
  def refuse(reason, message),
    do: raise(Selecto.Builder.ScopeRefusal, message: message, reason: reason)

  @doc false
  def binary_compare(column, operator, value),
    do: [
      " CAST(CONVERT(",
      column,
      " USING utf8mb4) AS BINARY) ",
      operator,
      " CAST(",
      {:param, value},
      " AS BINARY) "
    ]

  @doc false
  def binary_like(column, operator, pattern, escape),
    do: [
      " CAST(CONVERT(",
      column,
      " USING utf8mb4) AS BINARY) ",
      operator,
      " CAST(",
      {:param, pattern},
      " AS BINARY)",
      escape,
      " "
    ]

  @doc false
  # The UNIX epoch of a temporal value read as UTC: an integer for whole
  # seconds, else a Decimal with microseconds.
  def epoch(%DateTime{} = value), do: {:ok, micro_epoch(DateTime.to_unix(value, :microsecond))}

  def epoch(%NaiveDateTime{} = value), do: value |> DateTime.from_naive!("Etc/UTC") |> epoch()

  def epoch(%Date{} = value), do: value |> NaiveDateTime.new!(~T[00:00:00]) |> epoch()

  def epoch(value) when is_binary(value) do
    text = String.trim(value)

    with {:error, _} <- datetime(text),
         {:error, _} <- NaiveDateTime.from_iso8601(text),
         {:error, _} <- Date.from_iso8601(text) do
      :error
    else
      {:ok, parsed} -> epoch(parsed)
    end
  end

  def epoch(_value), do: :error

  defp datetime(text) do
    case DateTime.from_iso8601(text) do
      {:ok, parsed, _offset} -> {:ok, parsed}
      error -> error
    end
  end

  defp micro_epoch(microseconds) do
    if rem(microseconds, 1_000_000) == 0,
      do: div(microseconds, 1_000_000),
      else: Decimal.div(Decimal.new(microseconds), Decimal.new(1_000_000))
  end

  defp zone_type_name(nil), do: nil

  defp zone_type_name(type) when is_atom(type) or is_binary(type),
    do: type |> to_string() |> String.downcase() |> String.trim()

  defp zone_type_name(_type), do: nil

  @doc false
  def enabled?(%{adapter: adapter}) when is_atom(adapter) and not is_nil(adapter),
    do: AdapterSupport.supports_feature?(adapter, @feature)

  def enabled?(_selecto), do: false

  @doc false
  # The query's adapter's form of a mode computed from declared types (see the
  # module comment). Every mode passed to eq/3, in_list/3, in_subquery/4 and
  # bytes/2 for a query goes through here. It is idempotent, and on MySQL and
  # MariaDB returns the mode unchanged.
  def dialect_mode(_selecto, mode)
      when mode in [
             false,
             :sqlite,
             :mssql,
             :mssql_guarded,
             :postgresql,
             :postgresql_guarded,
             :duckdb
           ],
      do: mode

  def dialect_mode(selecto, mode) when mode in [true, :bytes, :server] do
    case AdapterSupport.adapter_name(Map.get(selecto, :adapter)) do
      :sqlite -> :sqlite
      :mssql -> if mode == true, do: :mssql, else: :mssql_guarded
      native when native in [:postgresql, :duckdb] and mode == :bytes -> false
      :postgresql -> if mode == true, do: :postgresql, else: :postgresql_guarded
      :duckdb -> :duckdb
      _ -> mode
    end
  end

  @doc false
  # The mode of a predicate's comparison (!= and :not_in with `negated?`). On PostgreSQL
  # and DuckDB these once followed the collation, and a negation still does: there the
  # exact form would admit the rows that only the collation finds equal, and a limit of
  # the host may only get narrower.
  def narrowing(mode, negated?) when mode in [:postgresql, :postgresql_guarded, :duckdb] do
    sense = Process.get(@sense_key, :admits)
    if sense == if(negated?, do: :refuses, else: :admits), do: mode, else: false
  end

  def narrowing(mode, _negated?), do: mode

  @doc false
  # The mode a column named `name` takes on this query (false when plain).
  def column?(selecto, name) when is_atom(name) and not is_nil(name),
    do: column?(selecto, Atom.to_string(name))

  def column?(selecto, name) when is_binary(name) do
    enabled?(selecto) and
      dialect_mode(selecto, exact_name?(Map.get(selecto, :domain), name))
  end

  def column?(_selecto, _name), do: false

  @doc false
  # The mode of a tenant/site column named `name` of `domain`, by its declared
  # types (false when it is not a tenant/site column or compares exactly).
  def exact_name?(domain, name) when is_map(domain) and is_binary(name) do
    name in tenant_names(domain) and name_mode(domain, name)
  end

  def exact_name?(_domain, _name), do: false

  @doc false
  # Whether `name` is a tenant or site column the domain declares, whatever
  # its type.
  def tenant_name?(domain, name) when is_map(domain) and (is_binary(name) or is_atom(name)),
    do: to_string(name) in tenant_names(domain)

  def tenant_name?(_domain, _name), do: false

  @doc false
  # The mode of a column pair (a join key pair) when either column is a
  # tenant/site column: the strongest of both columns' own modes by their
  # declared types across the domain, so an INT tenant paired with a VARCHAR
  # key compares by bytes rather than numerically (ADDENDUM 6). false when
  # neither is a tenant/site column or both compare exactly already.
  def identity_pair(selecto, left, right) do
    domain = Map.get(selecto, :domain)

    enabled?(selecto) and is_map(domain) and
      (tenant_name?(domain, left) or tenant_name?(domain, right)) and
      dialect_mode(
        selecto,
        strongest([name_mode(domain, to_string(left)), name_mode(domain, to_string(right))])
      )
  end

  @doc false
  # Fields (as written: "org_key", "a.label") that host-installed predicates
  # compare with =, <>, !=, IN or NOT IN anywhere in their tree (through
  # AND/OR/NOT at any depth): the domain's and the query's required filters,
  # the trusted tenant context's required filters, the engine tenant
  # binding, and the filters the query held when its read boundary was
  # accepted (Selecto.Tenant.require_read_boundary/2 records them as
  # `set.host_filtered` before any request input is applied). Such a predicate decides tenant identity even on a domain that
  # declares no tenant_field (a host scope org_key = 't1', a site pin), so the
  # field compares exactly (<> as NOT of the exact equality), judged by its
  # owning relation's declared type, which reproduces PostgreSQL. The caller's
  # own filters are not host scope.
  def host_names(selecto) do
    set = Map.get(selecto, :set) || %{}
    domain = Map.get(selecto, :domain) || %{}
    context = Map.get(selecto, :tenant) || %{}

    filters =
      List.wrap(get(domain, :required_filters)) ++
        List.wrap(Map.get(set, :required_filters)) ++
        List.wrap(get(context, :required_filters)) ++
        List.wrap(Map.get(set, :host_filtered)) ++ Selecto.Tenant.engine_filters(selecto)

    (Enum.flat_map(filters, &comparison_fields/1) ++ computed_body_fields(selecto, filters))
    |> Enum.uniq()
  end

  # A computed column that a host predicate names, with any operator
  # ({"is_t1", true} included), is host scope over its expression
  # (ADDENDUM 7a): the =, <>, IN and NOT IN leaves of a computed predicate's
  # body, and of every CASE WHEN condition of a computed value, decide which
  # rows the host admits just as if the host had written them. Their fields
  # join the host names, so each leaf compares exactly by its own declared
  # type. Computed columns the expression reads are followed (cycles are
  # refused at validation; the visited set only bounds the walk). A joined
  # schema's computed expression is qualified to its join at configure
  # (Selecto.Schema.Column), so "a.is_s1" widens "a.site". Caller filters on
  # a computed column add nothing.
  defp computed_body_fields(selecto, filters, collect \\ &comparison_fields/1) do
    columns =
      case Map.get(Provenance.declared_body(selecto), :config) do
        %{columns: columns} when is_map(columns) -> columns
        _ -> %{}
      end

    if columns == %{} do
      []
    else
      filters
      |> Enum.flat_map(&referenced_fields/1)
      |> expand_computed(columns, %{}, [], collect)
    end
  end

  @spec expand_computed(list(), map(), map(), list(), (term() -> list())) :: list()
  defp expand_computed([], _columns, _visited, acc, _collect), do: acc

  defp expand_computed([name | rest], columns, visited, acc, collect) do
    if Map.has_key?(visited, name) do
      expand_computed(rest, columns, visited, acc, collect)
    else
      visited = Map.put(visited, name, true)

      case computed_body(columns, name) do
        nil ->
          expand_computed(rest, columns, visited, acc, collect)

        {:predicate, body} ->
          expand_computed(
            referenced_fields(body) ++ rest,
            columns,
            visited,
            acc ++ collect.(body),
            collect
          )

        {:value, conditions, fields} ->
          expand_computed(
            Enum.flat_map(conditions, &referenced_fields/1) ++ fields ++ rest,
            columns,
            visited,
            acc ++ Enum.flat_map(conditions, collect),
            collect
          )
      end
    end
  end

  defp computed_body(columns, name) do
    conf =
      Map.get(columns, name) ||
        try do
          Map.get(columns, String.to_existing_atom(name))
        rescue
          ArgumentError -> nil
        end

    case conf do
      %{select: {:computed_predicate, expression}} ->
        {:predicate, ComputedPredicates.to_filter(expression)}

      %{select: {:computed_value, expression}} ->
        expression =
          case ComputedValues.normalize(expression) do
            {:ok, normalized} -> normalized
            _ -> expression
          end

        {conditions, fields} = value_parts(expression)
        {:value, conditions, fields}

      _ ->
        nil
    end
  end

  # A computed value's comparison conditions (CASE WHEN filters, at any
  # depth) and the fields it reads (other computed columns among them).
  # The comparisons the WHEN conditions hold decide which value a row takes,
  # so under a host predicate they are host scope too (ADDENDUM 7a).
  defp value_parts([tag | branches]) when tag in [:case, "case"] do
    Enum.reduce(branches, {[], []}, fn
      [else_tag, value], {conditions, fields} when else_tag in [:else, "else"] ->
        {c, f} = value_parts(value)
        {conditions ++ c, fields ++ f}

      [condition, value], {conditions, fields} ->
        {c, f} = value_parts(value)

        {conditions ++
           [ComputedPredicates.to_filter(condition)] ++ c, fields ++ f}

      _other, acc ->
        acc
    end)
  end

  defp value_parts([tag, path])
       when tag in [:field, "field"] and (is_binary(path) or is_atom(path)),
       do: {[], [to_string(path)]}

  defp value_parts([tag | _]) when tag in [:literal, "literal"], do: {[], []}

  defp value_parts([tag, path, _segments]) when tag in [:json_text, "json_text"],
    do: {[], [to_string(path)]}

  defp value_parts([op | arguments]) when is_atom(op) or is_binary(op) do
    Enum.reduce(arguments, {[], []}, fn argument, {conditions, fields} ->
      {c, f} = value_parts(argument)
      {conditions ++ c, fields ++ f}
    end)
  end

  defp value_parts(_expression), do: {[], []}

  # Every field a filter tree names, whatever the operator.
  defp referenced_fields([op | _] = filter) when is_atom(op) or is_binary(op),
    do: referenced_fields(Selecto.Expr.normalize_filter(filter))

  defp referenced_fields({:related_exists, _path}), do: []

  defp referenced_fields({:related_exists, path, condition}),
    do: Enum.map(referenced_fields(condition), &(to_string(path) <> "." <> &1))

  defp referenced_fields({conj, filters}) when conj in [:and, :or] and is_list(filters),
    do: Enum.flat_map(filters, &referenced_fields/1)

  defp referenced_fields({:not, filter}), do: referenced_fields(filter)

  defp referenced_fields({field}) when is_binary(field) or (is_atom(field) and not is_nil(field)),
    do: [to_string(field)]

  defp referenced_fields({field, value})
       when is_binary(field) or (is_atom(field) and not is_nil(field) and field not in [:exists]),
       do: [to_string(field) | ref_field(value)]

  defp referenced_fields({field, _op, _value})
       when is_binary(field) or (is_atom(field) and not is_nil(field) and field not in [:exists]),
       do: [to_string(field)]

  defp referenced_fields(_filter), do: []

  defp ref_field({:ref, field}) when is_binary(field) or is_atom(field), do: [to_string(field)]

  defp ref_field({_op, {:ref, field}}) when is_binary(field) or is_atom(field),
    do: [to_string(field)]

  defp ref_field(_value), do: []

  @doc false
  # The fields an equality-family comparison (=, <>, !=, IN, NOT IN) names
  # anywhere in a Selecto filter tree.
  def comparison_fields([op | _] = filter) when is_atom(op) or is_binary(op),
    do: comparison_fields(Selecto.Expr.normalize_filter(filter))

  def comparison_fields({:related_exists, _path}), do: []

  def comparison_fields({:related_exists, path, condition}),
    do: Enum.map(comparison_fields(condition), &(to_string(path) <> "." <> &1))

  def comparison_fields({conj, filters}) when conj in [:and, :or] and is_list(filters),
    do: Enum.flat_map(filters, &comparison_fields/1)

  def comparison_fields({:not, filter}), do: comparison_fields(filter)

  def comparison_fields({field, value})
      when is_binary(field) or (is_atom(field) and not is_nil(field)) do
    if equality_value?(value), do: [to_string(field)], else: []
  end

  def comparison_fields({field, op, {:subquery, agg, _query}})
      when (is_binary(field) or is_atom(field)) and agg in [:any, :all],
      do: comparison_fields({field, {op, nil}})

  def comparison_fields({field, op, {:subquery, agg, query, _params}}),
    do: comparison_fields({field, op, {:subquery, agg, query}})

  def comparison_fields({field, op, value})
      when (is_binary(field) or is_atom(field)) and op in [:in, "in", :not_in, "not_in"] and
             is_list(value),
      do: [to_string(field)]

  def comparison_fields(_filter), do: []

  @equality_ops [
    :eq,
    :=,
    "=",
    "eq",
    :ne,
    :!=,
    "!=",
    "<>",
    "ne",
    "neq",
    :neq,
    :in,
    "in",
    :not_in,
    "not_in"
  ]

  defp equality_value?({op, _value}) when op in @equality_ops, do: true
  defp equality_value?({:ref, _field}), do: true
  defp equality_value?({:subquery, :in, _query}), do: true
  defp equality_value?({:subquery, :in, _query, _params}), do: true

  defp equality_value?(value) when is_binary(value) or is_number(value) or is_list(value),
    do: true

  defp equality_value?(_value), do: false

  @doc false
  # The mode of a column named `name` that a host predicate names, by its
  # declared types (an undeclared name is text).
  def host_mode(selecto, name) when is_binary(name), do: name in host_names(selecto)

  def host_mode(_selecto, _name), do: false

  @doc false
  # Text that a set operation compares by its bytes: under a collation of the bytes, which
  # keeps the type. SQL Server ignores trailing spaces under every collation.
  def exact_text(sql, mode, _query) when mode in [:postgresql, :postgresql_guarded],
    do: postgres(:exact_text, [sql])

  def exact_text(sql, :sqlite, _query), do: ["(", sql, " COLLATE BINARY)"]
  def exact_text(sql, :duckdb, _query), do: ["decode(encode(CAST(", sql, " AS VARCHAR)))"]

  def exact_text(_sql, mode, query) when mode in [:mssql, :mssql_guarded] do
    ScopeRefusal.missing_tenant!(
      "SQL Server cannot compare the tenants of a set operation exactly: bind one tenant to " <>
        "every operand",
      %{domain: Map.get(query.domain, :name)}
    )
  end

  def exact_text(sql, _mode, query) do
    collation =
      if Selecto.AdapterSupport.adapter_name(query.adapter) == :mariadb,
        do: "utf8mb4_nopad_bin",
        else: "utf8mb4_0900_bin"

    ["CONVERT(", sql, " USING utf8mb4) COLLATE ", collation]
  end

  @doc false
  # The strongest of several modes: converting beats bytes beats plain.
  def strongest(modes) do
    cond do
      Enum.any?(modes, &(&1 == true)) -> true
      Enum.any?(modes, &(&1 == :sqlite)) -> :sqlite
      Enum.any?(modes, &(&1 == :postgresql_guarded)) -> :postgresql_guarded
      Enum.any?(modes, &(&1 == :postgresql)) -> :postgresql
      Enum.any?(modes, &(&1 == :duckdb)) -> :duckdb
      Enum.any?(modes, &(&1 == :mssql)) -> :mssql
      Enum.any?(modes, &(&1 == :mssql_guarded)) -> :mssql_guarded
      Enum.any?(modes, &(&1 == :server)) -> :server
      Enum.any?(modes, &(&1 == :bytes)) -> :bytes
      true -> false
    end
  end

  @doc false
  # `left = right`, exact when `exact?`. A column side is converted to utf8mb4
  # before its bytes are compared: CAST(col AS BINARY) alone would compare the
  # column's own charset bytes, so a utf16, ucs2, utf32 or latin1 tenant column
  # would never equal the utf8mb4 bound value. A bound value (`{:param, _}` or
  # `?`) is already utf8mb4.
  # `:server` (an undeclared column) lets the server decide: a column whose
  # collation is 'binary' (numeric, temporal, binary types) compares plainly,
  # a text column by its utf8mb4 bytes.
  def eq(left, right, :server),
    do: [
      "(",
      left,
      " = ",
      right,
      " AND (",
      binary_collation(left, right),
      " OR ",
      bytes(left, true),
      " = ",
      bytes(right, true),
      "))"
    ]

  def eq(left, right, mode) when mode in [true, :bytes],
    do: ["(", left, " = ", right, " AND ", bytes(left, mode), " = ", bytes(right, mode), ")"]

  def eq(left, right, :sqlite) do
    [
      "(",
      left,
      " = ",
      right,
      " AND ",
      bytes(left, :sqlite),
      " = ",
      sqlite_value(left, right),
      ")"
    ]
  end

  def eq(left, right, :mssql),
    do: ["(", left, " = ", right, " AND ", mssql_bytes(left), " = ", mssql_bytes(right), ")"]

  def eq(left, right, :mssql_guarded) do
    if native_value?(right),
      do: [left, " = ", right],
      else: ["(", left, " = ", right, " AND ", mssql_guarded(left, right), ")"]
  end

  def eq(left, right, mode) when mode in [:postgresql, :postgresql_guarded, :duckdb],
    do: ["(", left, " = ", right, " AND ", same_bytes(left, again(left, right), mode), ")"]

  def eq(left, right, _exact?), do: [left, " = ", right]

  @doc false
  # That `left` and `right`, which compare as equal, have the same bytes, in SQL of
  # PostgreSQL or DuckDB. The adapters' writes use it too.
  def same_bytes(left, right, :postgresql), do: postgres(:same_bytes, [left, right])

  def same_bytes(left, right, :postgresql_guarded),
    do: ["(", same_number(left), " OR ", same_bytes(left, right, :postgresql), ")"]

  def same_bytes(left, right, :duckdb) do
    [
      "((",
      no_collation(left),
      " AND ",
      no_collation(right),
      ") OR ",
      bytes(left, :duckdb),
      " = ",
      bytes(right, :duckdb),
      ")"
    ]
  end

  # Equal values of these types may have different texts, such as 1 and 1.0.
  defp same_number(expression), do: postgres(:same_number, [expression])

  # These modes are selected only by a PostgreSQL adapter. Exact tenant
  # comparisons cannot fall back to ordinary, possibly case-insensitive SQL.
  defp postgres(operation, arguments) do
    renderer = Selecto.Dialect.PostgreSQL.ExactCompare

    if Code.ensure_loaded?(renderer) and
         function_exported?(renderer, operation, length(arguments)) do
      apply(renderer, operation, arguments)
    else
      ScopeRefusal.unsupported!(
        Selecto.Error.validation_error(
          "Exact tenant comparisons require an updated PostgreSQL adapter",
          %{code: :unsupported_feature, unsupported_feature: :exact_tenant_compare}
        ),
        :unsupported_feature
      )
    end
  end

  @doc false
  # same_bytes/3 for one member of a list, where `value` is the member. On PostgreSQL it is
  # true for NULL. Beside other members that would accept a value that the list finds under
  # the column's collation only, so a NULL is unknown here, as in SQL.
  def same_member(left, right, {:param, value}, mode), do: same_member(left, right, value, mode)

  def same_member(_left, _right, nil, mode) when mode in [:postgresql, :postgresql_guarded],
    do: "NULL"

  def same_member(left, right, value, mode)
      when mode in [:postgresql, :postgresql_guarded] and
             (is_struct(value) or is_tuple(value) or is_list(value)) do
    ["(", same_bytes(left, right, mode), " AND (", right, " IS NOT NULL OR NULL))"]
  end

  def same_member(left, right, _value, mode), do: same_bytes(left, right, mode)

  @doc false
  # `column = value` with the same bytes, as text, for the writes of PostgreSQL and
  # DuckDB. A numbered placeholder may stand in it twice.
  def write_equality(column, value, dialect) do
    IO.iodata_to_binary(["(#{column} = #{value} AND ", same_bytes(column, value, dialect), ")"])
  end

  @doc false
  # The tenant and site columns of a write command that a collation may decide
  # (`metadata.tenant_fields`), by their declared types.
  def write_fields(metadata) do
    types = Map.new(Map.get(metadata, :field_types) || %{}, fn {k, v} -> {to_string(k), v} end)

    for field <- List.wrap(Map.get(metadata, :tenant_fields)),
        type_mode(Map.get(types, to_string(field))) in [true, :server],
        do: to_string(field)
  end

  # DuckDB's types without a collation. Everything else, an enum included, is compared
  # as text.
  @no_collation "^((|U)(|TINY|SMALL|BIG|HUGE)INT(|EGER)|DECIMAL.*|FLOAT|DOUBLE|UUID|BOOLEAN|" <>
                  "DATE|TIME.*|INTERVAL|BLOB)$"
  defp no_collation({:param, _value}), do: "true"
  defp no_collation("$" <> _index), do: "true"
  defp no_collation("?"), do: "true"

  defp no_collation(expression),
    do: ["regexp_matches(typeof(", expression, "), '", @no_collation, "')"]

  # A bound value that a statement binds a second time takes the type of its column
  # again: PostgreSQL would take it for text, and the driver would send, for example,
  # the 16 bytes of a uuid.
  defp again(left, {:param, value} = param) when not is_struct(value, Selecto.SQL.TypedParam),
    do: ["CASE WHEN false THEN ", left, " ELSE ", param, " END"]

  defp again(_left, right), do: right

  # A bound integer compares as a number with a number and by its digits with
  # text, so an integer tenant id still finds a TEXT column's '7' (never '7 ').
  # A bound binary is text; every other side is judged by its stored class.
  defp sqlite_value(left, {:param, value} = param) do
    case bound_value(value) do
      value when is_integer(value) ->
        [
          "CASE WHEN typeof(",
          left,
          ") = 'text' THEN CAST(CAST(",
          param,
          " AS TEXT) AS BLOB) ELSE ",
          param,
          " END"
        ]

      _other ->
        bytes(param, :sqlite)
    end
  end

  defp sqlite_value(_left, right), do: bytes(right, :sqlite)

  defp bound_value(%Selecto.SQL.TypedParam{value: value}), do: value
  defp bound_value(value), do: value

  # Values whose type makes SQL Server compare natively: bound to a guarded
  # column, their text form (2024-01-01 00:00:00.0000000, 7.0) says nothing
  # about the column's own. So do 16 bytes that are no text: a raw UUID, which
  # is how a filter on a :uuid column binds here.
  defp native_value?({:param, value}) do
    case bound_value(value) do
      value when is_float(value) or is_boolean(value) -> true
      <<_::128>> = value -> not String.valid?(value)
      %struct{} -> struct in [Decimal, Date, Time, NaiveDateTime, DateTime]
      _other -> false
    end
  end

  defp native_value?(_expression), do: false

  defp mssql_bytes(expression),
    do: ["CAST(CAST(", expression, " AS NVARCHAR(MAX)) + N'#' AS VARBINARY(MAX))"]

  # A UNIQUEIDENTIFIER is 16 bytes and 36 characters of text. No text value is
  # both, so a text column never reaches the case-insensitive branch.
  defp mssql_guarded(left, right) do
    [
      "(",
      mssql_bytes(left),
      " = ",
      mssql_bytes(right),
      " OR ((",
      mssql_uuid(left),
      " OR ",
      mssql_uuid(right),
      ") AND ",
      mssql_bytes(mssql_upper(left)),
      " = ",
      mssql_bytes(mssql_upper(right)),
      "))"
    ]
  end

  defp mssql_upper(expression), do: ["UPPER(CAST(", expression, " AS NVARCHAR(MAX)))"]

  defp mssql_uuid(expression),
    do: [
      "(DATALENGTH(",
      expression,
      ") = 16 AND DATALENGTH(CAST(",
      expression,
      " AS NVARCHAR(MAX))) = 72)"
    ]

  # A bound value takes the column's comparison; a column pair is plain only
  # when both sides have a 'binary' collation.
  defp binary_collation(left, right) when right == "?" or is_tuple(right),
    do: ["COLLATION(", left, ") = 'binary'"]

  defp binary_collation(left, right),
    do: ["(COLLATION(", left, ") = 'binary' AND COLLATION(", right, ") = 'binary')"]

  @doc false
  # `left IN (values)` for parameter markers or rendered values, exact when
  # `exact?`: `left IN (v, ...) AND <bytes(left)> IN (<bytes(v)>, ...)`.
  def in_list(left, values, :server) do
    plain = Enum.intersperse(values, ", ")
    cast = values |> Enum.map(&bytes(&1, true)) |> Enum.intersperse(", ")

    [
      "(",
      left,
      " IN (",
      plain,
      ") AND (COLLATION(",
      left,
      ") = 'binary' OR ",
      bytes(left, true),
      " IN (",
      cast,
      ")))"
    ]
  end

  def in_list(left, values, mode) when mode in [true, :bytes] do
    plain = Enum.intersperse(values, ", ")
    cast = values |> Enum.map(&bytes(&1, mode)) |> Enum.intersperse(", ")
    ["(", left, " IN (", plain, ") AND ", bytes(left, mode), " IN (", cast, "))"]
  end

  # One exact equality per value: a guarded value carries its own conditions,
  # and an OR of equalities has the NULL semantics of IN.
  def in_list(left, values, mode) when mode in [:sqlite, :mssql, :mssql_guarded],
    do: ["(", values |> Enum.map(&eq(left, &1, mode)) |> Enum.intersperse(" OR "), ")"]

  def in_list(left, values, mode) when mode in [:postgresql, :postgresql_guarded, :duckdb],
    do: native_list(left, values, mode)

  def in_list(left, values, _exact?),
    do: [left, " IN (", Enum.intersperse(values, ", "), ")"]

  defp native_list(left, values, mode) do
    same = Enum.map(values, &same_member(left, again(left, &1), &1, mode))

    [
      "(",
      left,
      " IN (",
      Enum.intersperse(values, ", "),
      ") AND (",
      Enum.intersperse(same, " OR "),
      "))"
    ]
  end

  @doc false
  # `left IN <subquery>` (fragments include their parentheses), exact when
  # `exact?`: `left IN <plain> AND <bytes(left)> IN <bytes_subquery>`, where
  # `bytes_subquery` selects the utf8mb4 bytes of the subquery's single
  # column (see bytes_subquery/2). Both fragments bind their parameter
  # markers in SQL-text order.
  def in_subquery(left, plain, bytes_subquery, :server),
    do: [
      "(",
      left,
      " IN ",
      plain,
      " AND (COLLATION(",
      left,
      ") = 'binary' OR ",
      bytes(left, true),
      " IN ",
      bytes_subquery,
      "))"
    ]

  def in_subquery(left, plain, bytes_subquery, mode) when mode in [true, :bytes],
    do: ["(", left, " IN ", plain, " AND ", bytes(left, mode), " IN ", bytes_subquery, ")"]

  # SQLite and SQL Server name the subquery's column themselves, so the byte
  # subquery is built from the plain one, prebuilt or not.
  def in_subquery(left, plain, _bytes_subquery, :sqlite) do
    [
      "(",
      left,
      " IN ",
      plain,
      " AND ",
      bytes(left, :sqlite),
      " IN (WITH selecto_exact(value) AS ",
      plain,
      " SELECT ",
      bytes("selecto_exact.value", :sqlite),
      " FROM selecto_exact))"
    ]
  end

  def in_subquery(left, plain, _bytes_subquery, mode) when mode in [:mssql, :mssql_guarded] do
    value = "selecto_exact.value"

    exact = [
      mssql_bytes(left),
      " IN (SELECT ",
      mssql_bytes(value),
      " FROM ",
      plain,
      " AS selecto_exact(value))"
    ]

    exact =
      if mode == :mssql,
        do: exact,
        else: [
          "(",
          exact,
          " OR (",
          mssql_uuid(left),
          " AND ",
          mssql_bytes(mssql_upper(left)),
          " IN (SELECT ",
          mssql_bytes(mssql_upper(value)),
          " FROM ",
          plain,
          " AS selecto_exact(value))))"
        ]

    ["(", left, " IN ", plain, " AND ", exact, ")"]
  end

  def in_subquery(left, plain, _bytes_subquery, mode)
      when mode in [:postgresql, :postgresql_guarded, :duckdb],
      do: native_subquery(left, plain, mode)

  def in_subquery(left, plain, _bytes_subquery, _exact?), do: [left, " IN ", plain]

  defp native_subquery(left, plain, mode) do
    [
      "(",
      left,
      " IN ",
      plain,
      " AND (",
      if(mode == :postgresql_guarded, do: [same_number(left), " OR "], else: []),
      bytes(left, mode),
      " IN (SELECT ",
      bytes("selecto_exact.value", mode),
      " FROM ",
      plain,
      " AS selecto_exact(value))))"
    ]
  end

  @doc false
  # A subquery fragment selecting the utf8mb4 bytes of `column` of the derived
  # table built from `subquery` (iodata with its own parentheses).
  def bytes_subquery(subquery, column, mode \\ true)

  def bytes_subquery(subquery, _column, mode)
      when mode in [:postgresql, :postgresql_guarded, :duckdb],
      do: [
        "(SELECT ",
        bytes("selecto_exact.value", mode),
        " FROM ",
        subquery,
        " AS selecto_exact(value))"
      ]

  def bytes_subquery(subquery, column, mode),
    do: [
      "(SELECT ",
      bytes(["`selecto_exact`.`", column, "`"], mode),
      " FROM ",
      subquery,
      " AS `selecto_exact`)"
    ]

  @doc false
  # `expression` in the order of its bytes, whatever the collation of the column.
  def spelling(expression, :sqlite), do: ["(", expression, " COLLATE BINARY)"]

  def spelling(expression, :mysql),
    do: ["CAST(CONVERT(", expression, " USING utf8mb4) AS BINARY)"]

  # Beside a COUNT(DISTINCT), the window over a MIN of binary or HEX text is NULL.
  def spelling(expression, :mariadb),
    do: ["CONVERT(", expression, " USING utf8mb4) COLLATE utf8mb4_nopad_bin"]

  def spelling(expression, :postgresql), do: ["(CAST(", expression, ~s| AS TEXT) COLLATE "C")|]

  def spelling(expression, :duckdb),
    do: ["(CAST(", expression, " AS VARCHAR) COLLATE posix)"]

  def spelling(expression, _name), do: expression

  @doc false
  # The text of a value that `spelling/2` gave.
  def spelled(expression, :mysql),
    do: ["CONVERT(", expression, " USING utf8mb4)"]

  def spelled(expression, _name), do: expression

  @doc false
  # The utf8mb4 bytes of a column expression or a bound value.
  # With `:bytes` a column's stored bytes are taken as they are.
  def bytes(expression, mode \\ true)

  def bytes({:param, value} = param, :sqlite) do
    case bound_value(value) do
      value when is_binary(value) -> ["CAST(", param, " AS BLOB)"]
      _other -> param
    end
  end

  def bytes(expression, :sqlite),
    do: [
      "CASE WHEN typeof(",
      expression,
      ") = 'text' THEN CAST(",
      expression,
      " AS BLOB) ELSE ",
      expression,
      " END"
    ]

  def bytes(expression, mode) when mode in [:mssql, :mssql_guarded],
    do: mssql_bytes(expression)

  def bytes(expression, mode) when mode in [:postgresql, :postgresql_guarded],
    do: postgres(:bytes, [expression])

  def bytes(expression, :duckdb), do: ["encode(CAST(", expression, " AS VARCHAR))"]

  def bytes({:param, _value} = param, _mode), do: ["CAST(", param, " AS BINARY)"]
  def bytes("?", _mode), do: "CAST(? AS BINARY)"
  def bytes(expression, :bytes), do: ["CAST(", expression, " AS BINARY)"]

  # Column against column of the same relation's type (retarget tuples): the
  # utf8mb4 bytes of a text column, an empty string for a 'binary'-collation
  # one, whose plain tuple element already decides.
  def bytes(expression, :server),
    do: [
      "IF(COLLATION(",
      expression,
      ") = 'binary', '', CAST(CONVERT(",
      expression,
      " USING utf8mb4) AS BINARY))"
    ]

  def bytes(expression, _mode), do: ["CAST(CONVERT(", expression, " USING utf8mb4) AS BINARY)"]

  @doc false
  # The mode a column named `name` takes by its declared types alone (true
  # when undeclared).
  def text_column?(domain, name) when is_map(domain) and (is_binary(name) or is_atom(name)),
    do: name_mode(domain, to_string(name))

  def text_column?(_domain, _name), do: true

  @doc false
  # Whether a scope-key pair that decides tenant identity (direct scope keys,
  # the tenant pair, root -> bridge and bridge -> target scope keys) takes the
  # exact form: on an exact-compare adapter whenever EITHER side may hold
  # text, judged by each column's own declared type in its own relation. A
  # relation or column that is not declared counts as text. Two columns both
  # declared non-text (integers, say) keep the plain comparison. Comparing an
  # INT tenant with a VARCHAR scope plainly is numeric on MySQL, so '07',
  # '7 ' and '7e0' would all equal 7.
  def pair?(selecto, {left_relation, left_field}, {right_relation, right_field}) do
    enabled?(selecto) and
      dialect_mode(
        selecto,
        strongest([
          type_mode(declared_type(left_relation, left_field)),
          type_mode(declared_type(right_relation, right_field))
        ])
      )
  end

  @doc false
  # The mode of one column of `relation` compared with a bound value in a
  # domain-authored host predicate (an association `where` policy): by the
  # column's own declared type under the three-way classification, guarded
  # (:server) when the relation or column is undeclared, and at least the
  # mode a tenant/site column of that name takes. false on other adapters.
  def field_mode(selecto, relation, field) when is_atom(field) or is_binary(field) do
    enabled?(selecto) and
      strongest([
        dialect_mode(selecto, type_mode(declared_type(relation, field))),
        column?(selecto, field)
      ])
  end

  @doc false
  # The domain relation (the root source or a schema) stored in `table`, or nil.
  def relation_for_table(%{domain: domain}, table), do: relation_for_table(domain, table)

  def relation_for_table(domain, table), do: domain |> relations_for_table(table) |> List.first()

  @doc false
  # Each of them: several may declare the same table, with other tenant fields.
  def relations_for_table(domain, table) when is_map(domain) and not is_nil(table) do
    table = to_string(table)
    domain |> relations() |> Enum.filter(&SqlName.same_table?(table_name(&1), table))
  end

  def relations_for_table(_domain, _table), do: []

  @doc false
  # The relations that declare the bridge table of a `through`. It names the table
  # without a schema, which a relation may give.
  def bridge_relations(domain, table) do
    {same, others} =
      domain |> relations() |> Enum.split_with(&(table_name(&1) == table))

    same ++ Enum.filter(others, &SqlName.same_table?(table_name(&1), table))
  end

  @doc false
  # The tenant fields the domain's relations stored in `table` declare.
  def table_tenant_fields(%{domain: domain}, table) do
    for relation <- relations(domain),
        SqlName.same_table?(table_name(relation), to_string(table)),
        field = get(relation, :tenant_field),
        uniq: true,
        do: to_string(field)
  end

  defp table_name(relation), do: to_string(get(relation, :source_table) || "")

  defp relations(domain) do
    schemas = get(domain, :schemas)
    schemas = if is_map(schemas), do: Map.values(schemas), else: []
    Enum.filter([get(domain, :source) | schemas], &is_map/1)
  end

  defp declared_type(relation, field) when is_map(relation) and not is_nil(field) do
    case column_spec(relation, to_string(field)) do
      nil -> nil
      spec -> column_type(spec)
    end
  end

  defp declared_type(_relation, _field), do: nil

  defp tenant_names(domain) do
    root = Selecto.Tenant.domain_tenant_columns(domain)

    schemas =
      case get(domain, :schemas) do
        schemas when is_map(schemas) ->
          schemas
          |> Map.values()
          |> Enum.flat_map(fn schema ->
            [get(schema, :tenant_field), write_tenant_field(schema)]
          end)

        _ ->
          []
      end

    (root ++ [write_tenant_field(domain)] ++ schemas)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&to_string/1)
    |> Enum.uniq()
  end

  defp write_tenant_field(relation) when is_map(relation) do
    tenant = relation |> get(:writes) |> get(:scope) |> get(:tenant)
    get(tenant, :field) || get(tenant, :tenant_field)
  end

  defp write_tenant_field(_relation), do: nil

  # The mode of a name across its declarations in the domain; an undeclared
  # name is text.
  defp name_mode(domain, name) do
    relations =
      [get(domain, :source)] ++
        case get(domain, :schemas) do
          schemas when is_map(schemas) -> Map.values(schemas)
          _ -> []
        end

    types =
      relations
      |> Enum.flat_map(fn relation ->
        case column_spec(relation, name) do
          nil -> []
          spec -> [column_type(spec)]
        end
      end)

    if types == [], do: :server, else: strongest(Enum.map(types, &type_mode/1))
  end

  defp column_spec(relation, name) when is_map(relation) do
    case get(relation, :columns) do
      columns when is_map(columns) ->
        find_column_spec(columns, name)

      _ ->
        nil
    end
  end

  defp column_spec(_relation, _name), do: nil

  defp column_type(spec) when is_map(spec), do: get(spec, :type)
  defp column_type(spec) when is_atom(spec) or is_binary(spec), do: spec
  defp column_type(_spec), do: nil

  @doc false
  # The mode of a declared column type: text, undeclared (nil) and
  # unrecognised types convert (true), UUID types compare stored bytes
  # (:bytes), and integer, decimal, binary, boolean and temporal types
  # compare exactly already (false).
  def type_mode(nil), do: :server

  def type_mode(type) do
    case type_class(type) do
      :text -> true
      :non_text -> false
      :other -> :server
    end
  end

  @doc false
  def text_type?(type), do: type_mode(type) != false

  defp type_class({:array, _type}), do: :non_text
  defp type_class({:map, _type}), do: :non_text

  defp type_class({:parameterized, {module, _params}}), do: module_class(module)
  defp type_class({:parameterized, module, _params}), do: module_class(module)

  defp type_class(type) when is_atom(type) and not is_nil(type) do
    case Atom.to_string(type) do
      "Elixir." <> _ -> module_class(type)
      name -> type_class(name)
    end
  end

  defp type_class(type) when is_binary(type) do
    name = normalize_type_name(type)

    cond do
      name in @text_types ->
        :text

      name in @non_text_types ->
        :non_text

      true ->
        :other
    end
  end

  defp type_class(_type), do: :other

  defp module_class(Ecto.Enum), do: :text
  defp module_class(_module), do: :other

  defp normalize_type_name(type) do
    type
    |> String.downcase()
    |> String.replace(~r/\s+(character\s+set|charset|collate)\s+.*$/, "")
    |> String.replace(~r/\s*\(.*\)\s*$/, "")
    |> String.trim()
    |> String.replace(~r/\s+/, "_")
  end

  defp get(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp get(_map, _key), do: nil

  defp identity_text_storage_kind(found) do
    case found do
      {:ok, column_types} ->
        if Enum.any?(column_types, &String.starts_with?(&1, "varchar")),
          do: :duck_text,
          else: :plain

      :error ->
        :plain
    end
  end

  defp validate_exact_literals!(type, values) do
    case numeric_kind(type) do
      nil ->
        :ok

      kind ->
        validate_storage_values!(values, kind, type)
    end
  end

  defp find_column_spec(columns, name) do
    Enum.find_value(columns, fn {field, spec} -> if to_string(field) == name, do: spec end)
  end

  defp validate_storage_values!(values, kind, type) do
    Enum.each(List.wrap(values), fn value ->
      unless exact_literal?(kind, value),
        do:
          refuse(
            :identity_value,
            "a scope literal is not exactly representable in the column's #{type} storage"
          )
    end)
  end
end
