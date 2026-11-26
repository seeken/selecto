defmodule Selecto.ConfigurationAdapterTest do
  use ExUnit.Case, async: true

  defmodule FakeAdapter do
    @behaviour Selecto.DB.Adapter

    @impl true
    def name, do: :fake

    @impl true
    def connect(_opts), do: {:ok, spawn(fn -> Process.sleep(:infinity) end)}

    @impl true
    def disconnect(connection) do
      Process.exit(connection, :kill)
      :ok
    end

    @impl true
    def execute(_conn, _query, _params, _opts), do: {:ok, %{rows: [[1]], columns: ["id"]}}

    @impl true
    def placeholder(_index), do: "?"

    @impl true
    def quote_identifier(identifier), do: "`#{identifier}`"

    @impl true
    def supports?(_feature), do: true
  end

  defmodule ManagedPoolAdapter do
    @behaviour Selecto.DB.Adapter

    @impl true
    def name, do: :managed_pool

    @impl true
    def connect({:pool, _pool_ref} = pool), do: {:ok, pool}

    @impl true
    def execute({:pool, %{adapter: __MODULE__}}, _query, _params, _opts),
      do: {:ok, %{rows: [[1]], columns: ["id"]}}

    def execute(connection, _query, _params, _opts),
      do: {:error, {:invalid_connection, connection}}

    @impl true
    def rollup_sort_fix(connection) do
      send(self(), {:rollup_sort_fix_connection, connection})
      false
    end

    @impl true
    def placeholder(_index), do: "?"

    @impl true
    def quote_identifier(identifier), do: "`#{identifier}`"

    @impl true
    def supports?(_feature), do: true
  end

  defmodule FakeProvider do
    @behaviour Selecto.Configuration.Provider

    @impl true
    def configure(domain, opts) do
      {context, core_opts} = Keyword.pop(opts, :context)
      {domain, core_opts, context}
    end

    @impl true
    def execute(query, context, opts) do
      send(self(), {:provider_execute, context, query.set.selected, opts})
      {:ok, {[[9]], ["id"], ["id"]}}
    end
  end

  test "provider configuration preserves context and dispatches execution" do
    query =
      Selecto.configure!(domain(), Selecto.Runtime.Context.new(FakeAdapter, nil),
        provider: FakeProvider,
        context: %{actor: "actor-secret"}
      )
      |> Selecto.select(["id"])

    assert query.provider == FakeProvider
    refute inspect(query) =~ "actor-secret"
    assert {:ok, {[[9]], ["id"], ["id"]}} = Selecto.execute(query)
    assert_receive {:provider_execute, %{actor: "actor-secret"}, ["id"], []}
    assert {:ok, {[9], ["id"]}} = Selecto.execute_one(query)
  end

  test "unsupported optional provider callbacks return structured errors" do
    query =
      Selecto.configure!(domain(), Selecto.Runtime.Context.new(FakeAdapter, nil),
        provider: FakeProvider
      )

    assert {:error, %Selecto.Error{type: :validation_error}} =
             Selecto.execute_with_metadata(query)

    assert {:error, %Selecto.Error{type: :validation_error}} = Selecto.execute_stream(query)
  end

  test "provider configuration still validates ordinary options and provider modules" do
    runtime = Selecto.Runtime.Context.new(FakeAdapter, nil)

    assert_raise NimbleOptions.ValidationError, fn ->
      Selecto.configure!(domain(), runtime, provider: FakeProvider, validate: :invalid)
    end

    assert_raise ArgumentError, fn ->
      Selecto.configure!(domain(), runtime, provider: String)
    end
  end

  defmodule FakeRepo do
  end

  defmodule FakeSchema do
    use Ecto.Schema

    schema "widgets" do
      field(:name, :string)
    end
  end

  defp domain do
    %{
      name: "Config adapter test",
      source: %{
        source_table: "users",
        primary_key: :id,
        fields: [:id],
        redact_fields: [],
        columns: %{id: %{type: :integer}},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end

  test "configure uses adapter direct connection when pooling is disabled" do
    selecto =
      domain()
      |> Selecto.configure!([], adapter: FakeAdapter, validate: false)
      |> Selecto.select(["id"])

    assert is_pid(selecto.connection)
    assert selecto.adapter == FakeAdapter
    assert {:ok, {[[1]], ["id"], aliases}} = Selecto.execute(selecto, analyze_complexity: false)
    assert length(aliases) == 1
    assert is_binary(hd(aliases))

    Process.exit(selecto.connection, :kill)
  end

  test "from_ecto forwards the explicit adapter to configuration" do
    selecto =
      Selecto.from_ecto(FakeRepo, FakeSchema,
        adapter: FakeAdapter,
        validate: false
      )

    assert selecto.adapter == FakeAdapter
    assert is_pid(selecto.connection)

    Process.exit(selecto.connection, :kill)
  end

  test "runtime inspection does not expose the opaque connection" do
    secret = "adapter-password-must-not-be-inspected"
    runtime = Selecto.Runtime.Context.new(FakeAdapter, %{password: secret})
    selecto = %Selecto{runtime: runtime, adapter: FakeAdapter, connection: %{password: secret}}

    refute inspect(runtime) =~ secret
    refute inspect(selecto) =~ secret
  end

  test "disconnect delegates connection lifecycle to the configured adapter" do
    selecto = Selecto.configure!(domain(), [], adapter: FakeAdapter, validate: false)
    connection = selecto.connection
    monitor = Process.monitor(connection)

    assert :ok = Selecto.disconnect(selecto)
    assert_receive {:DOWN, ^monitor, :process, ^connection, :killed}
  end

  test "a tagged runtime context supplies its adapter without reconnecting" do
    runtime = Selecto.Runtime.Context.new(FakeAdapter, :compile_only, %{purpose: :compile})

    selecto = Selecto.configure!(domain(), runtime, validate: false)

    assert selecto.adapter == FakeAdapter
    assert selecto.connection == :compile_only
    assert selecto.runtime == runtime
  end

  test "an explicit adapter cannot disagree with a tagged runtime context" do
    runtime = Selecto.Runtime.Context.new(FakeAdapter, :compile_only)

    assert_raise ArgumentError, ~r/does not match runtime context adapter/, fn ->
      Selecto.configure!(domain(), runtime, adapter: String, validate: false)
    end
  end

  test "configure reuses pooled adapter reference for non-postgresql adapters" do
    selecto =
      domain()
      |> Selecto.configure!([], adapter: FakeAdapter, pool: true, validate: false)
      |> Selecto.select(["id"])

    assert %{adapter: FakeAdapter, connection: connection, manager: _manager} = selecto.connection
    assert is_pid(connection)

    assert {:ok, {[[1]], ["id"], aliases}} = Selecto.execute(selecto, analyze_complexity: false)
    assert length(aliases) == 1
    assert is_binary(hd(aliases))
    assert :ok = Selecto.ConnectionPool.stop_pool(selecto.connection)
  end

  test "configure keeps an adapter-managed pool reference wrapped" do
    pool = {:pool, %{adapter: ManagedPoolAdapter, pool: self(), manager: self(), name: :managed}}

    selecto =
      domain()
      |> Selecto.configure!(pool, adapter: ManagedPoolAdapter, validate: false)
      |> Selecto.select(["id"])

    assert selecto.connection == pool
    assert selecto.runtime.connection == pool
    assert_received {:rollup_sort_fix_connection, ^pool}

    assert {:ok, {[[1]], ["id"], _aliases}} =
             Selecto.execute(selecto, analyze_complexity: false)
  end
end
