defmodule Selecto.PublicReadTimeoutTest do
  use ExUnit.Case, async: true

  # A read for a public caller has the time limit that the host, or else the adapter, sets.
  defmodule Stub do
    @behaviour Selecto.DB.Adapter

    def name, do: :public_read_timeout_test
    def connect(connection), do: {:ok, connection}
    def supports?(:execute_timeout), do: true
    def supports?(_feature), do: false
    def placeholder(_index), do: "?"
    def quote_identifier(name), do: ~s("#{name}")

    def execute({test, answer}, _sql, _params, opts) do
      send(test, {:timeout, opts[:timeout]})
      answer
    end
  end

  defmodule Limited do
    @behaviour Selecto.DB.Adapter

    defdelegate name, to: Stub
    defdelegate connect(connection), to: Stub
    defdelegate supports?(feature), to: Stub
    defdelegate placeholder(index), to: Stub
    defdelegate quote_identifier(name), to: Stub
    defdelegate execute(connection, sql, params, opts), to: Stub
    def public_read_timeout, do: 5_000
  end

  @domain %{
    name: "Notes",
    source: %{
      source_table: "notes",
      primary_key: :id,
      fields: [:id],
      columns: %{id: %{type: :integer}},
      associations: %{}
    },
    schemas: %{},
    joins: %{}
  }

  @rows {:ok, %{rows: [[1]], columns: ["id"]}}

  defp engine(adapter, opts \\ [], answer \\ @rows) do
    connection = Selecto.Runtime.Context.new(adapter, {self(), answer})

    @domain
    |> Selecto.configure!(connection, [adapter: adapter] ++ opts)
    |> Selecto.select(["id"])
  end

  defp public(query) do
    {:ok, query} = Selecto.Tenant.require_read_boundary(query)
    query
  end

  defp timeout(query, opts \\ []) do
    assert {:ok, {[[1]], _, _}} = Selecto.execute(query, opts)
    assert_received {:timeout, timeout}
    timeout
  end

  test "the adapter's limit holds for public reads only" do
    host = timeout(engine(Limited))
    assert host > 6_000
    assert_in_delta timeout(public(engine(Limited))), 5_000, 100
    assert_in_delta timeout(public(engine(Stub))), timeout(engine(Stub)), 100
  end

  test "the host changes it, switches it off, or gives a read its own" do
    assert_in_delta timeout(public(engine(Limited, public_read_timeout: 200))), 200, 100
    assert_in_delta timeout(public(engine(Stub, public_read_timeout: 200))), 200, 100

    assert_in_delta timeout(public(engine(Limited, public_read_timeout: 0))),
                    timeout(engine(Limited)),
                    100

    assert_in_delta timeout(public(engine(Limited)), timeout: 9_000), 9_000, 100

    assert_raise NimbleOptions.ValidationError, fn -> engine(Limited, public_read_timeout: -1) end
  end

  test "a retargeted public read keeps the limit" do
    domain =
      @domain
      |> put_in([:source, :associations], %{
        tags: %{queryable: :tags, field: :tags, owner_key: :id, related_key: :id}
      })
      |> put_in([:schemas, :tags], %{@domain.source | source_table: "tags"})
      |> put_in([:joins, :tags], %{name: "tags", type: :left})

    for {opts, limit} <- [{[], 5_000}, {[public_read_timeout: 200], 200}] do
      query =
        domain
        |> Selecto.configure!(
          Selecto.Runtime.Context.new(Limited, {self(), @rows}),
          [adapter: Limited] ++ opts
        )
        |> public()
        |> Selecto.retarget("tags")
        |> Selecto.select(["id"])

      assert_in_delta timeout(query), limit, 100
    end
  end

  test "a public read that ran out of time has one code" do
    canceled =
      {:error, Selecto.Error.query_error("canceled", nil, [], %{category: :query_canceled})}

    assert {:error, %Selecto.Error{code: :query_timeout, type: :timeout_error}} =
             Limited |> engine([], canceled) |> public() |> Selecto.execute()

    assert {:error, %Selecto.Error{code: code}} =
             Limited |> engine([], canceled) |> Selecto.execute()

    refute code == :query_timeout
  end
end
