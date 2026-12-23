defmodule Selecto.PhysicalSchema.SkipScan do
  @moduledoc """
  PostgreSQL 18+ B-tree Skip Scan composite index advisor.

  PostgreSQL 18 introduced native B-tree Skip Scan, allowing a composite B-tree
  index `(a, b, c)` to serve queries filtering on `(a, c)` or `(b, c)` by
  skipping across distinct values of the omitted leading/intermediate column(s)
  when those columns have bounded cardinality.

  When targeting PostgreSQL 18+, this module detects non-unique secondary B-tree
  indexes whose columns are a strict ordered subsequence of a wider B-tree index
  on the same table and predicate, emitting actionable advisories (or optionally
  eliding redundant index creations when `deduplicate_skip_scan: true` is set).
  """

  alias Selecto.PhysicalSchema
  alias Selecto.PhysicalSchema.Expression

  @type finding :: %{
          kind: :skip_scan_redundant_index,
          schema: String.t(),
          table: String.t(),
          name: String.t(),
          covered_by: String.t(),
          columns: [String.t()],
          skipped_columns: [String.t()],
          min_pg_version: 18,
          message: String.t()
        }

  @doc "Analyzes every table in `schema` for PG 18+ B-tree Skip Scan index redundancy."
  @spec analyze_schema(PhysicalSchema.t()) :: [finding()]
  def analyze_schema(%PhysicalSchema{tables: tables}) do
    Enum.flat_map(tables, &analyze_table/1)
  end

  @doc "Analyzes one table's declared B-tree indexes for Skip Scan redundancy."
  @spec analyze_table(PhysicalSchema.table()) :: [finding()]
  def analyze_table(%{schema: schema, table: table, indexes: indexes}) when is_list(indexes) do
    btrees =
      indexes
      |> Enum.filter(&btree?/1)
      |> Enum.sort_by(&{length(&1.columns), &1.name})

    for idx <- btrees,
        not idx.unique,
        cover = find_covering_index(idx, btrees),
        not is_nil(cover) do
      skipped = skipped_columns(cover.columns, idx.columns)

      %{
        kind: :skip_scan_redundant_index,
        schema: schema,
        table: table,
        name: idx.name,
        covered_by: cover.name,
        columns: idx.columns,
        skipped_columns: skipped,
        min_pg_version: 18,
        message:
          "PG 18+ B-tree Skip Scan on #{cover.name} (#{Enum.join(cover.columns, ", ")}) " <>
            "can serve #{idx.name} (#{Enum.join(idx.columns, ", ")}) by skipping " <>
            "#{Enum.join(skipped, ", ")}; consider omitting the duplicate index when skipped column cardinality is low."
      }
    end
  end

  def analyze_table(_), do: []

  @doc """
  Returns true when `cover_cols` can serve `target_cols` via PG 18+ B-tree Skip Scan:
  `target_cols` is a non-empty ordered subsequence of `cover_cols` with at least one
  omitted column preceding a matched column (so Skip Scan—not plain prefix scan—applies,
  or plain prefix scan when trailing columns differ).
  """
  @spec covered_by_skip_scan?([String.t()], [String.t()]) :: boolean()
  def covered_by_skip_scan?(cover_cols, target_cols)
      when is_list(cover_cols) and is_list(target_cols) do
    length(cover_cols) > length(target_cols) and
      target_cols != [] and
      ordered_subsequence?(cover_cols, target_cols)
  end

  defp find_covering_index(idx, candidates) do
    pred = Expression.normalize(idx.predicate)

    Enum.find(candidates, fn cand ->
      cand.name != idx.name and
        Expression.normalize(cand.predicate) == pred and
        covered_by_skip_scan?(cand.columns, idx.columns)
    end)
  end

  defp btree?(%{method: method, columns: cols}) when is_list(cols) and cols != [] do
    String.downcase(to_string(method || "btree")) == "btree"
  end

  defp btree?(_), do: false

  defp ordered_subsequence?(_cover, []), do: true
  defp ordered_subsequence?([], _target), do: false
  defp ordered_subsequence?([h | ct], [h | tt]), do: ordered_subsequence?(ct, tt)
  defp ordered_subsequence?([_ | ct], target), do: ordered_subsequence?(ct, target)

  defp skipped_columns(cover_cols, target_cols) do
    do_skipped(cover_cols, target_cols, [])
  end

  defp do_skipped(_cover, [], acc), do: Enum.reverse(acc)
  defp do_skipped([], _target, acc), do: Enum.reverse(acc)
  defp do_skipped([h | ct], [h | tt], acc), do: do_skipped(ct, tt, acc)
  defp do_skipped([h | ct], target, acc), do: do_skipped(ct, target, [h | acc])
end
