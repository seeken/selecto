defmodule SelectoUpdato.ColumnCatalogTest do
  use ExUnit.Case, async: true

  test "non-map operation domains leave catalog options unchanged" do
    for domain <- [nil, "invalid", [:invalid]] do
      operation = %SelectoUpdato.Operation{domain: domain, type: :insert, query_enforcement: %{}}
      opts = [column_metadata: %{"known" => %{}}]
      assert SelectoUpdato.ColumnCatalog.put(opts, operation, %Selecto{}) == opts
      assert SelectoUpdato.ColumnCatalog.put([], operation, %Selecto{}) == []
    end
  end
end
