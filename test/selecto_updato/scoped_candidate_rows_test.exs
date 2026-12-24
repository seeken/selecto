defmodule SelectoUpdato.ScopedCandidateRowsTest do
  @moduledoc "The rows that a collection's checks see are those inside the write's limits."
  use ExUnit.Case, async: true

  alias Selecto.Write.CandidateState
  alias SelectoUpdato.{DeclaredFlags, Operation, QueryEnforcement}

  @scope {:eq, {:field, "tenant_id"}, {:literal, "acme"}}
  @rows [%{"id" => 1, "tenant_id" => "acme"}, %{"id" => 2, "tenant_id" => "beta"}]

  test "a loader that limits nothing is limited here" do
    assert load(@scope, nil, columns("text")) == {:ok, [%{"id" => 1, "tenant_id" => "acme"}]}
    assert load(nil, nil, columns("text")) == {:ok, @rows}
  end

  test "rows of a column whose comparison is unknown are refused" do
    assert {:error, %{details: %{code: :required_data_rule_pending}}} = load(@scope, nil, %{})
  end

  test "a loader that names the same limit is believed, another one is not" do
    assert load(@scope, @scope, %{}) == {:ok, @rows}

    assert {:error, %{details: %{code: :required_data_rule_pending}}} =
             load(@scope, {:eq, {:field, "tenant_id"}, {:literal, "beta"}}, %{})
  end

  test "a loader that does not name the association is refused" do
    association = %{where: %{status: "open"}}
    pending = {:error, :required_data_rule_pending}

    for {named, answer} <- [
          {%{}, pending},
          {nil, pending},
          {%{association: %{where: %{}}}, pending},
          {%{association: association}, {:ok, @rows}}
        ] do
      state = %CandidateState{
        rows: @rows,
        complete?: true,
        protection: :locked,
        revision: named
      }

      loader = DeclaredFlags.scoped_loader(fn _ -> {:ok, state} end, [])
      request = %{scope_predicate: nil, association: association, max_rows: 1000}

      result =
        case loader.(request) do
          {:ok, state} -> {:ok, state.rows}
          {:error, error} -> {:error, error.details.code}
        end

      assert {named, result} == {named, answer}
    end
  end

  test "a loader's error is its own" do
    loader = DeclaredFlags.scoped_loader(fn _request -> {:error, :down} end, [])
    assert loader.(%{scope_predicate: @scope, max_rows: 1000}) == {:error, :down}
    assert DeclaredFlags.scoped_loader(nil, []) == nil
  end

  defp load(scope, applied, columns) do
    state = %CandidateState{
      rows: @rows,
      complete?: true,
      protection: :locked,
      revision: applied && %{scope_predicate: applied}
    }

    loader =
      DeclaredFlags.scoped_loader(fn _ -> {:ok, state} end, collection_scope_columns: columns)

    with {:ok, state} <- loader.(%{scope_predicate: scope, max_rows: 1000}), do: {:ok, state.rows}
  end

  defp columns(type) do
    domain = %{
      source: %{
        source_table: "lines",
        columns: %{id: %{type: :integer}, tenant_id: %{type: :string}}
      }
    }

    QueryEnforcement.candidate_columns(%Operation{domain: domain},
      storage_backend: :postgresql,
      column_metadata: %{"lines" => %{"tenant_id" => %{type: type}}}
    )
  end
end
