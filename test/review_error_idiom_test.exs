defmodule Selecto.ReviewErrorIdiomTest do
  use ExUnit.Case, async: true

  alias Selecto.Error

  test "write-domain validation returns and raises the same public error" do
    domain = %{
      source: %{source_table: "items", primary_key: :id, columns: %{id: %{type: :integer}}},
      writes: %{operations: %{retired: %{enabled: true}}}
    }

    assert {:error, %Error{code: :invalid_operation} = error} =
             SelectoUpdato.validate_domain(domain)

    assert assert_raise(Error, fn -> SelectoUpdato.validate_domain!(domain) end) == error
  end

  test "known native codes have public documentation" do
    {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(Error)

    assert {_, _, _, %{"en" => doc}, _} =
             Enum.find(docs, &match?({{:function, :known_codes, 0}, _, _, _, _}, &1))

    assert doc =~ "Selecto-owned"
  end

  test "to_exception is a deprecated identity-preserving alias" do
    error = Error.new(:validation_error, "refused")
    assert apply(Error, :to_exception, [error]) == error
    {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(Error)

    {_, _, _, _, metadata} =
      Enum.find(docs, &match?({{:function, :to_exception, 1}, _, _, _, _}, &1))

    assert metadata[:deprecated] =~ "normalize/1"
  end
end
