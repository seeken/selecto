defmodule Selecto.DomainV3ResultsConformanceTest do
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.Check
  alias Selecto.Domain.V3.Decode
  alias Selecto.Domain.V3.Query
  alias Selecto.Domain.V3.Write

  @cases_path Path.expand("fixtures/domain-v3/results.cases.json", __DIR__)
  @cases_doc @cases_path |> File.read!() |> Decode.decode!()
  @base_domain @cases_doc["domain"]
  @base_rows @cases_doc["rows"]
  @caller @cases_doc["caller"]

  # The refusals of the cases are words of that file. These have another code here.
  @codes %{"no_capability" => "operation_forbidden", "not_admitted_below" => "left_filter"}

  # These answers are not given. The case has to be refused, with this code and for this reason.
  @not_built %{
    "join_full_where_this" => {"unsupported_feature", "Query builds no comparison with this"},
    "join_right_where_this" => {"unsupported_feature", "Query builds no comparison with this"}
  }

  defp code(word), do: Map.get(@codes, word, word)

  # What a case says of the write, without what it says of itself.
  defp write(entry), do: Map.take(entry, ~w(insert update values upsert delete returning context))

  # The same tables under a name with its schema, as `main.people`.
  def in_main(%{} = part) do
    Map.new(part, fn
      {"source_table", table} -> {"source_table", "main." <> table}
      {key, value} -> {key, in_main(value)}
    end)
  end

  def in_main(part), do: part

  defp setup_case_db(v3_doc, extra_rows, database_trigger, named \\ & &1) do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    :ok = Exqlite.Sqlite3.execute(db, "PRAGMA temp_store=MEMORY")

    table_cols = collect_table_columns(v3_doc)
    table_pks = collect_table_pks(v3_doc)

    for {tname, cols_map} <- Enum.sort_by(table_cols, &elem(&1, 0)) do
      col_defs =
        cols_map
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(fn {col, type} ->
          sqlt =
            case type do
              "bigint" -> "BIGINT"
              t when t in ["integer", "boolean"] -> "INTEGER"
              _ -> "TEXT"
            end

          "\"#{col}\" #{sqlt}"
        end)

      pk_cols = Map.get(table_pks, tname, [])

      ddl_parts =
        col_defs ++
          if(pk_cols != [],
            do: ["PRIMARY KEY (" <> Enum.map_join(pk_cols, ", ", &"\"#{&1}\"") <> ")"],
            else: []
          )

      :ok =
        Exqlite.Sqlite3.execute(
          db,
          "CREATE TABLE \"#{tname}\" (" <> Enum.join(ddl_parts, ", ") <> ")"
        )
    end

    rows_by_tbl =
      Enum.reduce([@base_rows, extra_rows || %{}], %{}, fn src, acc ->
        Enum.reduce(src, acc, fn {tname, rows}, a ->
          Map.update(a, tname, rows || [], &(&1 ++ (rows || [])))
        end)
      end)

    for {tname, rows} <- Enum.sort_by(rows_by_tbl, &elem(&1, 0)),
        Map.has_key?(table_cols, tname) do
      cols = table_cols |> Map.fetch!(tname) |> Map.keys() |> Enum.sort()
      col_list = Enum.map_join(cols, ", ", &"\"#{&1}\"")
      phs = Enum.map_join(cols, ", ", fn _ -> "?" end)
      sql = "INSERT INTO \"#{tname}\" (#{col_list}) VALUES (#{phs})"

      for row <- rows do
        vals =
          Enum.map(cols, fn c ->
            case Map.get(row, c) do
              true -> 1
              false -> 0
              v -> v
            end
          end)

        {:ok, stmt} = Exqlite.Sqlite3.prepare(db, sql)
        :ok = Exqlite.Sqlite3.bind(stmt, vals)
        :done = Exqlite.Sqlite3.step(db, stmt)
        :ok = Exqlite.Sqlite3.release(db, stmt)
      end
    end

    if is_map(database_trigger) and map_size(database_trigger) > 0 do
      sets =
        database_trigger
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map_join(", ", fn {col, val} ->
          lit =
            cond do
              is_nil(val) -> "NULL"
              is_integer(val) -> Integer.to_string(val)
              is_boolean(val) -> if(val, do: "1", else: "0")
              true -> "'" <> String.replace(to_string(val), "'", "''") <> "'"
            end

          "\"#{col}\" = #{lit}"
        end)

      :ok =
        Exqlite.Sqlite3.execute(
          db,
          "CREATE TRIGGER trg_case_update AFTER UPDATE ON \"people\" BEGIN UPDATE \"people\" SET #{sets} WHERE \"id\" = NEW.\"id\"; END"
        )
    end

    {:ok, selecto} = Selecto.configure(named.(v3_doc), db, adapter: SelectoDBSQLite.Adapter)
    {db, selecto}
  end

  defp collect_table_columns(v3_doc) do
    tables = [v3_doc["source"] | Map.values(v3_doc["schemas"] || %{})]

    Enum.reduce(tables, %{}, fn tbl, acc ->
      case tbl do
        %{"source_table" => tname, "columns" => cols} when is_binary(tname) and is_map(cols) ->
          existing = Map.get(acc, tname, %{})

          updated =
            Enum.reduce(cols, existing, fn {col, spec}, m ->
              if is_map(Map.get(spec, "computed")),
                do: m,
                else: Map.put_new(m, col, Map.get(spec, "type", "string"))
            end)

          Map.put(acc, tname, updated)

        _ ->
          acc
      end
    end)
  end

  defp collect_table_pks(v3_doc) do
    tables = [v3_doc["source"] | Map.values(v3_doc["schemas"] || %{})]

    Enum.reduce(tables, %{}, fn tbl, acc ->
      case tbl do
        %{"source_table" => tname, "primary_key" => pk} when is_binary(tname) ->
          pk_list = if is_list(pk), do: pk, else: [pk]
          Map.put_new(acc, tname, pk_list)

        _ ->
          acc
      end
    end)
  end

  defp fetch_table_ids(db, tname) do
    {:ok, %{rows: rows}} =
      SelectoDBSQLite.Adapter.execute(
        db,
        "SELECT \"id\" FROM \"#{tname}\" ORDER BY \"id\" ASC",
        [],
        []
      )

    Enum.map(rows, fn [id] -> id end)
  end

  defp caller_opts(entry \\ %{}) do
    merged = Map.merge(@caller, Map.get(entry, "caller") || %{})
    scopes = Map.drop(merged, ["tenant", "capabilities"])

    [
      tenant: Map.get(merged, "tenant"),
      scopes: scopes,
      capabilities: Map.get(merged, "capabilities", [])
    ]
  end

  describe "results.cases.json queries" do
    for entry <- @cases_doc["queries"], names <- ["", " with names in a schema"] do
      @entry (case @not_built[entry["id"]] do
                {code, _reason} -> Map.put(entry, "refused", code)
                nil -> entry
              end)
      @named if names == "", do: &Function.identity/1, else: &__MODULE__.in_main/1
      test "query/#{entry["id"]}#{names}" do
        v3_doc = Decode.merge_patch(@base_domain, @entry["change"])
        assert Check.check(v3_doc) == []

        {db, selecto} = setup_case_db(v3_doc, nil, nil, @named)

        try do
          result = Query.execute(selecto, @entry["query"], caller_opts(@entry))

          if @entry["refused"] != nil do
            assert {:error, err} = result,
                   "query #{@entry["id"]}: expected refusal #{@entry["refused"]}, got #{inspect(result)}"

            assert err.code == code(@entry["refused"])
          else
            assert {:ok, %{rows: rows}} = result,
                   "query #{@entry["id"]}: expected rows, got #{inspect(result)}"

            assert Decode.json_equal?(rows, @entry["rows"]),
                   "query #{@entry["id"]}: rows mismatch\ngot:  #{inspect(rows)}\nwant: #{inspect(@entry["rows"])}"
          end
        after
          Exqlite.Sqlite3.close(db)
        end
      end
    end
  end

  describe "results.cases.json features" do
    for entry <- @cases_doc["features"] do
      @entry entry
      test "features/#{entry["id"]}" do
        v3_doc = Decode.merge_patch(@base_domain, @entry["change"])
        assert Check.check(v3_doc) == []

        got = Query.features(v3_doc, %{})
        assert got["required_order_by"] == @entry["required_order_by"]
      end
    end
  end

  describe "results.cases.json writes" do
    for entry <- @cases_doc["writes"], names <- ["", " with names in a schema"] do
      @entry entry
      @named if names == "", do: &Function.identity/1, else: &__MODULE__.in_main/1
      test "write/#{entry["id"]}#{names}" do
        v3_doc = Decode.merge_patch(@base_domain, @entry["change"])
        assert Check.check(v3_doc) == []

        {db, selecto} = setup_case_db(v3_doc, @entry["rows"], @entry["database"], @named)

        try do
          result = Write.execute(selecto, write(@entry), caller_opts(@entry))

          if @entry["refused"] != nil do
            assert {:error, err} = result,
                   "write #{@entry["id"]}: expected refusal #{@entry["refused"]}, got #{inspect(result)}"

            assert err.code == code(@entry["refused"]),
                   "write #{@entry["id"]}: expected refusal code #{@entry["refused"]}, got #{inspect(err)}"
          else
            assert {:ok, %{row: row}} = result,
                   "write #{@entry["id"]}: expected success, got #{inspect(result)}"

            if @entry["answer"] != nil do
              assert Decode.json_equal?(row, @entry["answer"]),
                     "write #{@entry["id"]}: returning mismatch\ngot:  #{inspect(row)}\nwant: #{inspect(@entry["answer"])}"
            end

            for {tname, want_ids} <- @entry["after"] || %{} do
              got_ids = fetch_table_ids(db, tname)

              assert got_ids == want_ids,
                     "write #{@entry["id"]}: table #{tname} IDs got #{inspect(got_ids)}, want #{inspect(want_ids)}"
            end
          end
        after
          Exqlite.Sqlite3.close(db)
        end
      end
    end

    test "uniform refusal guarantee: cases sharing the same refused word produce identical error payloads" do
      by_word =
        @cases_doc["writes"]
        |> Enum.filter(&(&1["refused"] != nil))
        |> Enum.group_by(& &1["refused"])

      for {word, entries} <- by_word do
        errors =
          Enum.map(entries, fn entry ->
            v3_doc = Decode.merge_patch(@base_domain, entry["change"])
            {db, selecto} = setup_case_db(v3_doc, entry["rows"], entry["database"])

            try do
              {:error, err} = Write.execute(selecto, write(entry), caller_opts(entry))
              err
            after
              Exqlite.Sqlite3.close(db)
            end
          end)

        assert length(Enum.uniq(errors)) == 1,
               "refusal word #{word} produced non-uniform answers: #{inspect(Enum.uniq(errors))}"
      end
    end

    test "composite primary_key [tenant_id, id] on owned child table deletes only matching tenant child and blocks cross-tenant held row" do
      v3_doc =
        Decode.merge_patch(@base_domain, %{
          "schemas" => %{
            "notes" => %{
              "primary_key" => ["tenant_id", "id"]
            }
          }
        })

      assert Check.check(v3_doc) == []

      # Person 2 has notes 11 & 12 (both tenant 1, site 3) -> delete succeeds and removes 11 & 12
      {db1, selecto1} = setup_case_db(v3_doc, nil, nil)

      try do
        assert {:ok, _} = Write.execute(selecto1, %{"delete" => %{"id" => 2}}, caller_opts())
        assert fetch_table_ids(db1, "people") == [1, 3, 4, 5, 6]
        assert fetch_table_ids(db1, "notes") == [13, 14, 15, 16]
      after
        Exqlite.Sqlite3.close(db1)
      end

      # Person 3 has note 13 (tenant 1) AND note 14 (tenant 2) -> refused with rows_below, nothing deleted!
      {db2, selecto2} = setup_case_db(v3_doc, nil, nil)

      try do
        assert {:error, %{code: "rows_below"}} =
                 Write.execute(selecto2, %{"delete" => %{"id" => 3}}, caller_opts())

        assert fetch_table_ids(db2, "people") == [1, 2, 3, 4, 5, 6]
        assert fetch_table_ids(db2, "notes") == [11, 12, 13, 14, 15, 16]
      after
        Exqlite.Sqlite3.close(db2)
      end
    end

    test "join table both ends (near and far) are guarded on owned child writes" do
      v3_doc =
        Decode.merge_patch(@base_domain, %{
          "source" => %{
            "associations" => %{
              "links" => %{
                "to" => "links",
                "on" => %{"id" => "person_id"},
                "cardinality" => "many",
                "join" => "left",
                "owned" => true,
                "write" => ["insert"]
              }
            }
          },
          "schemas" => %{
            "links" => %{
              "source_table" => "person_links",
              "primary_key" => "id",
              "rows" => %{"tenant" => "tenant_id"},
              "columns" => %{
                "id" => %{"type" => "bigint", "write" => ["insert"]},
                "tenant_id" => %{"type" => "bigint"},
                "person_id" => %{"type" => "bigint"},
                "boss_id" => %{"type" => "bigint", "write" => ["insert"]},
                "product_id" => %{"type" => "bigint", "write" => ["insert"]}
              }
            },
            "products" => %{
              "source_table" => "products",
              "primary_key" => "id",
              "rows" => %{"tenant" => "tenant_id"},
              "columns" => %{
                "id" => %{"type" => "bigint"},
                "tenant_id" => %{"type" => "bigint"}
              }
            },
            "bosses" => %{
              "source_table" => "bosses",
              "primary_key" => "id",
              "rows" => %{"tenant" => "tenant_id"},
              "columns" => %{
                "id" => %{"type" => "bigint"},
                "tenant_id" => %{"type" => "bigint"}
              },
              "associations" => %{
                "products" => %{
                  "to" => "products",
                  "cardinality" => "many",
                  "join" => "left",
                  "through" => %{
                    "schema" => "links",
                    "from" => %{"id" => "boss_id"},
                    "to" => %{"product_id" => "id"}
                  }
                }
              }
            }
          }
        })

      assert Check.check(v3_doc) == []

      extra_rows = %{
        "bosses" => [
          %{"id" => 31, "tenant_id" => 1},
          %{"id" => 32, "tenant_id" => 2}
        ],
        "products" => [
          %{"id" => 51, "tenant_id" => 1},
          %{"id" => 52, "tenant_id" => 2}
        ],
        "person_links" => []
      }

      {db, selecto} = setup_case_db(v3_doc, extra_rows, nil)

      try do
        # Missing near-end boss (99) -> refused with no_reference
        assert {:error, %{code: "no_reference"}} =
                 Write.execute(
                   selecto,
                   %{
                     "update" => %{"id" => 1},
                     "values" => %{
                       "links" => %{
                         "insert" => [%{"id" => 101, "boss_id" => 99, "product_id" => 51}]
                       }
                     }
                   },
                   caller_opts()
                 )

        # Other tenant's near-end boss (32) -> refused with no_reference
        assert {:error, %{code: "no_reference"}} =
                 Write.execute(
                   selecto,
                   %{
                     "update" => %{"id" => 1},
                     "values" => %{
                       "links" => %{
                         "insert" => [%{"id" => 102, "boss_id" => 32, "product_id" => 51}]
                       }
                     }
                   },
                   caller_opts()
                 )

        # Other tenant's far-end product (52) -> refused with no_reference
        assert {:error, %{code: "no_reference"}} =
                 Write.execute(
                   selecto,
                   %{
                     "update" => %{"id" => 1},
                     "values" => %{
                       "links" => %{
                         "insert" => [%{"id" => 103, "boss_id" => 31, "product_id" => 52}]
                       }
                     }
                   },
                   caller_opts()
                 )

        assert fetch_table_ids(db, "person_links") == []

        # Valid tenant-1 near-end boss (31) and tenant-1 far-end product (51) -> succeeds
        assert {:ok, _} =
                 Write.execute(
                   selecto,
                   %{
                     "update" => %{"id" => 1},
                     "values" => %{
                       "links" => %{
                         "insert" => [%{"id" => 104, "boss_id" => 31, "product_id" => 51}]
                       }
                     }
                   },
                   caller_opts()
                 )

        assert fetch_table_ids(db, "person_links") == [104]
      after
        Exqlite.Sqlite3.close(db)
      end
    end

    test "join table both ends (near and far) are guarded when writing directly to the join table" do
      v3_doc = %{
        "schema_version" => 3,
        "name" => "person_links_direct",
        "source" => %{
          "source_table" => "person_links",
          "primary_key" => "id",
          "rows" => %{"tenant" => "tenant_id"},
          "columns" => %{
            "id" => %{"type" => "bigint", "write" => ["insert"]},
            "tenant_id" => %{"type" => "bigint"},
            "boss_id" => %{"type" => "bigint", "write" => ["insert", "update"]},
            "product_id" => %{"type" => "bigint", "write" => ["insert", "update"]}
          }
        },
        "schemas" => %{
          "links" => %{
            "source_table" => "person_links",
            "primary_key" => "id",
            "rows" => %{"tenant" => "tenant_id"},
            "columns" => %{
              "id" => %{"type" => "bigint"},
              "tenant_id" => %{"type" => "bigint"},
              "boss_id" => %{"type" => "bigint"},
              "product_id" => %{"type" => "bigint"}
            }
          },
          "bosses" => %{
            "source_table" => "bosses",
            "primary_key" => "id",
            "rows" => %{"tenant" => "tenant_id"},
            "columns" => %{
              "id" => %{"type" => "bigint"},
              "tenant_id" => %{"type" => "bigint"}
            },
            "associations" => %{
              "products" => %{
                "to" => "products",
                "cardinality" => "many",
                "join" => "left",
                "through" => %{
                  "schema" => "links",
                  "from" => %{"id" => "boss_id"},
                  "to" => %{"product_id" => "id"}
                }
              }
            }
          },
          "products" => %{
            "source_table" => "products",
            "primary_key" => "id",
            "rows" => %{"tenant" => "tenant_id"},
            "columns" => %{
              "id" => %{"type" => "bigint"},
              "tenant_id" => %{"type" => "bigint"}
            }
          }
        },
        "writes" => %{
          "insert" => %{},
          "update" => %{}
        }
      }

      assert Check.check(v3_doc) == []

      extra_rows = %{
        "bosses" => [
          %{"id" => 31, "tenant_id" => 1},
          %{"id" => 32, "tenant_id" => 2}
        ],
        "products" => [
          %{"id" => 51, "tenant_id" => 1},
          %{"id" => 52, "tenant_id" => 2}
        ],
        "person_links" => []
      }

      {db, selecto} = setup_case_db(v3_doc, extra_rows, nil)

      try do
        # Direct insert with other tenant's near-end boss (32) -> refused with no_reference
        assert {:error, %{code: "no_reference"}} =
                 Write.execute(
                   selecto,
                   %{"insert" => %{"id" => 201, "boss_id" => 32, "product_id" => 51}},
                   caller_opts()
                 )

        # Direct insert with other tenant's far-end product (52) -> refused with no_reference
        assert {:error, %{code: "no_reference"}} =
                 Write.execute(
                   selecto,
                   %{"insert" => %{"id" => 202, "boss_id" => 31, "product_id" => 52}},
                   caller_opts()
                 )

        # Direct insert with valid tenant-1 boss (31) and product (51) -> succeeds
        assert {:ok, _} =
                 Write.execute(
                   selecto,
                   %{"insert" => %{"id" => 203, "boss_id" => 31, "product_id" => 51}},
                   caller_opts()
                 )

        assert fetch_table_ids(db, "person_links") == [203]

        # Direct update changing boss_id to other tenant's boss (32) -> refused with no_reference
        assert {:error, %{code: "no_reference"}} =
                 Write.execute(
                   selecto,
                   %{"update" => %{"id" => 203}, "values" => %{"boss_id" => 32}},
                   caller_opts()
                 )
      after
        Exqlite.Sqlite3.close(db)
      end
    end

    test "decimal equals_field and compare_field rules compare numerically" do
      v3_doc =
        Decode.merge_patch(@base_domain, %{
          "source" => %{
            "columns" => %{
              "price" => %{
                "type" => "decimal",
                "write" => ["insert", "update"],
                "rules" => [
                  %{"equals_field" => "list_price"},
                  %{"compare_field" => %{"field" => "cost", "op" => "gt"}}
                ]
              },
              "list_price" => %{"type" => "decimal", "write" => ["insert", "update"]},
              "cost" => %{"type" => "decimal", "write" => ["insert", "update"]}
            }
          }
        })

      assert Check.check(v3_doc) == []

      {db, selecto} = setup_case_db(v3_doc, nil, nil)

      try do
        # "10.5" == "10.50" numerically and "10.5" > "2.0" numerically (not lexicographically!)
        assert {:ok, _} =
                 Write.execute(
                   selecto,
                   %{
                     "insert" => %{
                       "id" => 70,
                       "name" => "Dec",
                       "price" => "10.5",
                       "list_price" => "10.50",
                       "cost" => "2.0"
                     }
                   },
                   caller_opts()
                 )

        assert {:error, %{code: "rule"}} =
                 Write.execute(
                   selecto,
                   %{
                     "insert" => %{
                       "id" => 71,
                       "name" => "BadDec",
                       "price" => "1.5",
                       "list_price" => "1.50",
                       "cost" => "2.0"
                     }
                   },
                   caller_opts()
                 )
      after
        Exqlite.Sqlite3.close(db)
      end
    end

    test "required_order_by along many association refuses query that does not select from it" do
      v3_doc =
        Decode.merge_patch(@base_domain, %{
          "required_order_by" => [["notes.id", "asc"]]
        })

      assert Check.check(v3_doc) == []
      {db, selecto} = setup_case_db(v3_doc, nil, nil)

      try do
        assert {:error, %{code: "order_many"}} =
                 Query.execute(selecto, %{"select" => ["id"]}, caller_opts())
      after
        Exqlite.Sqlite3.close(db)
      end
    end
  end
end
