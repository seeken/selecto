defmodule Selecto.ErrorStacktraceTest do
  use ExUnit.Case, async: true

  alias Selecto.Builder.Sql.Helpers

  test "identifier conversion failures retain their original protocol stack" do
    conversions = [
      &Helpers.check_string/1,
      &Helpers.double_wrap/1,
      &Helpers.quote_identifier(%{}, &1)
    ]

    for convert <- conversions do
      try do
        convert.(%{})
        flunk("expected an identifier conversion failure")
      rescue
        error in ArgumentError ->
          assert error.message =~ "Cannot convert %{} to string"

          assert Enum.any?(__STACKTRACE__, fn
                   {String.Chars, :impl_for!, _, _} -> true
                   _ -> false
                 end)
      end
    end
  end
end
