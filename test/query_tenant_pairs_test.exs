defmodule Selecto.QueryTenantPairsTest do
  @moduledoc """
  A query of the host never compares or joins rows of two tenants.

  The cases are the same in every runtime. SQLite has no laterals and no quantified
  comparison, so those are only compiled.
  """
  use ExUnit.Case, async: true

  alias Selecto.Expr
  # The adapters themselves compare tenants by their bytes; those of the tests do not.
  for {module, adapter} <- [
        SQLite: SelectoDBSQLite.Adapter,
        PostgreSQL: SelectoDBPostgreSQL.Adapter
      ] do
    defmodule Module.concat(__MODULE__, module) do
      for {name, arity} <- adapter.__info__(:functions), name != :supports? do
        arguments = Macro.generate_arguments(arity, __MODULE__)

        def unquote(name)(unquote_splicing(arguments)),
          do: apply(unquote(adapter), unquote(name), unquote(arguments))
      end

      def supports?(:exact_tenant_compare), do: true
      def supports?(feature), do: unquote(adapter).supports?(feature)
    end
  end

  alias __MODULE__.{PostgreSQL, SQLite}

  @contract __DIR__
            |> Path.join("fixtures/query_tenant_pair_cases.json")
            |> File.read!()
            |> Jason.decode!()

  defp contract, do: @contract

  setup %{world: name} do
    {:ok, connection} = SQLite.connect(database: ":memory:")
    on_exit(fn -> SQLite.disconnect(connection) end)

    for sql <- contract()["worlds"][name]["setup"],
        do: {:ok, _} = SQLite.execute(connection, sql, [], [])

    %{connection: connection}
  end

  for name <- ["numbers", "text"],
      {item, index} <- Enum.with_index(@contract["cases"]),
      # EXISTS names no field of the outer query here, and a subquery that the domain
      # declares is a host function.
      "elixir" not in (item["not_in"] || []) do
    @tag world: name, index: index
    test "#{name}, #{index} #{item["host"]} #{item["nested"]["form"]}: #{item["note"]}",
         %{connection: connection, world: name, index: index} do
      item = Enum.at(contract()["cases"], index)
      compile_only = Enum.any?(forms(item["nested"]), &(&1 in ["any", "all", "lateral"]))

      place =
        if compile_only, do: {:compile_only, PostgreSQL}, else: {connection, SQLite}

      result = read(item, contract()["worlds"][name], place, compile_only)

      cond do
        item["code"] || "elixir" in (item["refused_in"] || []) ->
          assert {:refused, _} = result

        compile_only ->
          assert {:rows, nil} = result

        true ->
          assert {:rows, rows} = result

          assert Enum.sort(rows) ==
                   Enum.sort(rows(item["rows"], contract()["worlds"][name]["tenants"]))
      end
    end
  end

  defp forms(nil), do: []
  defp forms(nested), do: [nested["form"] | forms(nested["nested"])]

  # $0 and $1 are the two tenants.
  defp rows(rows, [first, second]) do
    for row <- rows, do: Enum.map(row, &Map.get(%{"$0" => first, "$1" => second}, &1, &1))
  end

  defp read(item, world, place, compile_only) do
    nested = item["nested"]
    query = root(world, item["root"], item["host"], place)

    query =
      if nested["form"] in ["union", "intersect", "except"] do
        query
        |> Selecto.select(item["select"])
        |> nest(nested, world, item["host"], place)
        |> nest(item["beside"], world, item["host"], place)
      else
        shown =
          case nested do
            %{"show" => show, "form" => "lateral", "total" => _} ->
              [Expr.lateral_field(:nested, show)]

            %{"show" => show} ->
              ["#{nested["member"] || "nested"}.#{show}"]

            _ ->
              []
          end

        # The table of an outer field stands in the outer query only if it is used there.
        query =
          if nested["on"]["kind.id"],
            do: Selecto.filter(query, {"kind.id", :not_null}),
            else: query

        query
        |> nest(nested, world, item["host"], place)
        |> nest(item["beside"], world, item["host"], place)
        |> Selecto.select(item["select"] ++ shown)
      end

    if compile_only do
      {_sql, _params} = Selecto.to_sql(query)
      {:rows, nil}
    else
      case Selecto.execute(query) do
        {:ok, {rows, _columns, _aliases}} -> {:rows, Enum.map(rows, &Enum.to_list/1)}
        {:error, error} -> raise error
      end
    end
  rescue
    error ->
      text = inspect(error)
      {if(text =~ "missing_tenant_scope", do: :refused, else: :error), text}
  end

  defp root(world, name, host, {connection, adapter}) do
    document = world["domains"][name]

    document =
      if host == "none" and is_map(document["source"]["rows"]),
        do: Map.put(document, "tenants", "all"),
        else: document

    {:ok, domain} = document |> Jason.encode!() |> Selecto.Domain.load_json()

    domain =
      case get_in(world, ["query_members", name]) do
        nil -> domain
        members -> Map.put(domain, :query_members, members)
      end

    query = Selecto.configure!(domain, connection, adapter: adapter, validate: false)
    [first | _] = tenants = world["tenants"]

    cond do
      host == "none" or not is_map(document["source"]["rows"]) ->
        query

      host == "two" ->
        Selecto.with_tenant(query, %{required_filters: [{"tenant_id", {:in, tenants}}]})

      host == "one" ->
        Selecto.with_tenant(query, %{required_filters: [{"tenant_id", {:in, [first]}}]})

      true ->
        Selecto.with_tenant(query, %{tenant_id: first, tenant_field: "tenant_id"})
    end
  end

  # `beside` is one more query, after the nested one.
  defp nest(query, nil, _world, _host, _place), do: query

  defp nest(query, %{"member" => name, "form" => "cte"}, _world, _host, _place),
    do: Selecto.with_cte(query, name)

  defp nest(query, %{"member" => name}, _world, _host, _place),
    do: Selecto.with_lateral(query, name)

  defp nest(query, %{"form" => form} = nested, world, host, place) do
    child = child(nested, world, host, place, form not in ["cte", "subquery", "recursive"])
    type = String.to_existing_atom(nested["type"] || "left")
    pairs = nested["on"] || %{}
    name = nested["as"] || "nested"

    case form do
      "any" ->
        Selecto.filter(query, Expr.compare_any(op(nested), nested["field"], child))

      "all" ->
        Selecto.filter(query, Expr.compare_all(op(nested), nested["field"], child))

      "in" ->
        Selecto.filter(query, Expr.subquery_in(nested["field"], child))

      "exists" ->
        Selecto.filter(query, Expr.exists(child))

      "cte" ->
        [{outer, inner}] = Map.to_list(pairs)

        Selecto.with_cte(query, name, fn -> child end,
          columns: columns(nested),
          join: [type: type, owner_key: outer, related_key: inner, fields: :infer]
        )

      # `step` has the fields of a recursive step with those of the row before it.
      "recursive" ->
        [{outer, inner}] = Map.to_list(pairs)
        [{own, before}] = Map.to_list(nested["step"])

        Selecto.with_recursive_cte(query, name,
          base_query: fn -> child end,
          recursive_query: fn _rows ->
            nested
            |> Map.take(["source", "select"])
            |> child(world, host, place, false)
            |> Selecto.join(String.to_atom(name),
              source: name,
              type: :inner,
              owner_key: String.to_atom(own),
              related_key: String.to_atom(before),
              fields: %{before => %{type: :integer}}
            )
          end,
          columns: columns(nested),
          max_depth: 5,
          join: [type: type, owner_key: outer, related_key: inner, fields: :infer]
        )

      "subquery" ->
        Selecto.join_subquery(query, String.to_atom(name), child,
          type: type,
          on: for({outer, inner} <- pairs, do: %{left: outer, right: inner})
        )

      "lateral" ->
        Selecto.with_lateral(query, child,
          as: name,
          # A lateral of a query is not crossed here.
          type: if(type == :cross, do: :left, else: type),
          preserve_projection_aliases: nested["total"] != nil
        )

      set ->
        apply(Selecto, String.to_existing_atom(set), [query, child])
    end
  end

  defp op(nested), do: String.to_existing_atom(nested["op"])

  defp columns(nested) do
    (nested["select"] || []) ++
      if nested["total"], do: [List.last(nested["total"])], else: []
  end

  defp child(nested, world, outer, place, correlated) do
    host = nested["host"] || outer

    total =
      case nested["total"] do
        nil -> []
        ["avg", field] -> [Expr.as(Expr.avg(field), field)]
        ["max", field] -> [Expr.as(Expr.max(field), field)]
      end

    query =
      world
      |> root(nested["source"], host, place)
      |> Selecto.select((nested["select"] || []) ++ total)

    query =
      Enum.reduce(nested["where"] || %{}, query, fn {field, value}, query ->
        Selecto.filter(query, {field, value})
      end)

    query =
      if correlated,
        do:
          Enum.reduce(nested["on"] || %{}, query, fn {outer, inner}, query ->
            outer = if outer =~ ".", do: outer, else: "selecto_root." <> outer
            Selecto.filter(query, {inner, {:ref, outer}})
          end),
        else: query

    query = if deeper = nested["nested"], do: nest(query, deeper, world, host, place), else: query
    if group = nested["group"], do: Selecto.group_by(query, group), else: query
  end
end
