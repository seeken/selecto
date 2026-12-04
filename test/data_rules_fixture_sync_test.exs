defmodule Selecto.DataRulesFixtureSyncTest do
  use ExUnit.Case, async: true

  @protocol System.get_env("SELECTO_PROTOCOL_PATH") ||
              Path.expand("../../selecto-protocol", __DIR__)
  if not File.dir?(Path.join(@protocol, "spec/fixtures/rules")) do
    @tag skip: "protocol checkout absent; set SELECTO_PROTOCOL_PATH to check fixture bytes"
  end

  test "vendored rule and telemetry fixtures match protocol bytes" do
    for copy <- Path.wildcard(Path.expand("fixtures/rules_shape/*.json", __DIR__)) do
      name = Path.basename(copy)
      dir = if name == "authoring-guide.cases.json", do: "data-rules", else: "rules"

      assert File.read!(copy) == File.read!(Path.join([@protocol, "spec/fixtures", dir, name])),
             name
    end

    assert File.read!(Path.expand("fixtures/telemetry/cases.v1.json", __DIR__)) ==
             File.read!(Path.join(@protocol, "spec/fixtures/telemetry/cases.v1.json"))
  end
end
