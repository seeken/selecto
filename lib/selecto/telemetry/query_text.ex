defmodule Selecto.Telemetry.QueryText do
  @moduledoc """
  Conservative structural compiler proof. Only this small grammar is eligible;
  unknown SQL is omitted. The public aliases are supplied by a trusted host, never
  learned from SQL. A proof is produced by exact reconstruction, not redaction.
  """
  @enforce_keys [:sql]
  defstruct [:sql, :ast]

  def compile({:native_select, fields, table}, public_fields, public_tables) do
    if fields != [] and Enum.all?(fields, &(&1 in public_fields and identifier?(&1))) and
         table in public_tables and identifier?(table) do
      sql =
        "\n        select " <>
          Enum.map_join(fields, ", ", &("selecto_root." <> &1)) <>
          "\n        from " <> table <> " selecto_root"

      %__MODULE__{sql: sql, ast: {:native_select, fields, table}}
    end
  end

  def compile({:select, fields, table, filter}, public_fields, public_tables) do
    valid =
      fields != [] and Enum.all?(fields, &(&1 in public_fields and identifier?(&1))) and
        table in public_tables and identifier?(table)

    if valid do
      base = "SELECT " <> Enum.join(fields, ", ") <> " FROM " <> table

      case filter do
        nil ->
          %__MODULE__{sql: base, ast: {:select, fields, table, nil}}

        {:eq, field} ->
          if field in public_fields and identifier?(field),
            do: %__MODULE__{
              sql: base <> " WHERE " <> field <> " = ?",
              ast: {:select, fields, table, filter}
            }

        _ ->
          nil
      end
    end
  end

  def compile(_, _, _), do: nil

  def prove(sql, ast, fields, tables) do
    case compile(ast, fields, tables) do
      %__MODULE__{sql: ^sql} = proof -> proof
      _ -> nil
    end
  end

  @doc false
  def native(%{set: set, domain: domain}, sql, fields, tables) when is_map(set) do
    # Admit only plain public physical projections. All richer forms fail closed.
    simple =
      Enum.all?(set, fn {key, value} ->
        key in [
          :selected,
          :timezone,
          :read_today,
          :host_timezone,
          :host_clock,
          :read_clock_resolved,
          :read_checkout_timeout
        ] or
          value in [nil, false, [], %{}]
      end)

    table = get_in(domain, [:source, :source_table])

    if simple,
      do:
        prove(
          IO.iodata_to_binary(sql),
          {:native_select, set[:selected] || [], table},
          fields,
          tables
        )
  rescue
    _ -> nil
  end

  def native(_, _, _, _), do: nil

  def verify(%__MODULE__{sql: sql, ast: ast}, fields, tables), do: prove(sql, ast, fields, tables)
  def verify(_, _, _), do: nil

  defp identifier?(s), do: is_binary(s) and Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, s)
end
