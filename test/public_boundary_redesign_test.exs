defmodule Selecto.PublicBoundaryRedesignTest do
  use ExUnit.Case, async: false

  alias Selecto.Error

  defmodule Adapter do
    def connect({:refuse, error}), do: {:error, error}
    def connect(connection), do: {:ok, connection}
    def execute({:query_refuse, error}, _query, _params, _opts), do: {:error, error}
    def execute(_connection, _query, _params, _opts), do: {:ok, %{rows: [[1]], columns: ["id"]}}
    def supports?(_feature), do: false
    def placeholder(_index), do: "?"
    def quote_identifier(identifier), do: "\"#{identifier}\""
  end

  test "explicit native Decimal values beyond the default parse budget survive public results" do
    text = "9999999999999999999999999999999999.0001"
    scalar = Decimal.new(text, max_digits: 38)
    assert Decimal.to_string(scalar, :normal) == text
    result = {:ok, {[[scalar]], ["amount"], ["amount"]}}
    assert Error.public_result(result) == result
  end

  test "safe and bang configuration agree on success and recoverable failure" do
    assert {:ok, %Selecto{} = engine} = Selecto.configure(domain(), :fixture, adapter: Adapter)
    assert Selecto.configure!(domain(), :fixture, adapter: Adapter) == engine

    assert {:error, %Error{code: :invalid_domain} = failure} =
             Selecto.configure(%{}, :fixture, adapter: Adapter)

    assert assert_raise(Error, fn -> Selecto.configure!(%{}, :fixture, adapter: Adapter) end) ==
             failure
  end

  test "configuration keeps typed adapter refusal code and safe details" do
    refusal =
      Error.new(:validation_error, "Scope required",
        details: %{code: :missing_tenant_scope, tenant_field: "tenant_id"}
      )

    assert {:error, ^refusal} = Selecto.configure(domain(), {:refuse, refusal}, adapter: Adapter)

    assert assert_raise(Error, fn ->
             Selecto.configure!(domain(), {:refuse, refusal}, adapter: Adapter)
           end) == refusal
  end

  test "invalid programmer options raise in both configuration variants" do
    for configure <- [&Selecto.configure/3, &Selecto.configure!/3] do
      assert_raise NimbleOptions.ValidationError, fn ->
        configure.(domain(), :fixture, adapter: Adapter, validate: "false")
      end
    end
  end

  test "raw connection failures withhold driver messages and credentials" do
    assert {:error, %Error{} = error} =
             Selecto.configure(domain(), {:refuse, {:exit, "password=fixture-secret"}},
               adapter: Adapter
             )

    refute inspect(error) =~ "fixture-secret"
    assert error.code != nil
  end

  test "JSON loader validates the closed parser and configures an executable domain" do
    json = %{
      "schema_version" => 1,
      "name" => "Loader",
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "fields" => ["id"],
        "columns" => %{"id" => %{"type" => "integer"}},
        "associations" => %{}
      },
      "schemas" => %{},
      "joins" => %{}
    }

    assert {:ok, loaded} = Selecto.Domain.load_json(Jason.encode!(json))
    assert {:ok, engine} = Selecto.configure(loaded, :fixture, adapter: Adapter)
    assert {:ok, {[[1]], ["id"], ["id"]}} = engine |> Selecto.select(["id"]) |> Selecto.execute()

    assert {:error, %Error{code: :unknown_domain_key}} =
             Selecto.Domain.load_json(Jason.encode!(Map.put(json, "invented", 1)))

    assert {:error, %Error{code: :invalid_json}} = Selecto.Domain.load_json("{invalid")
    assert_raise ArgumentError, fn -> Selecto.Domain.load_json(%{}) end
  end

  test "unknown external codes do not grow the atom table" do
    codes =
      for index <- 1..1000, do: "external_refusal_#{index}_#{System.unique_integer([:positive])}"

    Error.normalize(%{code: "warmup", details: %{password: "secret", public: "yes"}})
    count = :erlang.system_info(:atom_count)

    for code <- codes do
      assert %Error{code: ^code, details: %{public: "yes"}} =
               Error.normalize(%{code: code, details: %{password: "secret", public: "yes"}})
    end

    assert :erlang.system_info(:atom_count) == count
  end

  test "a query-family adapter refusal keeps its unknown native code through real execution" do
    refusal = %Error{
      code: "external_query_refusal",
      type: :query_error,
      message: "synthetic server secret",
      details: %{sqlstate: "XX000"}
    }

    engine = Selecto.configure!(domain(), {:query_refuse, refusal}, adapter: Adapter)
    assert {:error, %Error{code: "external_query_refusal"} = error} = Selecto.execute(engine)
    refute inspect(error) =~ "synthetic server secret"
    assert Error.from_reason(error) == error
  end

  test "known refusal code mapping is finite and explicit" do
    for code <- Error.known_codes() do
      expected = if code == :tenant_scope_missing, do: :missing_tenant_scope, else: code
      assert Error.normalize_code(Atom.to_string(code)) == expected
    end

    assert Error.normalize_code("host_scope_external") == "host_scope_external"
  end

  test "external diagnostic bounds cannot erase a refusal code" do
    code = "external_" <> String.duplicate("x", 6000)

    error =
      Error.normalize(%{
        code: code,
        message: String.duplicate("m", 9000),
        details: %{code: code, text: String.duplicate("d", 9000)}
      })

    assert error.code == code
    assert error.details.code == code
    assert error.message == "Adapter refused the operation"
    assert String.length(error.details.text) == 4096
  end

  test "already admitted wire payloads are preserved beyond external diagnostic bounds" do
    message = String.duplicate("safe", 2500)
    details = %{errors: Enum.map(1..150, &%{field: "field_#{&1}", code: :required})}
    error = Error.new(:validation, message, details: details)
    assert error.message == message
    assert error.details == details
    assert Error.to_map(error) == %{type: :validation, message: message, details: details}
  end

  test "read missing tenant keeps the existing wire details and unified native code" do
    engine =
      Selecto.configure!(Map.put(domain(), :tenant_required, true), :fixture, adapter: Adapter)

    assert {:error, %Error{code: :missing_tenant_scope, details: %{code: :tenant_scope_missing}}} =
             Selecto.execute(engine)
  end

  test "write facade exposes one error identity while internal compiler errors stay private" do
    operation = domain() |> SelectoUpdato.new() |> SelectoUpdato.insert(%{id: 1})

    assert {:error, %Error{code: :configured_selecto_required}} =
             SelectoUpdato.execute(operation, :unconfigured)

    assert {:error, %Error{code: :configured_selecto_required}} =
             SelectoUpdato.dry_run(operation, :unconfigured)
  end

  defp domain do
    %{
      name: "Public boundary",
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id, :tenant_id],
        columns: %{id: %{type: :integer}, tenant_id: %{type: :integer}},
        associations: %{},
        redact_fields: []
      },
      schemas: %{},
      joins: %{}
    }
  end
end
