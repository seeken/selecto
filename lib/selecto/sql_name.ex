defmodule Selecto.SqlName do
  @moduledoc false
  # How generated SQL writes a table, column, alias or CTE name.
  #
  # An adapter opts in by defining `bare_sql_names/0` to return its own module
  # (a wrapper that only delegates the call does not inherit it). For such an
  # adapter a name is written bare when it is lower-case ASCII letters, digits
  # and underscores, does not start with a digit, and is not a keyword of
  # PostgreSQL 19, DuckDB 2.0.1 or SQLite 3.54; any other name is quoted by the
  # adapter's `quote_identifier/1`. Every other adapter quotes every name, as
  # before. The public `quote_identifier/1` of an adapter always quotes.
  #
  # Each name is checked on every compile: a byte scan and a compiled match on
  # the keyword list, with no memo.

  # Every keyword, reserved or not, of PostgreSQL 19, DuckDB 2.0.1 and
  # SQLite 3.54, one list for all three so a name looks the same on each.
  @keywords ~w(
    abort absent absolute access action add admin after aggregate all also alter always analyse
    analyze and anti any approx array as asc asensitive asof assertion assignment asymmetric at
    atomic attach attribute authorization autoincrement backward before begin between bigint
    binary bit boolean both breadth by cache call called cascade cascaded case cast catalog
    centuries century chain char character characteristics check checkpoint class close cluster
    coalesce collate collation column columns comment comments commit committed compression
    concurrently conditional configuration conflict connect connection constraint constraints
    content continue conversion copy cost create cross csv cube current current_catalog
    current_date current_role current_schema current_time current_timestamp current_user cursor
    cycle data database day days deallocate dec decade decades decimal declare default defaults
    deferrable deferred definer delete delimiter delimiters depends depth desc describe destroy
    detach dictionary disable discard disconnect distance distinct do document domain double
    drop each else empty enable encoding encrypted end enforced enum error escape event exact
    except exclude excluding exclusive execute exists explain export export_state expression
    extension extensions external extract fail false family fetch filter finalize first float
    following for force foreign format forward freeze from full function functions generated
    glob global grant granted greatest group grouping grouping_id groups handler having header
    hold hour hours identity if ignore ilike immediate immutable implicit import in include
    including increment indent index indexed indexes inherit inherits initially inline inner
    inout input insensitive insert install instead int integer intersect interval into invoker
    is isnull isolation join json json_array json_arrayagg json_exists json_object
    json_objectagg json_query json_scalar json_serialize json_table json_value keep key keys
    label lambda language large last lateral leading leakproof least left level like limit
    listen load local localtime localtimestamp location lock locked logged lsn macro map mapping
    match matched materialized maxvalue merge merge_action method microsecond microseconds
    millennia millennium millisecond milliseconds minute minutes minvalue mode month months move
    name names national natural nchar nearest nested new next nfc nfd nfkc nfkd no none
    normalize normalized not nothing notify notnull nowait null nullif nulls numeric object
    objects of off offset oids old omit on only operator option options or order ordinality
    others out outer over overlaps overlay overriding owned owner parallel parameter parser
    partial partition partitioned passing password path percent period persistent pivot
    pivot_longer pivot_wider placing plan plans policy position positional pragma preceding
    precision prepare prepared preserve primary prior privileges procedural procedure procedures
    program publication qualify quarter quarters query quote quotes raise range read real
    reassign recheck recursive ref references referencing refresh regexp register reindex
    relative release rename repack repeatable replace replica reset resource resources respect
    restart restrict return returning returns revoke right role rollback rollup routine routines
    row rows rule sample savepoint scalar schema schemas scope scroll search second seconds
    secret secure security select semi sequence sequences serializable server session
    session_user set setof sets share show similar similarity simple skip smallint snapshot some
    sorted source sql stable standalone start statement statistics stdin stdout storage stored
    strict string strip struct subscription substring summarize support symmetric sysid system
    system_user table tables tablesample tablespace target temp template temporary text then
    ties time timestamp to trailing transaction transform treat trigger trim true truncate
    trusted try_cast tuple type types uescape unbounded uncommitted unconditional unencrypted
    union unique unknown unlisten unlogged unpack unpivot until update use user using vacuum
    valid validate validator value values varchar variable variadic varying verbose version view
    views virtual volatile wait week weeks when where whitespace window with within without work
    wrapper write xml xmlattributes xmlconcat xmlelement xmlexists xmlforest xmlnamespaces
    xmlparse xmlpi xmlroot xmlserialize xmltable year years yes zone
  )

  @doc false
  def keywords, do: @keywords

  @doc "Whether `adapter` writes names bare where the rule allows."
  def bare_names?(adapter) when is_atom(adapter) and not is_nil(adapter) do
    # function_exported?/3 first: an adapter in use is loaded, and this runs
    # for every name of every compile.
    (function_exported?(adapter, :bare_sql_names, 0) or
       (not :erlang.module_loaded(adapter) and
          Selecto.AdapterSupport.callback_available?(adapter, :bare_sql_names, 0))) and
      adapter.bare_sql_names() == adapter
  end

  def bare_names?(_adapter), do: false

  @doc "Whether `name` may stand bare in SQL for an adapter that opts in."
  def bare?(<<first, rest::binary>> = name) when first in ?a..?z or first == ?_ do
    tail?(rest) and not keyword?(name)
  end

  def bare?(_name), do: false

  @doc """
  `name` as generated SQL writes it for `adapter`: bare when the adapter opts
  in and the rule allows, otherwise quoted by the adapter.
  """
  def name(adapter, name) when is_binary(name) do
    if bare_names?(adapter), do: write(adapter, name), else: quote_name(adapter, name)
  end

  def name(adapter, name), do: name(adapter, to_string(name))

  @doc """
  The name of a table as generated SQL writes it: `app.orders` is the table `orders` of the
  schema `app`, so each part is a name of its own.
  """
  @spec relation(module(), String.t()) :: String.t()
  def relation(adapter, name), do: parts(name, &name(adapter, &1))

  @doc "The name of a table with `write` applied to each of its parts."
  @spec parts(String.t(), (String.t() -> String.t())) :: String.t()
  def parts(name, write) do
    case :binary.split(name, ".", [:global]) do
      [name] -> write.(name)
      parts -> Enum.map_join(parts, ".", write)
    end
  end

  @doc "Whether a name is that of a table, alone or after its schema and its database."
  @spec relation?(String.t()) :: boolean()
  def relation?(name) do
    parts = :binary.split(name, ".", [:global])
    length(parts) <= 3 and Enum.all?(parts, &(String.trim(&1) != ""))
  end

  @doc """
  `name` as generated SQL writes it for `adapter`, which opts in (see
  `bare_names?/1`): bare when the rule allows, otherwise quoted by the
  adapter's `quote_identifier/1`, a required callback.
  """
  def write(adapter, name) when is_binary(name) do
    if bare?(name), do: name, else: adapter.quote_identifier(name)
  end

  @doc "`name` quoted by `adapter`, or in double quotes when it has no quoting."
  def quote_name(adapter, name) when is_binary(name) do
    if Selecto.AdapterSupport.callback_available?(adapter, :quote_identifier, 1),
      do: adapter.quote_identifier(name),
      else: "\"" <> String.replace(name, "\"", "\"\"") <> "\""
  end

  @doc false
  # Whether two table names may be those of one table. A name without its database schema
  # may stand for the table in any schema.
  @spec same_table?(String.t(), String.t()) :: boolean()
  def same_table?(one, other) when is_binary(one) and is_binary(other) do
    one == other or String.ends_with?(one, "." <> other) or
      String.ends_with?(other, "." <> one)
  end

  defp tail?(<<char, rest::binary>>)
       when char in ?a..?z or char in ?0..?9 or char == ?_,
       do: tail?(rest)

  defp tail?(<<>>), do: true
  defp tail?(_rest), do: false

  for word <- @keywords do
    defp keyword?(unquote(word)), do: true
  end

  defp keyword?(_name), do: false
end
