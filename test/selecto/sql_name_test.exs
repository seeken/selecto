defmodule Selecto.SqlNameTest do
  use ExUnit.Case, async: true

  alias Selecto.Builder.Sql.Helpers
  alias Selecto.SqlName

  defmodule BareAdapter do
    def bare_sql_names, do: __MODULE__
    def quote_identifier(name), do: "\"" <> String.replace(name, "\"", "\"\"") <> "\""
  end

  defmodule DelegatingAdapter do
    defdelegate bare_sql_names, to: BareAdapter
    defdelegate quote_identifier(name), to: BareAdapter
  end

  defmodule QuotingAdapter do
    def quote_identifier(name), do: "`" <> String.replace(name, "`", "``") <> "`"
  end

  describe "bare?/1" do
    test "lower-case ASCII names that are not keywords stand bare" do
      for name <- ~w(id customer_name _private a1 x selecto_root t0_ab) do
        assert SqlName.bare?(name), name
      end
    end

    test "any other name is not bare" do
      for name <- [
            "",
            "Name",
            "MixedCase",
            "with space",
            "1st",
            "quo\"te",
            "näme",
            "nl\n",
            "trailing ",
            "a-b",
            "a.b",
            "İd"
          ] do
        refute SqlName.bare?(name), inspect(name)
      end
    end

    test "keywords of any of the three databases are not bare" do
      for name <-
            ~w(user desc asc order group value name current_date current_user
                      analyse analyze window lateral glob pragma pivot qualify asof lsn repack wait) do
        refute SqlName.bare?(name), name
      end
    end

    test "every word in the keyword list is quoted" do
      assert length(SqlName.keywords()) == length(Enum.uniq(SqlName.keywords()))

      for word <- SqlName.keywords() do
        refute SqlName.bare?(word), word
      end
    end
  end

  describe "name/2" do
    test "an adapter that opts in leaves plain names bare and quotes the rest" do
      assert SqlName.name(BareAdapter, "customer_name") == "customer_name"
      assert SqlName.name(BareAdapter, :customer_name) == "customer_name"
      assert SqlName.name(BareAdapter, "desc") == ~s("desc")
      assert SqlName.name(BareAdapter, "MixedCase") == ~s("MixedCase")
      assert SqlName.name(BareAdapter, "quo\"te") == ~s("quo""te")
      assert SqlName.name(BareAdapter, "1st") == ~s("1st")
    end

    test "a wrapper that only delegates the opt-in does not inherit it" do
      refute SqlName.bare_names?(DelegatingAdapter)
      assert SqlName.name(DelegatingAdapter, "customer_name") == ~s("customer_name")
    end

    test "an adapter that does not opt in quotes every name with its own quoting" do
      refute SqlName.bare_names?(QuotingAdapter)
      assert SqlName.name(QuotingAdapter, "customer_name") == "`customer_name`"
      assert SqlName.name(QuotingAdapter, "desc") == "`desc`"
      refute SqlName.bare_names?(nil)
      assert SqlName.name(nil, "customer_name") == ~s("customer_name")
    end
  end

  describe "builder helpers" do
    test "quote_identifier/2 follows the rule for an adapter that opts in" do
      selecto = %{adapter: BareAdapter}
      assert Helpers.quote_identifier(selecto, "customer_name") == "customer_name"
      assert Helpers.quote_identifier(selecto, "desc") == ~s("desc")
      assert Helpers.quote_identifier(selecto, "current_user") == ~s("current_user")
      assert Helpers.force_quote_identifier(selecto, "customer_name") == "customer_name"
      assert Helpers.force_quote_identifier(selecto, "window") == ~s("window")
    end

    test "an adapter that does not opt in keeps its earlier output" do
      selecto = %{adapter: QuotingAdapter}
      assert Helpers.quote_identifier(selecto, "customer_name") == "customer_name"
      assert Helpers.quote_identifier(selecto, "user") == "`user`"
      assert Helpers.force_quote_identifier(selecto, "customer_name") == "`customer_name`"
    end
  end
end
