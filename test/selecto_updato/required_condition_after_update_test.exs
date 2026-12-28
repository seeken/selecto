defmodule SelectoUpdato.RequiredConditionAfterUpdateTest do
  @moduledoc """
  An updated row stays within the host's required conditions. A domain frees fields
  from that with `writes.scope.may_leave`. The adapters test the stored rows.
  """
  use ExUnit.Case, async: true

  alias Selecto.Domain.V3.Decode
  alias SelectoUpdato.PortableCommand

  @open {"status", "open"}
  @is_open {:eq, {:field, "status"}, {:literal, "open"}}

  describe "writes.scope.may_leave" do
    test "is a list of distinct fields of the source, none of them a tenant's" do
      for {fields, valid?} <- [
            {[:status], true},
            {["status", :owner], true},
            {[], false},
            {nil, false},
            {"status", false},
            {%{"status" => true}, false},
            {[:status, "status"], false},
            {["missing"], false},
            {["tickets.status"], false},
            {[1], false},
            {[nil], false},
            {["status" | "owner"], false},
            {[:org], false},
            {["status", "site"], false}
          ],
          section <- [:scope, :scopes],
          spell <- [& &1, &strings/1] do
        scope = spell.(%{tenant: %{field: :site, required: true}, may_leave: fields})
        domain = put_in(domain(), [:writes, section], scope)
        domain = put_in(domain, [:source, :tenant_field], :org)
        name = {fields, section, is_map_key(scope, :tenant)}

        result = Selecto.DomainValidator.validate_domain(domain, normalize: true)
        assert {name, valid?} == {name, result == :ok}

        if section == :scope,
          do: assert({name, valid?} == {name, SelectoUpdato.validate_domain(domain) == :ok})

        case Selecto.Domain.WriteContract.compile(domain) do
          {:ok, contract} ->
            assert {name, valid?} == {name, true}
            assert contract.scope.may_leave == Enum.map(fields, &to_string/1)

          {:error, error} ->
            assert {name, valid?} == {name, false}
            assert error.type == :invalid_domain
        end
      end
    end

    test "is in the fingerprint, the exported contract and Domain v3" do
      {:ok, contract, _warnings} =
        domain() |> may_leave([:status]) |> SelectoUpdato.domain_contract()

      assert inspect(contract, limit: :infinity) =~ ~s(may_leave: ["status"])

      v3 = %{
        "schema_version" => 3,
        "name" => "tickets",
        "source" => %{
          "source_table" => "tickets",
          "primary_key" => "id",
          "rows" => %{"tenant" => "org"},
          "columns" => %{
            "id" => %{"type" => "string"},
            "org" => %{"type" => "string"},
            "status" => %{"type" => "string", "write" => ["update"]}
          }
        },
        "required_filters" => [["eq", "status", "open"]],
        "writes" => %{
          "update" => %{"may_leave" => ["status"]}
        }
      }

      assert {:ok, exported} = Selecto.Domain.contract_json(v3)
      assert exported["writes"]["update"]["may_leave"] == ["status"]

      assert {:ok, loaded} = v3 |> Jason.encode!() |> Selecto.Domain.load_json()
      assert Selecto.Domain.WriteScope.may_leave(loaded) == ["status"]

      {_listed, plain} = pop_in(v3, ["writes", "update", "may_leave"])
      refute Decode.fingerprint(v3) == Decode.fingerprint(plain)
    end
  end

  test "each conjunct that reads another field than the listed ones binds the updated row" do
    mixed = {:or, [@open, {"owner", 7}]}

    for {required, listed, expected} <- [
          {[@open], [], ["status"]},
          {[@open], [:status], []},
          {[@open], [:owner], ["status"]},
          {[["eq", "status", "open"]], [:status], []},
          {[{:and, [@open, {"owner", 7}]}], [:status], ["owner"]},
          {[{:and, [{:and, [@open]}, {"owner", 7}]}], [:status], ["owner"]},
          {[mixed], [:status], ["owner", "status"]},
          {[mixed], [:status, :owner], []},
          {[{:not, {"status", {:in, ["closed"]}}}], [:status], []},
          {[{"owner", {:between, 1, 9}}], [:status], ["owner"]}
        ] do
      domain = %{domain() | required_filters: required}
      domain = if listed == [], do: domain, else: may_leave(domain, listed)
      assert {required, listed, bound(update(domain))} == {required, listed, expected}
    end
  end

  test "a trusted filter follows the list, and a tenant always binds" do
    domain = may_leave(domain(), [:status])
    filters = [@open, {"site", "S1"}]
    trusted = &%{&1 | limits: SelectoUpdato.Limits.trust(&1.limits, filters, :context)}
    assert domain |> update() |> trusted.() |> bound() == ["site"]

    tenant = put_in(domain.writes.scope[:tenant], %{field: :org, required: true})
    tenant = put_in(tenant.source[:tenant_field], :org)
    operation = SelectoUpdato.with_tenant(update(tenant), %{tenant_id: "T1"})
    assert bound(operation) == ["org"]
  end

  test "a guarding query keeps the conditions that its own domain does not let go" do
    query = fn domain ->
      Selecto.configure!(%{domain | required_filters: [@open]}, nil, validate: false)
    end

    for {guard, expected} <- [
          {domain(), ["status"]},
          {may_leave(domain(), [:status]), []}
        ] do
      operation = domain() |> may_leave([:status]) |> update()
      operation = SelectoUpdato.enforce_query(operation, query.(guard))
      assert bound(operation) == expected
    end
  end

  # They return no rows, so a check locks and reads them again.
  test "MySQL and MariaDB check a condition whose field the update assigns" do
    domain = %{domain() | required_filters: [@open, {"org", "T1"}]}
    domain = put_in(domain.source[:tenant_field], :org)

    for backend <- [:mysql, :mariadb],
        {changes, expected} <- [
          {%{note: "new"}, ["org"]},
          {%{status: "closed"}, ["org", "status"]}
        ] do
      assert domain |> update(changes) |> bound(storage_backend: backend) == expected
    end

    assert domain |> update(%{note: "new"}) |> bound(storage_backend: :sqlite) ==
             ["org", "status"]
  end

  test "an update cannot assign the key under a required condition" do
    operation = update(%{domain() | required_filters: [@open]}, %{id: 2})

    assert {:error, %{details: %{reason: :post_image_unavailable}}} =
             PortableCommand.compile(operation)
  end

  test "the command names the condition by its value" do
    {:ok, command, _context} =
      PortableCommand.compile(update(%{domain() | required_filters: [@open]}))

    assert command.metadata.post_image == %{key: ["id"], predicate: @is_open}
  end

  defp update(domain, changes \\ %{note: "new"}) do
    domain
    |> SelectoUpdato.new()
    |> SelectoUpdato.filter({:id, 1})
    |> SelectoUpdato.update(changes)
  end

  # The fields of the conditions that the stored row must meet.
  defp bound(operation, opts \\ []) do
    {:ok, command, _context} = PortableCommand.compile(operation, opts)

    case command.metadata[:post_image] do
      nil -> []
      image -> image.predicate |> fields() |> Enum.uniq() |> Enum.sort()
    end
  end

  defp fields({:field, field}), do: [field]
  defp fields(term) when is_tuple(term), do: term |> Tuple.to_list() |> fields()
  defp fields(term) when is_list(term), do: Enum.flat_map(term, &fields/1)
  defp fields(_term), do: []

  defp may_leave(domain, fields), do: put_in(domain, [:writes, :scope], %{may_leave: fields})

  defp strings(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), strings(value)} end)

  defp strings(value), do: value

  defp domain do
    columns = [id: :integer, org: :string, site: :string] ++ [status: :string, owner: :integer]
    columns = columns ++ [note: :string]

    %{
      name: "Tickets",
      source: %{
        source_table: "tickets",
        primary_key: :id,
        fields: Keyword.keys(columns),
        redact_fields: [],
        columns: Map.new(columns, fn {name, type} -> {name, %{type: type}} end),
        associations: %{}
      },
      schemas: %{},
      joins: %{},
      required_filters: [],
      writes: %{
        operations: %{update: %{enabled: true}},
        fields: Map.new(columns, fn {name, _type} -> {name, %{updatable: true}} end)
      }
    }
  end
end
