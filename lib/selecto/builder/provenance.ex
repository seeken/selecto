defmodule Selecto.Builder.Provenance do
  @moduledoc false

  alias Selecto.Domain.Relations

  # What a compile saw, in the building process: whether any builder emitted
  # text it did not generate, and how many filters it compiled. Text is unsafe
  # unless proved otherwise: a builder that takes text it does not resolve
  # passes it through reference/1 or marks, and configuration is walked whole
  # (config_text?/1), so a name that is not a plain name counts wherever it
  # would land. Selecto's executor stamps a read as generated only when
  # nothing marked it. A marked read is still Selecto's statement, carrying a host
  # fragment (`selecto_raw_sql`): an adapter keeps its pin and guards and leaves the
  # text verbatim. Only text with neither mark is wholly the host's.

  @raw :selecto_builder_raw_sql
  @nodes :selecto_builder_filter_nodes

  # A dotted path of plain names can only be a column: nothing in it can
  # carry an operator or a literal.
  @name_part ~S/(?:[A-Za-z_][A-Za-z0-9_$]*|"(?:[^"]|"")+")/
  @name_path Regex.compile!("\\A" <> @name_part <> "(?:\\." <> @name_part <> ")*\\z")

  @comparison ~w(= != <> < > <= >=)

  # Join configuration that is not SQL text, or that its own builder resolves
  # or marks.
  @not_sql_text [
    :name,
    :label,
    :description,
    :display_name,
    :filters,
    :fields,
    :columns,
    :on,
    :subquery,
    :subquery_params,
    :subquery_adapter,
    :subquery_read,
    :lateral_query,
    :conditions,
    :path_separator,
    :root_path,
    :parameters,
    :parameter_values,
    :dimension,
    :metadata
  ]

  @secret :selecto_builder_generated_filter

  def mark, do: Process.put(@raw, true)

  @doc "`text` as given, marking the compile unless it is a plain name path."
  def reference(text) do
    unless name?(text), do: mark()
    text
  end

  @doc "`operator` as given, marking the compile unless it is a comparison."
  def operator(operator) do
    unless to_string(operator) in @comparison, do: mark()
    operator
  end

  @doc "Whether `text` is a dotted path of plain or quoted names."
  def name?(text)
  def name?(text) when is_atom(text), do: name?(Atom.to_string(text))

  def name?(text) when is_binary(text) or is_list(text) do
    Regex.match?(@name_path, IO.iodata_to_binary(text))
  rescue
    ArgumentError -> false
  end

  def name?(_text), do: false

  @doc """
  Whether any join or schema of `selecto` carries text that is not a plain
  name: every builder that reads such configuration interpolates it.
  """
  def config_text?(%{domain: domain} = selecto) when is_map(domain) do
    set = Map.get(selecto, :set) || %{}

    domain_text?(selecto) or
      config_joins_text?(selecto) or
      unnamed?(Map.get(set, :dynamic_joins, %{}))
  end

  def config_text?(_selecto), do: false

  @doc """
  Whether a schema or join of `domain` itself carries text that is not a
  plain name: the part of config_text?/1 that depends on the domain alone,
  answered once by `Selecto.configure/3` (kept at `config.domain_text`).
  `nil` when it cannot be answered: the read then finds out as before.
  """
  def domain_text(domain) when is_map(domain) do
    read_domain_text(domain)
  rescue
    _exception -> nil
  end

  def domain_text(_domain), do: nil

  # The answer configure kept, when the query's domain is the one it
  # configured (Selecto.Domain.Relations.indexed?/1); else the domain is read.
  defp domain_text?(%{domain: domain, config: %{domain_text: text?}} = selecto)
       when is_boolean(text?) do
    if Relations.indexed?(selecto), do: text?, else: read_domain_text(domain)
  end

  defp domain_text?(%{domain: domain}), do: read_domain_text(domain)

  defp read_domain_text(domain) do
    schemas = domain |> Map.get(:schemas, %{}) |> map_values()

    Enum.any?(schemas, &(not name?(Map.get(&1, :source_table, "t")))) or
      unnamed?(Map.get(domain, :joins, %{}))
  end

  @doc """
  Whether configured joins carry text that is not a plain name, indexed by
  the joins map identity so reads verify it with a pointer check.
  """
  def joins_text_index(joins) when is_map(joins) do
    %{joins: joins, text?: unnamed?(joins)}
  rescue
    _exception -> nil
  end

  def joins_text_index(_joins), do: nil

  defp config_joins_text?(%{
         config: %{joins: joins, joins_text: %{joins: indexed, text?: text?}}
       })
       when indexed === joins and is_boolean(text?),
       do: text?

  defp config_joins_text?(selecto),
    do: unnamed?(selecto |> Map.get(:config) |> joins())

  defp joins(%{joins: joins}), do: joins
  defp joins(_config), do: %{}

  defp map_values(map) when is_map(map), do: Map.values(map)
  defp map_values(_other), do: []

  defp unnamed?(%_{}), do: false
  defp unnamed?(map) when is_map(map) and map_size(map) == 0, do: false

  defp unnamed?(map) when is_map(map) do
    Enum.any?(map, fn {key, value} -> key not in @not_sql_text and unnamed?(value) end)
  end

  defp unnamed?(list) when is_list(list) do
    if Keyword.keyword?(list),
      do: list |> Map.new() |> unnamed?(),
      else: Enum.any?(list, &unnamed?/1)
  end

  defp unnamed?(value) when is_binary(value), do: not name?(value)
  defp unnamed?(_value), do: false

  @doc """
  A filter Selecto built itself. The wrapper carries this VM's secret, so a
  filter that reaches the public API as data cannot claim it.
  """
  # Internal selectors use the same unforgeable VM tag as generated filters.
  def internal_selector(selector), do: {:selecto_internal, secret(), selector}

  def generated_filter(filter), do: {:selecto_generated, secret(), filter}

  @doc """
  A segment filter whose values its domain fixed: it may name a redacted source
  field (segments give safe access to withheld fields). It carries the same
  secret as generated_filter/1, so filter data cannot claim it.
  """
  def domain_filter(filter), do: {:selecto_domain_filter, secret(), filter}

  @doc "`selecto` resolving its source's redacted fields, for a domain filter."
  def unredacted(%{config: %{source: source} = config} = selecto) when is_map(source),
    do: %{selecto | config: %{config | source: Map.put(source, :redact_fields, [])}}

  def unredacted(selecto), do: selecto

  @doc """
  `selecto` compiling what a column's own definition reads. The domain's author
  wrote it, so it may read the columns the domain withholds from a query, which
  `Selecto.configure/3` keeps at `config.withheld`.
  """
  def declared_body(%{config: %{withheld: %{}} = config, set: set} = selecto)
      when is_map(set) do
    # An `exists` condition in the definition may read a related row's too.
    %{
      selecto
      | config: %{unwithheld(config) | withheld: {:read_by, config}},
        set: Map.put(set, :trusted_domain_filter, true)
    }
  end

  def declared_body(selecto), do: selecto

  @doc """
  `selecto` compiling a limit that its domain, its engine or the host's code
  sets, which may be on a column that the domain withholds.
  """
  def scope(%{config: %{withheld: %{}} = config} = selecto),
    do: %{selecto | config: unwithheld(config)}

  def scope(selecto), do: selecto

  defp unwithheld(%{withheld: withheld} = config) do
    joins =
      Enum.reduce(withheld.joins, config.joins, fn {id, fields}, joins ->
        case joins do
          %{^id => join} -> %{joins | id => %{join | fields: Map.merge(join.fields, fields)}}
          _dropped -> joins
        end
      end)

    %{
      config
      | source: Map.put(config.source, :redact_fields, []),
        columns: Map.merge(config.columns, withheld.columns),
        joins: joins
    }
  end

  @doc "`selecto` as the query sees it, for a message to its caller."
  def outside_body(%{config: %{withheld: {:read_by, config}}} = selecto),
    do: %{selecto | config: config}

  def outside_body(selecto), do: selecto

  @doc "Whether `tag` is the secret of generated_filter/1."
  def generated_tag?(tag), do: tag == secret()

  defp secret do
    case :persistent_term.get(@secret, nil) do
      nil -> :global.trans({@secret, self()}, &first_secret/0, [node()])
      value -> value
    end
  end

  # Two processes may need the first secret at once, and both have to get the same one:
  # the filters and selectors of an engine keep it.
  defp first_secret do
    with nil <- :persistent_term.get(@secret, nil) do
      value = :crypto.strong_rand_bytes(16)
      :persistent_term.put(@secret, value)
      value
    end
  end

  def count_filter, do: Process.put(@nodes, Process.get(@nodes, 0) + 1)

  @doc "What has been marked and counted so far, for restore_counts/1."
  def counts, do: {Process.get(@raw, false), Process.get(@nodes, 0)}

  @doc "Forgets what was marked and counted since counts/0, by a compile that was dropped."
  def restore_counts({raw, nodes}) do
    Process.put(@raw, raw)
    Process.put(@nodes, nodes)
    :ok
  end

  @doc "Runs `fun`: `{result, marked?, filter_nodes}`, adding to any outer capture."
  def capture(fun) do
    raw = Process.get(@raw, false)
    nodes = Process.get(@nodes, 0)
    Process.put(@raw, false)
    Process.put(@nodes, 0)

    try do
      result = fun.()
      {result, Process.get(@raw, false), Process.get(@nodes, 0)}
    after
      Process.put(@raw, raw or Process.get(@raw, false))
      Process.put(@nodes, nodes + Process.get(@nodes, 0))
    end
  end

  @doc "Runs `fun`, whose text Selecto generated, without marking."
  def generated(fun) do
    raw = Process.get(@raw, false)

    try do
      fun.()
    after
      Process.put(@raw, raw)
    end
  end
end
