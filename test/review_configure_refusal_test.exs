defmodule Selecto.ReviewConfigureRefusalTest do
  use ExUnit.Case, async: true

  alias Selecto.Error

  defmodule Adapter do
    def connect(connection), do: {:ok, connection}
    def supports?(_feature), do: false
    def placeholder(_index), do: "?"
    def quote_identifier(identifier), do: "\"#{identifier}\""
  end

  defmodule Registry do
    @behaviour Selecto.Domain.Registry
    @impl true
    def fetch("sql", _context), do: {:ok, Selecto.ReviewConfigureRefusalTest.v3_domain()}
    def fetch("invalid", _context), do: {:ok, "invalid domain"}
  end

  test "native and JSON domain SQL refusals use the safe/bang configuration pair" do
    {:ok, loaded} = v3_domain() |> Jason.encode!() |> Selecto.Domain.load_json()

    for domain <- [domain(), loaded] do
      assert {:error, %Error{code: :domain_sql_forbidden, details: %{path: path}} = error} =
               Selecto.configure(domain, :fixture,
                 adapter: Adapter,
                 mode: :strict,
                 domain_sql: :forbid
               )

      assert path != []

      assert assert_raise(Error, fn ->
               Selecto.configure!(domain, :fixture,
                 adapter: Adapter,
                 mode: :strict,
                 domain_sql: :forbid
               )
             end) == error
    end
  end

  test "registered domain SQL refusals use the same safe/bang pair" do
    opts = [adapter: Adapter, registry: Registry, mode: :strict, domain_sql: :forbid]

    assert {:error, %Error{code: :domain_sql_forbidden} = error} =
             Selecto.configure_registered("sql", :fixture, opts)

    assert assert_raise(Error, fn ->
             Selecto.configure_registered!("sql", :fixture, opts)
           end) == error
  end

  test "non-map authored domain is a typed domain refusal" do
    for input <- [nil, "invalid domain", [], 123] do
      assert {:error, %Error{code: :invalid_domain} = error} =
               Selecto.configure(input, :fixture, adapter: Adapter)

      assert assert_raise(Error, fn ->
               Selecto.configure!(input, :fixture, adapter: Adapter)
             end) == error
    end
  end

  test "non-map registered domain is refused by both variants" do
    opts = [adapter: Adapter, registry: Registry]
    assert {:error, %Error{} = error} = Selecto.configure_registered("invalid", :fixture, opts)

    assert assert_raise(Error, fn ->
             Selecto.configure_registered!("invalid", :fixture, opts)
           end) == error
  end

  def domain do
    %{
      domain_version: "1.0.0",
      domain_fingerprint: "sha256:configure-refusal",
      name: "Configure refusal",
      source: %{
        source_table: "items",
        primary_key: :id,
        fields: [:id],
        columns: %{id: %{type: :integer}},
        associations: %{}
      },
      custom_columns: %{"copied_id" => %{select: "selecto_root.id", type: :integer}},
      schemas: %{},
      joins: %{}
    }
  end

  def v3_domain do
    %{
      "schema_version" => 3,
      "domain_version" => "1.0.0",
      "name" => "configure_refusal",
      "source" => %{
        "source_table" => "items",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{"id" => %{"type" => "integer"}}
      },
      "annotations" => %{"custom" => %{"sql" => "selecto_root.id"}}
    }
  end
end
