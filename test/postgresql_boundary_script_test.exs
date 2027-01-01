defmodule Selecto.PostgreSQLBoundaryScriptTest do
  use ExUnit.Case, async: true

  @script Path.expand("../scripts/check_postgresql_boundary.sh", __DIR__)

  setup do
    directory =
      Path.join(System.tmp_dir!(), "selecto-boundary-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(directory, "lib/selecto/domain/contract"))
    File.mkdir_p!(Path.join(directory, "lib/selecto/builder"))
    File.mkdir_p!(Path.join(directory, "lib/selecto/sql"))
    File.mkdir_p!(Path.join(directory, "tools"))
    File.ln_s!(System.find_executable("grep"), Path.join(directory, "tools/grep"))
    File.write!(Path.join(directory, "mix.exs"), "{:postgrex, \"~> 0.22\", only: :test}\n")
    File.write!(Path.join(directory, "lib/selecto/sql/functions.ex"), "")
    File.write!(Path.join(directory, "lib/selecto/sql/formatter.ex"), "")

    File.write!(
      Path.join(directory, "lib/selecto/json.ex"),
      "      %{type: type} when type in [:json, :jsonb] -> true\n"
    )

    File.write!(
      Path.join(directory, "lib/selecto/domain/contract/computed_values.ex"),
      "      t when t in ~w(utc_datetime datetime naive_datetime timestamp timestamptz epoch_datetime) ->\n        :datetime\n      t when t in ~w(jsonb json) ->\n        :json\n"
    )

    on_exit(fn -> File.rm_rf!(directory) end)
    %{directory: directory}
  end

  defp scan(directory, fallback?) do
    options = [cd: directory, stderr_to_stdout: true]

    options =
      if fallback?,
        do: Keyword.put(options, :env, [{"PATH", Path.join(directory, "tools")}]),
        else: options

    System.cmd("/bin/bash", [@script], options)
  end

  test "exact input aliases are allowed with either scanner", %{directory: directory} do
    for fallback? <- [false, true] do
      assert {"selecto PostgreSQL production boundary: clean\n", 0} = scan(directory, fallback?)
    end
  end

  test "an allowed alias does not exempt native SQL elsewhere in its file", %{
    directory: directory
  } do
    File.write!(
      Path.join(directory, "lib/selecto/json.ex"),
      "      %{type: type} when type in [:json, :jsonb] -> true\n      sql = \"CAST(value AS JSONB)\"\n"
    )

    for fallback? <- [false, true] do
      assert {output, 1} = scan(directory, fallback?)
      assert output =~ "CAST(value AS JSONB)"
    end
  end

  test "alias exemptions reject altered lines and other locations", %{directory: directory} do
    File.write!(
      Path.join(directory, "lib/selecto/json.ex"),
      "      %{type: type} when type in [:json, :jsonb] -> true # changed\n"
    )

    File.write!(
      Path.join(directory, "lib/other.ex"),
      "      t when t in ~w(jsonb json) -> :json\n"
    )

    for fallback? <- [false, true] do
      assert {output, 1} = scan(directory, fallback?)
      assert output =~ "# changed"
      assert output =~ "lib/other.ex"
    end
  end

  test "native placeholders and production drivers remain forbidden", %{directory: directory} do
    File.write!(Path.join(directory, "lib/selecto/builder/native.ex"), "\"SELECT $1\"\n")
    File.write!(Path.join(directory, "mix.exs"), "{:postgrex, \"~> 0.22\"}\n")

    for fallback? <- [false, true] do
      assert {output, 1} = scan(directory, fallback?)
      assert output =~ "SELECT $1"
      assert output =~ "{:postgrex,"
    end
  end

  test "a prefix containing a colon cannot masquerade as an exact alias", %{directory: directory} do
    File.write!(
      Path.join(directory, "lib/selecto/json.ex"),
      "some_jsonb_call(); # comment:      %{type: type} when type in [:json, :jsonb] -> true\n"
    )

    for fallback? <- [false, true] do
      assert {output, 1} = scan(directory, fallback?)
      assert output =~ "some_jsonb_call()"
    end
  end

  test "native operator spelling cannot be hidden behind an unqualified schema", %{
    directory: directory
  } do
    for source <- ["OPERATOR(custom.=)", "OPERATOR(=)", "OPERATOR  (=)", "OPERATOR\t(=)", "~~*"] do
      File.write!(Path.join(directory, "lib/selecto/builder/native.ex"), source)

      for fallback? <- [false, true] do
        assert {output, 1} = scan(directory, fallback?)
        assert output =~ source
      end
    end
  end

  test "operator syntax is forbidden outside the SQL builders", %{directory: directory} do
    for source <- ["OPERATOR(=)", "OPERATOR  (=)", "OPERATOR\t(custom.=)"] do
      File.write!(Path.join(directory, "lib/native.ex"), source)

      for fallback? <- [false, true] do
        assert {output, 1} = scan(directory, fallback?)
        assert output =~ source
      end
    end
  end

  test "reserved-word allowances apply to both scans and remain exact", %{directory: directory} do
    file = Path.join(directory, "lib/selecto/builder/sql/helpers.ex")
    File.mkdir_p!(Path.dirname(file))

    line =
      "    hour_second if ignore ignore_domain_ids ignore_server_ids ilike immediate in index"

    File.write!(file, line <> "\n")

    for fallback? <- [false, true] do
      assert {_, 0} = scan(directory, fallback?)
    end

    File.write!(file, line <> " # changed\n")

    for fallback? <- [false, true] do
      assert {output, 1} = scan(directory, fallback?)
      assert output =~ "# changed"
    end
  end

  test "exact comparison SQL belongs to the adapter, even next to an input alias", %{
    directory: directory
  } do
    File.mkdir_p!(Path.join(directory, "lib/selecto/domain/v3"))

    File.mkdir_p!(Path.join(directory, "lib/selecto/domain/check"))
    path = Path.join(directory, "lib/selecto/domain/check/owner_key.ex")

    alias_line =
      ~S|  @integers ~w(id integer int int2 int4 int8 bigint smallint tinyint mediumint serial bigserial smallserial)|

    File.write!(path, alias_line <> "\n")
    for fallback? <- [false, true], do: assert({_, 0} = scan(directory, fallback?))
    File.write!(path, alias_line <> " # changed\n")

    File.write!(
      Path.join(directory, "lib/selecto/domain/v3/compile.ex"),
      ~S|    "json" => :jsonb,| <> "\n"
    )

    File.write!(Path.join(directory, "lib/selecto/other.ex"), alias_line <> "\n")

    File.write!(
      Path.join(directory, "lib/selecto/builder/exact_compare.ex"),
      ~S|"CASE WHEN pg_catalog.textne("| <> "\n"
    )

    File.write!(
      Path.join(directory, "lib/selecto/sql/typed_param.ex"),
      ~S|    do: ["CAST(CAST(", placeholder, " AS TIMESTAMP) AS TIMESTAMPTZ)"]| <> "\n"
    )

    for fallback? <- [false, true] do
      assert {output, 1} = scan(directory, fallback?)
      assert output =~ "# changed"
      assert output =~ ":jsonb"
      assert output =~ "lib/selecto/other.ex"
      assert output =~ "pg_catalog.textne"
      assert output =~ "TIMESTAMPTZ"
    end
  end

  test "session casts use portable syntax for both normal and day bounds" do
    alias Selecto.SQL.TypedParam

    for day? <- [false, true] do
      param = %TypedParam{cast: :session_instant, day?: day?, value: ~N[2026-01-01 00:00:00]}
      sql = IO.iodata_to_binary(TypedParam.sql(param, "?"))
      assert sql =~ "AS TIMESTAMP WITH TIME ZONE)"
      refute sql =~ "TIMESTAMPTZ"
      assert sql =~ "1 microsecond" == day?
    end
  end

  test "full-text function vocabulary is scoped to the selected dialect" do
    alias Selecto.Policy.Functions

    query = %Selecto{
      config: %{},
      domain: %{},
      policy: %Selecto.Policy{mode: :strict},
      adapter: SelectoDBPostgreSQL.Adapter
    }

    assert :ok = Functions.ensure_allowed!(query, "to_tsquery")
    assert_raise Selecto.PolicyViolation, fn -> Functions.ensure_allowed!(query, "pg_sleep") end

    assert_raise Selecto.PolicyViolation, fn ->
      Functions.ensure_allowed!(%{query | adapter: nil}, "to_tsquery")
    end
  end

  test "a core-only installation refuses an exact PostgreSQL comparison" do
    script = """
    false = Code.ensure_loaded?(Selecto.Dialect.PostgreSQL.ExactCompare)
    try do
      Selecto.Builder.ExactCompare.same_bytes("a", "b", :postgresql)
      raise "comparison unexpectedly compiled"
    rescue
      error in Selecto.Builder.ScopeRefusal -> :unsupported_feature = error.reason
    end
    """

    assert {_, 0} =
             System.cmd(
               System.find_executable("elixir"),
               ["-pa", Mix.Project.compile_path(), "-e", script],
               env: [{"ERL_FLAGS", "+S 2:2"}],
               stderr_to_stdout: true
             )
  end
end
