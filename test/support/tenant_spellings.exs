defmodule SelectoTest.TenantSpellings do
  @moduledoc false
  # The cases of a file with other names for tenants 7 and 8: acme and ACME, acme with
  # and without a blank, and uuids. Where it can, the tenant column takes the first two
  # for one. `:untyped` has the names of `:text`, in a column whose type the domain does
  # not know.

  @names %{
    text: %{7 => "acme", 8 => "ACME"},
    blank: %{7 => "acme", 8 => "acme "},
    uuid: %{
      7 => "0a7e0000-0000-4000-8000-00000000000a",
      8 => "0a7e0000-0000-4000-8000-00000000000b"
    }
  }

  @padded "VARCHAR(20) CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci"
  @types %{
    text: %{
      sqlite: "VARCHAR(20) COLLATE NOCASE",
      duckdb: "VARCHAR COLLATE NOCASE",
      postgresql: "CITEXT",
      mysql: "VARCHAR(20)",
      mariadb: "VARCHAR(20)"
    },
    blank: %{
      sqlite: "VARCHAR(20) COLLATE RTRIM",
      duckdb: "VARCHAR",
      postgresql: "VARCHAR(20)",
      mysql: @padded,
      mariadb: @padded
    },
    uuid: %{
      sqlite: "CHAR(36)",
      duckdb: "UUID",
      postgresql: "UUID",
      mysql: "CHAR(36)",
      mariadb: "UUID"
    }
  }

  @doc "The spellings to run, or only those that `TENANT_SPELLINGS` names."
  def names do
    chosen = String.split(System.get_env("TENANT_SPELLINGS", ""))
    all = [:integer, :text, :blank, :uuid, :untyped]
    if chosen == [], do: all, else: Enum.filter(all, &(to_string(&1) in chosen))
  end

  @doc "Whether the tenant column has one spelling for a uuid."
  def native_uuid?(db), do: @types.uuid[db.name] == "UUID"

  @doc "The cases with tenants 7 and 8 as `spelling` names them."
  def cases(cases, :integer), do: cases
  def cases(cases, spelling), do: spelled(cases, spelling, false)

  defp spelled(%{} = map, spelling, tenant?) do
    Map.new(map, fn
      {"type", "integer"} when tenant? ->
        {"type", %{uuid: "uuid", untyped: "tenant_code"}[spelling] || "string"}

      {key, value} ->
        {key, spelled(value, spelling, key in ["tenant_id", "engine"])}
    end)
  end

  defp spelled(list, spelling, tenant?) when is_list(list),
    do: Enum.map(list, &spelled(&1, spelling, tenant?))

  defp spelled("integer", _spelling, true), do: "tenant"

  defp spelled(id, spelling, true) when is_integer(id),
    do: Map.get(@names[texts(spelling)], id, to_string(id))

  defp spelled(value, _spelling, _tenant?), do: value

  defp texts(:untyped), do: :text
  defp texts(spelling), do: spelling

  @doc "Makes the tables of the cases. `db` has the types of an id and of a text."
  def create_tables(db, cases, spelling) do
    if db.name == :postgresql and texts(spelling) == :text,
      do: sql(db, "CREATE EXTENSION IF NOT EXISTS citext WITH SCHEMA public")

    if db.name == :duckdb, do: sql(db, "CREATE SEQUENCE IF NOT EXISTS st_ids START 1000")

    for {table, types} <- cases["column_types"] do
      columns =
        Enum.map_join(types, ", ", fn
          {"id", "generated"} -> "id #{cases["generated"][to_string(db.name)]}"
          {"id", _type} -> "id #{if is_function(db.id), do: db.id.(table), else: db.id}"
          {column, "integer"} -> "#{column} INTEGER"
          {column, "tenant"} -> "#{column} #{@types[texts(spelling)][db.name]}"
          {column, _type} -> "#{column} #{db.text}"
        end)

      unique = if types["tenant_id"], do: ", UNIQUE (tenant_id, id)"
      sql(db, "DROP TABLE IF EXISTS #{table}")
      sql(db, "CREATE TABLE #{table} (#{columns}, PRIMARY KEY (id)#{unique})")
    end
  end

  def fill(db, cases) do
    for {table, rows} <- cases["rows"] do
      columns = Map.keys(cases["column_types"][table])
      sql(db, "DELETE FROM #{table}")

      values =
        Enum.map_join(rows, ", ", fn row ->
          "(" <> Enum.map_join(columns, ", ", &literal(row[&1])) <> ")"
        end)

      sql(db, "INSERT INTO #{table} (#{Enum.join(columns, ", ")}) VALUES #{values}")
    end
  end

  def contents(db, cases) do
    Map.new(cases["column_types"], fn {table, types} ->
      columns = types |> Map.keys() |> Enum.join(", ")
      {table, sql(db, "SELECT #{columns} FROM #{table} ORDER BY id")}
    end)
  end

  @doc "How many rows refer to a row of another tenant, whose names are compared by their bytes."
  def leaks(db, cases) do
    Enum.sum(
      for query <- cases["leaks"] do
        query =
          Regex.replace(
            ~r/(\w+\.(?:tenant|site)_id) <> (\w+\.(?:tenant|site)_id)/,
            query,
            fn _all, left, right -> bytes(db.name, left) <> " <> " <> bytes(db.name, right) end
          )

        [[count]] = sql(db, query)
        count
      end
    )
  end

  defp bytes(:sqlite, column), do: "CAST(#{column} AS BLOB)"
  defp bytes(:duckdb, column), do: "encode(CAST(#{column} AS VARCHAR))"
  defp bytes(:postgresql, column), do: "convert_to(#{column}::text, 'UTF8')"
  defp bytes(_mysql_or_mariadb, column), do: "CAST(#{column} AS BINARY)"

  @doc """
  Runs each case with `run`, and says what is wrong with its end: another code than that of
  the case, a changed row after a refusal, or a row that refers to another tenant's.
  """
  def wrong(db, cases, spelling, run) do
    fill(db, cases)
    before = contents(db, cases)

    Enum.flat_map(cases["cases"], fn tenant_case ->
      fill(db, cases)
      result = run.(tenant_case)
      code = code(result)

      if System.get_env("TENANT_CODES"),
        do:
          IO.puts(
            "OUT #{db.name} #{spelling} #{tenant_case["id"]} " <>
              "\"#{if code != "stored", do: code}\""
          )

      wanted = wanted(tenant_case, db.name, spelling)

      Enum.concat([
        if(code == wanted, do: [], else: ["want #{wanted}, got #{code} #{message(result)}"]),
        if(code != "cardinality_mismatch" or says?(result, tenant_case["says"]),
          do: [],
          else: ["does not say why"]
        ),
        if(code == "stored" or contents(db, cases) == before, do: [], else: ["changed a row"]),
        if(leaks(db, cases) == 0, do: [], else: ["a row refers to another tenant's"])
      ])
      |> Enum.map(&"#{tenant_case["id"]}: #{&1}")
    end)
  end

  defp wanted(tenant_case, database, spelling) do
    codes = tenant_case["codes"] || %{}

    codes["elixir/#{database}/#{spelling}"] || codes["elixir/#{database}"] || codes["elixir"] ||
      tenant_case["code"] || "stored"
  end

  @doc """
  Upserts by id that give a row its tenant, through the adapter alone: no domain says the
  type of the column. Each has to be as wanted, and the row to keep its tenant.
  """
  def untyped_upserts(db) do
    for {type, old, new} <- [{"INTEGER", 7, 8}, {native_uuid(db), @names.uuid[7], @names.uuid[8]}],
        {value, wanted} <- [{new, "refused"}, {old, "stored"}] do
      sql(db, "DROP TABLE IF EXISTS st_untyped")
      sql(db, "CREATE TABLE st_untyped (id INTEGER, tenant_id #{type}, PRIMARY KEY (id))")
      sql(db, "INSERT INTO st_untyped (id, tenant_id) VALUES (1, #{literal(old)})")

      {:ok, command} =
        Selecto.Write.Command.new(%{
          operation: :upsert,
          relation: "st_untyped",
          assignments: [
            %{field: "id", value: {:literal, 1}},
            %{field: "tenant_id", value: {:literal, value}}
          ],
          expected_cardinality: {:exactly, 1},
          metadata: %{
            conflict_target: ["id"],
            # MySQL and MariaDB take an upsert only with the one key that the domain declares.
            declared_conflict_targets: [["id"]],
            upsert_update_fields: ["tenant_id"],
            stored_tenants: ["tenant_id"],
            tenant_fields: ["tenant_id"]
          }
        })

      got =
        case db.adapter.execute_write_unsafe(db.connection, command, []) do
          {:ok, %{affected_rows: 1}} -> "stored"
          _none -> "refused"
        end

      {got == wanted,
       sql(db, "SELECT COUNT(*) FROM st_untyped WHERE tenant_id = #{literal(old)}")}
    end
  end

  defp native_uuid(db), do: @types.uuid[db.name]

  def code({:ok, _result}), do: "stored"

  # A batch names the operation that failed.
  def code({:error, {_operation, error, _done}}), do: code({:error, error})

  # The API answers with a status and a body.
  def code({:error, %{body: %{"error" => %{"code" => code}}}}), do: code

  def code({:error, error}) when is_map(error),
    do: to_string(Map.get(error, :type) || Map.get(error, :code))

  def code({:error, error}), do: inspect(error)

  def message({:error, {_operation, error, _done}}), do: message({:error, error})
  def message({:error, %{message: message}}), do: message
  def message(_result), do: ""

  defp says?(_result, nil), do: true
  defp says?(result, text), do: message(result) =~ text

  defp literal(nil), do: "NULL"
  defp literal(value) when is_binary(value), do: "'#{value}'"
  defp literal(value), do: to_string(value)

  def sql(db, statement) do
    {:ok, result} = db.adapter.execute(db.connection, statement, [], [])
    result.rows
  end
end
