defmodule SelectoTest.OwnedPairingCases do
  @moduledoc """
  An order does not show another tenant's item through its lines, which have no tenant
  of their own. The cases are data, the same in every runtime.

  A module that uses this gives `%{db: %{adapter: adapter, connection: connection}}` in its
  setup, on a database or schema of its own. `without:` lists the forms that the adapter
  refuses with `:unsupported_feature`.
  """

  alias Selecto.Expr

  @file_name Path.expand("../fixtures/owned_pairing_cases.json", __DIR__)
  @external_resource @file_name
  %{"groups" => groups, "limits" => limits} = @file_name |> File.read!() |> Jason.decode!()
  @groups groups
  @limits limits

  def groups, do: @groups

  defmacro __using__(options) do
    quote do
      @without unquote(options[:without] || [])

      import ExUnit.Assertions

      @moduletag :capture_log

      for {group, group_index} <- Enum.with_index(SelectoTest.OwnedPairingCases.groups()),
          {item, index} <- Enum.with_index(group["cases"]),
          refused = get_in(item, ["refused", "elixir"]) || get_in(item, ["refused", "*"]) || %{},
          tenant <- Enum.uniq(Map.keys(item["rows"]) ++ Map.keys(refused)) do
        @tag group: group_index, item: index, tenant: tenant, refused: refused[tenant]
        @tag without: @without
        test "#{group["name"]}, #{item["name"]}, tenant #{tenant}", context do
          SelectoTest.OwnedPairingCases.check(context)
        end
      end
    end
  end

  import ExUnit.Assertions

  @doc false
  def check(%{db: %{adapter: adapter, connection: db}} = context) do
    group = Enum.at(@groups, context.group)
    item = Enum.at(group["cases"], context.item)

    for sql <- group["setup"], do: assert({:ok, _} = adapter.execute(db, sql, [], []))

    case answer(group, item, context.tenant, adapter, db) do
      # A variant is a right or full join, which some databases do not have.
      {:error, %{details: %{reason: :unsupported_feature}}} ->
        assert item["variant"] != nil or item["form"] in context.without

      {:error, %{details: %{code: code}}} ->
        assert context.refused == to_string(code)

      answer when context.refused == nil ->
        assert {:ok, {rows, _columns, _aliases}} = answer
        rows = rows |> Enum.map(&plain(item["form"], &1)) |> Enum.sort()
        assert Enum.sort(item["rows"][context.tenant]) == rows

      answer ->
        assert {:refused, context.refused} == answer
    end
  end

  @doc false
  def answer(group, item, tenant, adapter, db) do
    case domain(group, item["variant"], tenant) do
      {:error, code} ->
        {:refused, code}

      {:ok, domain} ->
        domain
        |> Selecto.configure!(db, adapter: adapter)
        |> then(&if(id = @limits[tenant]["tenant"], do: Selecto.with_tenant(&1, id), else: &1))
        |> then(
          &Enum.reduce(item["where"] || %{}, &1, fn at, query -> Selecto.filter(query, at) end)
        )
        |> then(&form(item["form"], &1))
        |> Selecto.execute()
    end
  rescue
    error in Selecto.PolicyViolation -> {:refused, to_string(error.type)}
    error in Selecto.Retarget.Error -> {:refused, to_string(error.code)}
    error in ArgumentError -> {:refused, error.message |> String.split(":") |> hd()}
  end

  defp domain(group, variant, tenant) do
    document =
      Enum.reduce(group["variants"][variant] || [], group["domain"], fn [path, value], document ->
        put_in(document, path, value)
      end)

    case document |> Jason.encode!() |> Selecto.Domain.load_json() do
      {:ok, domain} ->
        domain =
          domain
          |> normalize_computed_where()
          |> then(fn d ->
            case @limits[tenant]["filter"] do
              nil -> d
              filter -> Map.put(d, :required_filters, Enum.to_list(filter))
            end
          end)

        {:ok, domain}

      {:error, %Selecto.Error{details: %{errors: [%{code: code} | _]}}} ->
        {:error, to_string(code)}

      {:error, %Selecto.Error{code: code}} ->
        {:error, to_string(code)}
    end
  end

  # V3.Compile passes Domain v3 `computed.where` (a list of filters) verbatim, while
  # Selecto.AssociationAggregate expects a single filter AST.
  defp normalize_computed_where(domain) do
    domain
    |> Map.update!(:source, &normalize_rel_computed_where/1)
    |> Map.update!(:schemas, fn schemas ->
      Map.new(schemas, fn {k, rel} -> {k, normalize_rel_computed_where(rel)} end)
    end)
  end

  defp normalize_rel_computed_where(rel) do
    Map.update!(rel, :columns, fn cols ->
      Map.new(cols, fn
        {cname, %{computed: %{"where" => [single]} = comp} = col} when is_list(single) ->
          {cname, %{col | computed: %{comp | "where" => single}}}

        {cname, %{computed: %{"where" => many} = comp} = col} when is_list(many) and many != [] ->
          {cname, %{col | computed: %{comp | "where" => ["and", many]}}}

        other ->
          other
      end)
    end)
  end

  defp form("joined", query), do: Selecto.select(query, ["lines.item.name"])
  defp form("joined two", query), do: Selecto.select(query, ["lines.parts.item.name"])
  defp form("joined filter", query), do: ids(query, {"lines.item.name", "theirs"})
  defp form("computed count", query), do: Selecto.select(query, ["their_lines"])
  defp form("joined aggregate", query), do: Selecto.select(query, [{:max, "lines.item.name"}])
  defp form("exists", query), do: ids(query, theirs("lines.item"))

  defp form("exists in exists", query),
    do: ids(query, Expr.related_exists("lines", theirs("item")))

  defp form("exists on a joined field", query),
    do: ids(query, Expr.related_exists("lines", {"item.name", "theirs"}))

  defp form("exists two", query), do: ids(query, theirs("lines.parts.item"))
  defp form("not exists", query), do: ids(query, {:not, theirs("lines.item")})

  defp form("collection", query) do
    item = collection("item", ["lines", "item"], ["name"])
    collect(query, Map.put(collection("lines", ["lines"], ["id"]), :nested, [item]))
  end

  defp form("collection two", query) do
    item = collection("item", ["lines", "parts", "item"], ["name"])
    parts = Map.put(collection("parts", ["lines", "parts"], ["id"]), :nested, [item])
    collect(query, Map.put(collection("lines", ["lines"], ["id"]), :nested, [parts]))
  end

  defp form("retarget item", query),
    do: query |> Selecto.retarget("lines.item") |> Selecto.select(["name"])

  defp form("retarget item two", query),
    do: query |> Selecto.retarget("lines.parts.item") |> Selecto.select(["name"])

  defp form("retarget lines, joined", query),
    do: query |> Selecto.retarget("lines") |> Selecto.select(["id", "item.name"])

  defp form("retarget lines, filter", query),
    do: query |> Selecto.retarget("lines") |> ids({"item.name", "theirs"})

  defp form("retarget lines, exists", query),
    do: query |> Selecto.retarget("lines") |> ids(theirs("item"))

  defp form("retarget lines, collection", query) do
    query |> Selecto.retarget("lines") |> collect(collection("item", ["item"], ["name"]))
  end

  defp form("retarget lines, count", query),
    do: query |> Selecto.retarget("lines") |> Selecto.select(["id", "items"])

  defp form("retarget parts, joined", query),
    do: query |> Selecto.retarget("lines.parts") |> Selecto.select(["item.name"])

  defp form("orders with items", query), do: Selecto.select(query, ["id", "lines.item.name"])
  defp form("orders with own item", query), do: Selecto.select(query, ["id", "item.name"])
  defp form("notes joined", query), do: Selecto.select(query, ["notes.name"])
  defp form("notes exists", query), do: ids(query, theirs("notes"))

  defp form("notes collection", query),
    do: collect(query, collection("notes", ["notes"], ["name"]))

  defp form("retarget notes", query),
    do: query |> Selecto.retarget("notes") |> Selecto.select(["name"])

  defp theirs(path), do: Expr.related_exists(path, {"name", "theirs"})
  defp ids(query, filter), do: query |> Selecto.filter(filter) |> Selecto.select(["id"])

  defp collect(query, collection),
    do: query |> Selecto.select(["id"]) |> Selecto.subselect([collection])

  defp collection(schema, path, fields) do
    %{
      target_schema: schema,
      join_path: path,
      fields: fields,
      format: :json_agg,
      alias: schema,
      filters: []
    }
  end

  @doc false
  # A collection of one field is a list of its values here.
  def plain("collection" <> _, [_id, json]), do: [decode(json)]
  def plain("notes collection", [_id, json]), do: [decode(json)]
  def plain("retarget lines, collection", [id, json]), do: [id, decode(json)]
  def plain(_form, row), do: row

  defp decode(json) when is_binary(json), do: json |> Jason.decode!() |> records()
  defp decode(value), do: records(value || [])

  defp records(list) when is_list(list), do: Enum.map(list, &records/1)
  defp records(%{} = map), do: Map.new(map, fn {key, value} -> {key, records(value)} end)
  defp records(name) when is_binary(name), do: %{"name" => name}
  defp records(value), do: value
end
