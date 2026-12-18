defmodule Selecto.PhysicalSchema.Renderer.SQL do
  @moduledoc false

  # What the dialect renderers share: quoting, and walking a plan's operations.

  alias Selecto.PhysicalSchema.Error

  @actions %{
    "cascade" => "CASCADE",
    "restrict" => "RESTRICT",
    "set_null" => "SET NULL",
    "set_default" => "SET DEFAULT"
  }

  @doc "Renders every operation, stopping at the first that cannot be."
  def render(operations, renderer) do
    operations
    |> Enum.reduce_while({:ok, []}, fn operation, {:ok, rendered} ->
      case renderer.(operation) do
        {:ok, statements} -> {:cont, {:ok, [statements | rendered]}}
        {:error, %Error{}} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rendered} -> {:ok, rendered |> Enum.reverse() |> Enum.concat()}
      error -> error
    end
  end

  @doc "Statements as one script."
  def script(statements), do: Enum.map_join(statements, "\n", &(&1 <> ";\n"))

  def quote_name(name), do: ~s("#{String.replace(to_string(name), "\"", "\"\"")}")

  def names(names), do: Enum.map_join(names, ", ", &quote_name/1)

  @doc "A foreign key's `REFERENCES` clause, given its rendered target table."
  def references(%{references: target} = key, table) do
    ["REFERENCES #{table} (#{names(target.columns)})"]
    |> Kernel.++(action("ON DELETE", key.on_delete))
    |> Kernel.++(action("ON UPDATE", key.on_update))
    |> Enum.join(" ")
  end

  defp action(clause, value) do
    case Map.fetch(@actions, value) do
      {:ok, action} -> ["#{clause} #{action}"]
      :error -> []
    end
  end

  def constraint_name(nil), do: ""
  def constraint_name(name), do: "CONSTRAINT #{quote_name(name)} "
end
