defmodule Selecto.WriteSafetyFixtureSyncTest do
  use ExUnit.Case, async: true

  @protocol System.get_env("SELECTO_PROTOCOL_PATH") ||
              Path.expand("../../selecto-protocol", __DIR__)
  if not File.dir?(Path.join(@protocol, "conformance/write-safety")) do
    @tag skip: "protocol checkout absent; set SELECTO_PROTOCOL_PATH to check fixture bytes"
  end

  test "the vendored write-safety cases match protocol bytes" do
    assert File.read!(Path.expand("fixtures/write_safety/cases.v1.json", __DIR__)) ==
             File.read!(Path.join(@protocol, "conformance/write-safety/cases.v1.json"))
  end
end
