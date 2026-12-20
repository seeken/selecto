defmodule Mix.Tasks.Selecto.Domain.Drift do
  use Mix.Task

  @shortdoc "Checks a domain against a JSON catalog snapshot without database queries"
  @moduledoc """
  Checks a JSON domain against a reusable catalog snapshot.

      mix selecto.domain.drift --domain domain.json --catalog catalog.json [--json]

  Catalog snapshots are JSON objects mapping table names to column/type objects,
  e.g. `{"orders":{"id":"bigint","total":"numeric"}}`. A relation declaring
  `source_schema` is matched against a `"schema.table"` key first, then the
  bare table name. Computed columns are not stored and are skipped.
  `--json` emits the structured report; a declared type that is not a plain
  name (an array or parameterized type) appears as its inspected string.
  Drift or invalid input fails the task with a non-zero exit status.
  """

  @impl Mix.Task
  def run(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args, strict: [domain: :string, catalog: :string, json: :boolean])

    unless rest == [] and invalid == [] and is_binary(opts[:domain]) and is_binary(opts[:catalog]) do
      Mix.raise("usage: mix selecto.domain.drift --domain PATH --catalog PATH [--json]")
    end

    domain =
      case Selecto.Domain.load_json(read!(opts[:domain])) do
        {:ok, domain} -> domain
        {:error, error} -> Mix.raise("Invalid domain: #{error.message}")
      end

    catalog =
      case Jason.decode(read!(opts[:catalog])) do
        {:ok, catalog} when is_map(catalog) -> catalog
        _ -> Mix.raise("Catalog must be a JSON object of tables and column/type objects")
      end

    unless Enum.all?(catalog, fn {_table, columns} ->
             is_map(columns) and Enum.all?(columns, fn {_column, type} -> is_binary(type) end)
           end) do
      Mix.raise("Catalog tables must map column names to database type strings")
    end

    {status, report} = Selecto.Domain.CatalogDrift.check(domain, catalog)

    if opts[:json] do
      Mix.shell().info(Jason.encode!(Map.put(report, :status, status)))
    else
      Mix.shell().info(
        "Catalog drift: #{if status == :ok, do: "clean", else: "#{length(report.drift)} issue(s)"} " <>
          "(#{report.tables_checked} tables, #{report.columns_checked} columns)"
      )

      Enum.each(report.drift, fn entry ->
        location = Enum.join(Enum.reject([entry.table, entry.column], &is_nil/1), ".")

        Mix.shell().info(
          "  #{entry.kind}: #{location} " <>
            "(domain: #{inspect(entry.domain_type)}, catalog: #{inspect(entry.catalog_type)})"
        )
      end)
    end

    if status == :error, do: Mix.raise("Catalog drift detected")
  end

  defp read!(path) do
    case File.read(path) do
      {:ok, content} -> content
      {:error, reason} -> Mix.raise("Cannot read #{path}: #{:file.format_error(reason)}")
    end
  end
end
