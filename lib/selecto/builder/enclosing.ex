defmodule Selecto.Builder.Enclosing do
  @moduledoc false

  # The queries around the one being compiled, the innermost first, kept in the
  # compiling process. A nested query names a field of a query around it by the
  # field's path there, which only that query can turn into the name that its SQL
  # gives the joined relation.

  alias Selecto.PathAliases

  @key :selecto_enclosing_queries

  @doc "Compiles `selecto`, which encloses every query compiled within `fun`."
  @spec within(Selecto.Types.t(), (-> result)) :: result when result: term()
  def within(selecto, fun) do
    outer = Process.get(@key, [])
    Process.put(@key, [selecto | outer])

    try do
      fun.()
    after
      if outer == [], do: Process.delete(@key), else: Process.put(@key, outer)
    end
  end

  @doc """
  The relation and column that `path` has in the SQL of the nearest query that
  joins it over several associations.
  """
  @spec column(String.t()) :: {String.t(), String.t()} | nil
  def column(path) do
    @key
    |> Process.get([])
    |> Enum.find_value(fn query -> joined_column(query, PathAliases.full_path(query, path)) end)
  end

  @doc """
  The relation and column that the field `path` has in the SQL of `selecto`, if it
  is joined over several associations. The path of any other field is its SQL name.
  """
  @spec joined_column(Selecto.Types.t(), String.t()) :: {String.t(), String.t()} | nil
  def joined_column(selecto, path) do
    with [_, _, _ | _] <- String.split(path, "."),
         %{^path => %{requires_join: join, field: column} = field} <- Selecto.columns(selecto),
         false <- is_map_key(field, :select) or is_map_key(field, :computed) do
      {to_string(join), to_string(column)}
    else
      _sql_name -> nil
    end
  end
end
