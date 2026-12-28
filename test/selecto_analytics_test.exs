defmodule Selecto.AnalyticsTest do
  use ExUnit.Case, async: true

  alias Selecto.Analytics.{Pipeline, TransformRegistry, Unit}
  alias Selecto.Domain

  test "normalizes quantitative metadata and projects it to consumers" do
    domain =
      domain(%{type: :decimal, unit: %{"kind" => "Currency", "code" => "usd"}, behavior: "FLOW"})

    assert {:ok, normalized, _} = Domain.validate_runtime(domain)
    assert normalized.source.columns.amount.unit == %{kind: :currency, code: "USD"}
    assert normalized.source.columns.amount.behavior == :flow
    assert {:ok, contract, _} = Domain.query_contract(normalized)

    assert %{unit: %{kind: :currency, code: "USD"}, behavior: :flow} =
             Enum.find(contract.fields, &(&1.id == "amount"))

    v3 = %{
      "schema_version" => 3,
      "name" => "quantitative",
      "source" => %{
        "source_table" => "measurements",
        "primary_key" => "id",
        "rows" => "shared",
        "columns" => %{
          "id" => %{"type" => "integer"},
          "amount" => %{
            "type" => "decimal",
            "unit" => %{"kind" => "currency", "code" => "USD"},
            "behavior" => "flow"
          }
        }
      }
    }

    assert {:ok, _, _} = Domain.validate(v3)
  end

  test "rejects malformed and non-numeric quantitative annotations" do
    for column <- [
          %{type: :string, unit: %{kind: :count}},
          %{type: :decimal, unit: %{kind: :currency, code: "US1"}},
          %{type: :decimal, unit: %{kind: :mass, code: "kg", scale: :whole}},
          %{type: :decimal, behavior: :unknown},
          %{type: :decimal, unit: nil}
        ] do
      assert {:error, diagnostics} = Domain.validate_runtime(domain(column))
      assert Enum.any?(diagnostics.errors, &(&1.code == :invalid_quantitative_column))
    end

    for bad_col <- [
          %{
            "type" => "decimal",
            "unit" => %{"kind" => "mass", "code" => "kg", "scale" => "whole"}
          },
          %{"type" => "decimal", "behavior" => "unknown"},
          %{"type" => "decimal", "unit" => nil}
        ] do
      v3 = %{
        "schema_version" => 3,
        "name" => "quantitative",
        "source" => %{
          "source_table" => "measurements",
          "primary_key" => "id",
          "rows" => "shared",
          "columns" => %{"id" => %{"type" => "integer"}, "amount" => bad_col}
        }
      }

      assert {:error, diagnostics} = Domain.validate(v3)
      assert diagnostics.errors != []
    end
  end

  test "aggregate units and transform eligibility follow semantics" do
    currency = %{kind: :currency, code: "USD"}
    assert {:ok, %{kind: :count}} = Unit.aggregate_unit(currency, :count)
    assert {:ok, ^currency} = Unit.aggregate_unit(currency, :sum)
    refute Unit.compatible?(currency, %{kind: :currency, code: "EUR"})
    assert TransformRegistry.allows?(:cumulative, currency, :flow)
    refute TransformRegistry.allows?(:cumulative, currency, :stock)

    assert {:ok, %{kind: :percentage, scale: :whole}} =
             TransformRegistry.result_unit(:percent_change, currency, :flow)

    refute TransformRegistry.allows?(:percentage_point_change, currency, :flow)
  end

  test "pipeline computes ordered, chained transforms with provenance" do
    unit = %{kind: :count}

    assert {:ok, result} =
             Pipeline.apply(
               [10, nil, 30, 60],
               [%{type: :moving_average, parameters: %{window: 2}}, :percent_change],
               unit,
               :flow
             )

    assert Enum.map(result.points, & &1.value) == [nil, nil, nil, 50.0]
    assert Enum.map(result.points, & &1.raw_value) == [10.0, nil, 30.0, 60.0]
    assert result.unit == %{kind: :percentage, scale: :whole}
    assert length(result.transforms) == 2
    assert Enum.all?(result.points, &(length(&1.derivation) == 2))
  end

  test "pipeline preserves null semantics and rejects invalid parameters" do
    assert {:ok, %{unit: nil, points: [%{value: 2}]}} = Pipeline.apply([2], [], nil, nil)

    assert {:ok, %{points: points}} =
             Pipeline.apply([1, nil, 2], [:cumulative], %{kind: :count}, :flow)

    assert Enum.map(points, & &1.value) == [1.0, nil, 3.0]
    assert {:error, _} = Pipeline.apply([1, 2], [:cumulative], %{kind: :count}, :stock)

    assert {:error, _} =
             Pipeline.apply(
               [1, 2],
               [%{type: :moving_average, parameters: %{window: 1}}],
               %{kind: :count},
               nil
             )

    assert {:error, _} =
             Pipeline.apply(
               [1, 2],
               [%{type: :exponential_moving_average, parameters: %{alpha: 0}}],
               %{kind: :count},
               nil
             )

    assert {:error, _} = Pipeline.apply([1, "oops"], [], %{kind: :count}, nil)

    assert {:error, _} =
             Pipeline.apply([1], List.duplicate(:percent_of_total, 9), %{kind: :count}, nil)
  end

  test "pipeline accepts numeric strings with a leading or trailing decimal point" do
    assert {:ok, %{points: points}} =
             Pipeline.apply([".5", "1.", "-.5"], [:cumulative], %{kind: :count}, :flow)

    assert Enum.map(points, & &1.value) == [0.5, 1.5, 1.0]
    assert {:error, _} = Pipeline.apply(["1e3"], [], %{kind: :count}, :flow)
  end

  test "pipeline preserves raw integers beyond the exact float range" do
    values = [9_007_199_254_740_993, nil, -9_007_199_254_740_993]
    assert {:ok, %{points: points}} = Pipeline.apply(values, [], %{kind: :count}, nil)
    assert Enum.map(points, & &1.raw_value) === values
    assert Enum.map(points, & &1.value) === values
  end

  test "portable transform math matches Perl boundary cases" do
    count = %{kind: :count}
    flow = :flow
    values = [2, 4, 6]

    for {transform, expected} <- [
          {:percent_of_total, [16.666666666666664, 33.33333333333333, 50.0]},
          {:percent_change, [nil, 100.0, 50.0]},
          {:index_to_first, [100.0, 200.0, 300.0]},
          {:cumulative, [2.0, 6.0, 12.0]},
          {%{type: :moving_average, parameters: %{window: 2}}, [2.0, 3.0, 5.0]},
          {%{type: :exponential_moving_average, parameters: %{alpha: 0.5}}, [2.0, 3.0, 4.5]},
          {:min_max, [0.0, 50.0, 100.0]}
        ] do
      assert {:ok, result} = Pipeline.apply(values, [transform], count, flow)

      assert Enum.zip_with(result.points, expected, fn point, expected ->
               if is_nil(expected),
                 do: is_nil(point.value),
                 else: abs(point.value - expected) < 1.0e-10
             end)
             |> Enum.all?()
    end

    assert {:ok, %{points: [%{value: nil}, %{value: 0.25}]}} =
             Pipeline.apply(
               [0.25, 0.5],
               [:percentage_point_change],
               %{kind: :percentage, scale: :fraction},
               nil
             )
  end

  test "window and adjacent transforms preserve gaps, order and floating point sums" do
    values = [nil, 0, 0.0, -0.0, 1.0e16, 1.0, -1.0e16, nil, -3, 2.5]
    values = List.duplicate(values, 8) |> List.flatten()

    for size <- [0, 1, 2, 10, length(values)], window <- [2, 7, 65, 365] do
      input = Enum.take(values, size)

      expected =
        input
        |> Enum.with_index()
        |> Enum.map(fn
          {nil, _index} ->
            nil

          {_value, index} ->
            sample =
              input |> Enum.slice(max(0, index - window + 1)..index) |> Enum.reject(&is_nil/1)

            Enum.sum(sample) / length(sample)
        end)

      transform = %{type: :moving_average, parameters: %{window: window}}
      assert {:ok, result} = Pipeline.apply(input, [transform], %{kind: :count}, :flow)
      assert Enum.map(result.points, & &1.value) === expected

      for {transform, unit} <- [
            {:percent_change, %{kind: :count}},
            {:percentage_point_change, %{kind: :percentage, scale: :fraction}}
          ] do
        expected =
          input
          |> Enum.with_index()
          |> Enum.map(fn {value, index} ->
            previous = if index == 0, do: nil, else: Enum.at(input, index - 1)

            cond do
              is_nil(value) or is_nil(previous) -> nil
              transform == :percent_change and previous == 0 -> nil
              transform == :percent_change -> (value - previous) / previous * 100
              true -> value - previous
            end
          end)

        assert {:ok, result} = Pipeline.apply(input, [transform], unit, :flow)
        assert Enum.map(result.points, & &1.value) === expected
      end
    end
  end

  test "apply_series and apply_column match apply/4 and avoid moving_average cancellation" do
    unit = %{kind: "currency", code: "USD"}
    input = [2, 4, nil, Decimal.new("8.00"), "10"]

    transforms = [
      %{"type" => "moving_average", "parameters" => %{"window" => 3}},
      "percent_change"
    ]

    {:ok, full} = Pipeline.apply(input, transforms, unit, "flow")
    {:ok, series} = Pipeline.apply_series(input, transforms, unit, "flow")
    rows = Enum.with_index(input, fn v, i -> [i, v] end)
    {:ok, col} = Pipeline.apply_column(rows, 1, transforms, unit, "flow")

    assert series.unit == full.unit
    assert col.unit == full.unit
    assert series.raw_values == Enum.map(full.points, & &1.raw_value)
    assert col.raw_values == series.raw_values

    full.points
    |> Enum.map(& &1.value)
    |> Enum.zip(series.values)
    |> Enum.each(fn
      {nil, got} -> assert is_nil(got)
      {want, got} -> assert_in_delta got, want, 1.0e-12
    end)

    assert col.values == series.values

    spike = [1.0e15 | List.duplicate(1.0, 19)]

    {:ok, ma} =
      Pipeline.apply_series(
        spike,
        [%{"type" => "moving_average", "parameters" => %{"window" => 5}}],
        unit,
        "flow"
      )

    for v <- Enum.drop(ma.values, 5) do
      assert v == 1.0
    end
  end

  test "native Rust NIF handles decimals, integers, floats, and columns identically" do
    unit = %{kind: :currency, code: "USD"}

    decimals = [
      Decimal.new("10.50"),
      nil,
      Decimal.new("30.25"),
      Decimal.new("-5.00"),
      Decimal.new("44.25")
    ]

    rows = Enum.with_index(decimals, fn d, i -> [i, d] end)
    transforms = [%{type: :moving_average, parameters: %{window: 3}}, :percent_change]

    assert {:ok, s} = Pipeline.apply_series(decimals, transforms, unit, :flow)
    assert {:ok, c} = Pipeline.apply_column(rows, 1, transforms, unit, :flow)
    assert s.raw_values == [10.5, nil, 30.25, -5.0, 44.25]
    assert c.raw_values == s.raw_values
    assert c.values == s.values

    # Check explicit fallback behavior on string/exotic inputs
    assert {:ok, mixed} =
             Pipeline.apply_series(["10.5", Decimal.new("20.5")], [:cumulative], unit, :flow)

    assert mixed.values == [10.5, 31.0]

    # Check all 9 transforms via apply_series
    for {tr, u, b} <- [
          {[:percent_of_total], unit, :flow},
          {[:percent_change], unit, :flow},
          {[:percentage_point_change], %{kind: :percentage, scale: :whole}, nil},
          {[:index_to_first], unit, :flow},
          {[:cumulative], unit, :flow},
          {[%{type: :moving_average, parameters: %{window: 2}}], unit, :flow},
          {[%{type: :exponential_moving_average, parameters: %{alpha: 0.4}}], unit, :flow},
          {[:min_max], unit, :flow},
          {[:z_score], unit, :flow}
        ] do
      assert {:ok, res} = Pipeline.apply_series([10, nil, 20, 40, 0, -10], tr, u, b)
      assert length(res.values) == 6
    end
  end

  test "native delimited encoder matches canonical CSV/TSV quoting, formula, JSON, and fallback rules" do
    alias Selecto.Analytics.Native

    headers = ["id", "label", "exact", "nested", "formula", "empty"]

    rows = [
      [1, "Renée\t東京", "1.2500", [%{"code" => "A", "value" => 3}], "=2+2", nil],
      [2, "Renée, 東京", "-0.5000", %{"k" => "v", "a" => [1, 2]}, "+SUM(1,2)", "x"],
      [3, "line\nbreak", "12", [], "@cmd", "say \"hi\""],
      [4, "plain", "0.0001", %{"nested" => %{"deep" => [true, false, nil]}}, "-1", ""],
      [5, "  =spaced", -42, %{}, %{"z" => "a\"b\\c\n", "a" => 1, "m" => 2}, true],
      [6, "\u00a0+nbsp", 123_456_789_012, [1, 2], ["a", "b"], false]
    ]

    if Native.loaded?() do
      assert {:ok, csv} = Native.encode_delimited(headers, rows, 6, ?,)

      expected_lines = [
        "id,label,exact,nested,formula,empty",
        "1,\"Renée\t東京\",1.2500,\"[{\"\"code\"\":\"\"A\"\",\"\"value\"\":3}]\",'=2+2,",
        "2,\"Renée, 東京\",'-0.5000,\"{\"\"a\"\":[1,2],\"\"k\"\":\"\"v\"\"}\",\"'+SUM(1,2)\",x",
        "3,\"line\nbreak\",12,[],'@cmd,\"say \"\"hi\"\"\"",
        "4,plain,0.0001,\"{\"\"nested\"\":{\"\"deep\"\":[true,false,null]}}\",'-1,",
        "5,'  =spaced,'-42,{},\"{\"\"a\"\":1,\"\"m\"\":2,\"\"z\"\":\"\"a\\\"\"b\\\\c\\n\"\"}\",true",
        "6,\"'\u00a0+nbsp\",123456789012,\"[1,2]\",\"[\"\"a\"\",\"\"b\"\"]\",false"
      ]

      assert csv == Enum.join(expected_lines, "\r\n") <> "\r\n"

      # Fallback on invalid UTF-8, structs, floats, and non-binary map keys
      assert :fallback = Native.encode_delimited(["a"], [[<<0xFF, 0xFE>>]], 1, ?,)
      assert :fallback = Native.encode_delimited(["a"], [[%{"k" => <<0xFF>>}]], 1, ?,)
      assert :fallback = Native.encode_delimited(["a"], [[Decimal.new("1.5")]], 1, ?,)
      assert :fallback = Native.encode_delimited(["a"], [[%{atom_key: 1}]], 1, ?,)
      assert :fallback = Native.encode_delimited(["a"], [[1.5]], 1, ?,)
    else
      assert :fallback = Native.encode_delimited(headers, rows, 6, ?,)
    end
  end

  defp drain_chunks([], _sep, _max_bytes, acc), do: Enum.reverse(acc)

  defp drain_chunks(rows, sep, max_bytes, acc) do
    assert {:ok, chunk, rest} =
             Selecto.Analytics.Native.encode_delimited_chunk(rows, 4, sep, max_bytes)

    drain_chunks(rest, sep, max_bytes, [chunk | acc])
  end

  test "native chunk encoder concatenates to the one-shot delimited body" do
    alias Selecto.Analytics.Native

    headers = ["id", "label", "nested", "formula"]

    rows =
      for i <- 1..2_500 do
        [
          i,
          "Renée, #{i}\n東京",
          %{"z" => i, "a" => [i, nil]},
          Enum.at(["=x", " -y", "\u00a0@z", "ok"], rem(i, 4))
        ]
      end

    if Native.loaded?() do
      for sep <- [?,, ?\t] do
        {:ok, whole} = Native.encode_delimited(headers, rows, 4, sep)
        {:ok, header} = Native.encode_delimited(headers, [], 4, sep)

        for max_bytes <- [1, 100, 4_096, 65_536, 10_000_000] do
          chunks = drain_chunks(rows, sep, max_bytes, [])
          assert IO.iodata_to_binary([header | chunks]) == whole

          # Each chunk stops at the first row that reaches max_bytes.
          for chunk <- Enum.drop(chunks, -1), do: assert(byte_size(chunk) >= max_bytes)
        end
      end

      # The rest is the caller's own tail, not a copy.
      tail = Enum.drop(rows, 1)
      assert {:ok, _chunk, rest} = Native.encode_delimited_chunk(rows, 4, ?,, 1)
      assert :erts_debug.same(rest, tail)

      assert {:ok, "a\r\n", []} = Native.encode_delimited_chunk([["a"]], 1, ?,, 65_536)
      assert {:ok, "", []} = Native.encode_delimited_chunk([], 3, ?,, 65_536)
      assert {:ok, "1\r\n", [2]} = Native.encode_delimited_chunk([[1] | [2]], 1, ?,, 1)
      assert :fallback = Native.encode_delimited_chunk([[1] | :improper], 1, ?,, 65_536)
      assert :fallback = Native.encode_delimited_chunk([[Decimal.new("1.5")]], 1, ?,, 65_536)
      assert :fallback = Native.encode_delimited_chunk([[1, 2]], 1, ?,, 65_536)
      assert {:ok, _, []} = Native.encode_delimited_chunk(rows, 4, ?,, 2_000_000)
    else
      assert :fallback = Native.encode_delimited_chunk(rows, 4, ?,, 65_536)
    end
  end

  defp domain(column) do
    %{
      name: "Quantitative",
      source: %{
        source_table: "measurements",
        primary_key: :id,
        fields: [:id, :amount],
        columns: %{id: %{type: :integer}, amount: column},
        associations: %{}
      },
      schemas: %{},
      joins: %{}
    }
  end
end
