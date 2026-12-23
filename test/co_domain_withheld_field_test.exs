defmodule Selecto.CoDomainWithheldFieldTest do
  use ExUnit.Case, async: true

  @source %{
    source_table: "clients",
    primary_key: :id,
    fields: [:id, :name, :code],
    columns: %{id: %{type: :integer}, name: %{type: :string}, code: %{type: :string}},
    associations: %{}
  }

  defmodule LookupAdapter do
    @moduledoc false
    @base SelectoDBPostgreSQL.Adapter

    def capability(:text_search),
      do: Map.put(@base.capability(:text_search), :governed_lookup?, true)

    def capability(feature), do: @base.capability(feature)
    def execute(_connection, _sql, _params, _opts), do: raise("a refused lookup sent a statement")
    def connect(connection), do: {:ok, connection}

    for {name, arity} <- @base.__info__(:functions),
        name not in [:capability, :execute, :connect] do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: @base.unquote(name)(unquote_splicing(args))
    end
  end

  defp domain(source \\ @source, extra \\ %{}) do
    Map.merge(
      %{
        name: "Clients",
        source: source,
        schemas: %{},
        joins: %{},
        query_library: %{projections: %{all: %{fields: [:id, :name, :code]}}}
      },
      extra
    )
  end

  defp source_domain(search, result) do
    domain(@source, %{
      co_domains: %{
        clients: %{
          domain: :client,
          projection: :all,
          search: %{fields: search, mode: :plain},
          result: Map.merge(%{value_field: :id, label_field: :name}, result)
        }
      }
    })
  end

  defp target(domain),
    do: Selecto.configure!(domain, :none, adapter: LookupAdapter, validate: false)

  @withheld [
    {"beside the source", quote(do: domain(@source, %{redact_fields: [:code]}))},
    {"in the source", quote(do: domain(Map.put(@source, :redact_fields, [:code])))},
    {"on the column", quote(do: domain(put_in(@source, [:columns, :code, :redacted], true)))}
  ]

  for {place, domain} <- @withheld do
    test "a definition cannot return or search a field withheld #{place}" do
      target = target(unquote(domain))

      for {search, result} <- [
            {[:name], %{label_field: :code}},
            {[:name], %{value_field: :code}},
            {[:name], %{description_fields: [:code]}},
            {[:code], %{}}
          ] do
        source = source_domain(search, result)

        assert {:error, %Selecto.Error{code: :invalid_co_domain, field: "code"} = error} =
                 Selecto.CoDomain.lookup(source, target, :clients, "Ada")

        assert error.details == %{co_domain: "clients", field: "code"}

        assert %Selecto.Error{code: :invalid_co_domain} =
                 assert_raise(Selecto.Error, fn ->
                   Selecto.CoDomain.plan(source, target, :clients, "Ada")
                 end)
      end
    end
  end

  test "public fields are searched and returned" do
    source = source_domain([:code], %{description_fields: [:code]})

    assert %{indices: %{"code" => 2}} =
             Selecto.CoDomain.plan(source, target(domain()), :clients, "Ada")
  end
end
