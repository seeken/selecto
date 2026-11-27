defmodule Selecto.TestSQLParams do
  @moduledoc false

  alias Selecto.SQL.Params

  def finalize(fragments, opts \\ []) do
    Params.finalize(
      fragments,
      Keyword.put_new(opts, :adapter, SelectoDBPostgreSQL.Adapter)
    )
  end

  def finalize_with_ctes(fragments, opts \\ []) do
    Params.finalize_with_ctes(
      fragments,
      Keyword.put_new(opts, :adapter, SelectoDBPostgreSQL.Adapter)
    )
  end
end
