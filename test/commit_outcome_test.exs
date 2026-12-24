defmodule Selecto.CommitOutcomeTest do
  # What a transaction says when its COMMIT fails. Needs no server: the adapter answers
  # as the database adapters do.
  use ExUnit.Case, async: true

  alias Selecto.Error
  alias Selecto.Transaction

  @message "The connection was lost while the write was being saved. It may have been saved."

  defmodule Adapter do
    def connect(answer), do: {:ok, answer}

    def transaction(answer, callback, _opts) do
      _value = callback.(answer)
      send(self(), :committed)
      answer
    end

    def rollback(_connection, reason), do: throw({:rollback, reason})

    def execute(_connection, _query, _params, _opts), do: {:ok, %{rows: [], columns: []}}
  end

  defp engine(answer) do
    Selecto.configure!(
      %{
        name: "Orders",
        source: %{
          source_table: "orders",
          primary_key: :id,
          fields: [:id],
          columns: %{id: %{type: :integer}},
          associations: %{}
        },
        schemas: %{},
        joins: %{}
      },
      answer,
      adapter: Adapter,
      validate: false
    )
  end

  defp failed(sqlstate),
    do: {:error, Error.query_error("rejected", nil, [], %{sqlstate: sqlstate})}

  test "the error has one code, one message and no other detail" do
    for error <- [
          Error.transaction_outcome_unknown(),
          Selecto.Write.Error.transaction_outcome_unknown()
        ] do
      assert error.type == :transaction_outcome_unknown
      assert error.message == @message
      assert error.details == %{transaction_state: :unknown}
    end

    assert Error.transaction_outcome_unknown().code == :transaction_outcome_unknown

    assert Error.normalize(Selecto.Write.Error.transaction_outcome_unknown()) ==
             Error.transaction_outcome_unknown()
  end

  test "a COMMIT without an answer, or with one that does not say, is of unknown outcome" do
    for answer <- [
          {:error, %DBConnection.ConnectionError{message: "secret host"}},
          {:error, Error.connection_error("lost")},
          {:error, Error.timeout_error("late")},
          failed("08006"),
          failed("40003"),
          failed("57P01"),
          failed("57P02"),
          failed("57P03"),
          failed("58030")
        ] do
      assert {:error, error} = Selecto.transaction(engine(answer), fn _tx -> :done end)
      assert error == Error.transaction_outcome_unknown()
      assert_received :committed
      refute_received :committed
    end
  end

  test "a COMMIT that the database refuses has the error of the refusal" do
    for sqlstate <- ~w(23503 23505 40001 40P01 57014) do
      assert {:error, %Error{type: :query_error} = error} =
               Selecto.transaction(engine(failed(sqlstate)), fn _tx -> :done end)

      assert error.details.sqlstate == sqlstate
      assert Transaction.commit_refused?(error)
    end

    # COMMIT was answered with ROLLBACK.
    assert {:error, %Error{code: :transaction_rollback}} =
             Selecto.transaction(engine({:error, :rollback}), fn _tx -> :done end)
  end

  test "the end of a read's own transaction has nothing to save" do
    lost = {:error, Error.connection_error("lost", %{adapter: :fixture})}

    assert {:error, %Error{type: :connection_error, message: "lost"} = error} =
             Transaction.run(engine(lost), fn _tx -> :rows end, selecto_read_transaction: true)

    assert error.details == %{adapter: :fixture}
  end
end
