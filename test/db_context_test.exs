defmodule Selecto.DBContextTest do
  use ExUnit.Case, async: true
  alias Selecto.DBContext

  defmodule PolicyAdapter do
    def supports?(:db_context), do: true
  end

  defmodule UnsupportedAdapter do
    def supports?(_), do: false
  end

  defp engine(opts \\ [], adapter \\ PolicyAdapter) do
    %{runtime: DBContext.configure!(adapter, :no_dispatch, opts), tenant: nil}
  end

  defp context, do: [role: "app_user", settings: %{"app.tenant_id" => "7"}]
  defp config, do: [allowed_roles: ["app_user"], allowed_settings: ["app."]]

  test "nothing is declared by default and required includes semantic emptiness" do
    assert {:error, %{code: :invalid_db_context}} =
             DBContext.prepare(engine(), db_context: context())

    for empty <- [nil, [], %{}, [settings: %{}]] do
      assert {:error, %{code: :db_context_required}} =
               DBContext.prepare(engine(db_context: :required), db_context: empty)
    end

    assert {:ok, []} = DBContext.prepare(engine(), [])
  end

  test "exact roles, exact settings and trailing-dot prefixes, with reserved and malformed refusals" do
    assert {:ok, opts} = DBContext.prepare(engine(config()), db_context: context(), cache: true)
    refute opts[:cache]
    assert opts[:selecto_db_context].settings == [{"app.tenant_id", "7"}]

    for bad <- [
          [role: "APP_USER"],
          [role: " app_user"],
          [unknown: true],
          [settings: %{"app.tenant_id" => nil}],
          [settings: %{"app.tenant_id" => 7}],
          [settings: %{"app.tenant_id" => %{}}],
          [settings: %{"app.tenant_id" => <<0>>}],
          [settings: %{"app..tenant" => "7"}],
          [settings: %{"application.id" => "7"}]
        ] do
      assert {:error, %{code: :invalid_db_context}} =
               DBContext.prepare(engine(config()), db_context: bad)
    end

    for name <-
          ~w(role ROLE session_authorization transaction_read_only statement_timeout client_encoding) do
      assert_raise Selecto.Error, fn -> engine(allowed_settings: [name]) end

      assert {:error, %{code: :invalid_db_context}} =
               DBContext.prepare(engine(config()), db_context: [settings: %{name => "private"}])
    end
  end

  test "declarations reject invalid bindings and modes" do
    for opts <- [
          [db_context: :ignored],
          [allowed_roles: "app_user"],
          [allowed_settings: ["app.."]],
          [allowed_settings: ["app."], tenant_binding: %{setting: "other.id"}],
          [allowed_settings: ["app."], tenant_binding: %{setting: "app.id", path: "a..b"}]
        ] do
      assert_raise Selecto.Error, fn -> engine(opts) end
    end
  end

  test "plain and JSON bindings require independent trusted tenant identity" do
    for {binding, settings} <- [
          {%{setting: "app.tenant_id"}, %{"app.tenant_id" => "7"}},
          {%{setting: "request.jwt.claims", path: "app_metadata.tenant_id"},
           %{"request.jwt.claims" => ~s({"app_metadata":{"tenant_id":"7"}})}}
        ] do
      e =
        engine(
          allowed_roles: ["app_user"],
          allowed_settings: [binding.setting],
          tenant_binding: binding
        )

      c = [role: "app_user", settings: settings]
      assert {:error, %{code: :db_context_tenant_mismatch}} = DBContext.prepare(e, db_context: c)
      assert {:ok, _} = DBContext.prepare(%{e | tenant: %{tenant_id: 7}}, db_context: c)

      assert {:error, %{code: :db_context_tenant_mismatch}} =
               DBContext.prepare(%{e | tenant: %{tenant_id: 8}}, db_context: c)
    end
  end

  test "unsupported adapters refuse without a connection and required omissions take precedence" do
    e = engine(config(), UnsupportedAdapter)

    assert {:error, %{code: :unsupported_feature}} =
             DBContext.prepare(engine([], UnsupportedAdapter), db_context: context())

    assert {:error, %{code: :unsupported_feature}} = DBContext.prepare(e, db_context: context())

    assert {:error, %{code: :db_context_required}} =
             DBContext.prepare(engine([db_context: :required], UnsupportedAdapter), [])
  end

  test "request-supplied internal context cannot bypass declaration checks" do
    assert {:ok, opts} = DBContext.prepare(engine(), selecto_db_context: %{role: "bypass"})
    refute Keyword.has_key?(opts, :selecto_db_context)
  end

  test "setting names, allow lists and tenant bindings fold ASCII case and refuse colliding aliases" do
    e =
      engine(
        allowed_roles: ["app_user"],
        allowed_settings: ["APP.TENANT_ID"],
        tenant_binding: %{setting: "App.Tenant_Id"}
      )

    e = %{e | tenant: %{tenant_id: 7}}

    assert {:ok, opts} =
             DBContext.prepare(e,
               db_context: [role: "app_user", settings: %{"aPP.tENANT_iD" => "7"}]
             )

    assert opts[:selecto_db_context].settings == [{"app.tenant_id", "7"}]

    assert {:error, %{code: :invalid_db_context}} =
             DBContext.prepare(e,
               db_context: [
                 role: "app_user",
                 settings: %{"APP.TENANT_ID" => "7", "app.tenant_id" => "8"}
               ]
             )
  end

  test "direct adapter runtime reads and streams refuse before any connection callback" do
    for mode <- [:optional, :required], path <- [:execute, :stream] do
      runtime = DBContext.configure!(UnsupportedAdapter, :never_dispatch, db_context: mode)
      context = if mode == :optional, do: context(), else: [settings: %{}]
      expected = if mode == :optional, do: :unsupported_feature, else: :db_context_required

      assert {:error, %{code: ^expected}} =
               apply(DBContext, path, [runtime, "SELECT 1", [], [db_context: context]])
    end
  end

  test "configure returns tagged errors while configure! raises static errors" do
    assert {:ok, %Selecto.Runtime.Context{}} =
             DBContext.configure(PolicyAdapter, :connection, config())

    for invalid <- [
          nil,
          %{},
          [:not_a_keyword],
          [db_contexts: :required],
          [db_context: :required, db_context: :optional],
          [allowed_settings: ["app."], tenant_binding: [setting: "app.a", setting: "app.b"]]
        ] do
      assert {:error, %{code: :invalid_db_context}} =
               DBContext.configure(PolicyAdapter, :connection, invalid)

      assert_raise Selecto.Error, fn ->
        DBContext.configure!(PolicyAdapter, :connection, invalid)
      end
    end
  end

  test "nil roles have the same empty and settings-only semantics as omitted roles" do
    for adapter <- [PolicyAdapter, UnsupportedAdapter],
        empty <- [[role: nil], [role: nil, settings: %{}]] do
      assert {:ok, _} = DBContext.prepare(engine([], adapter), db_context: empty)

      assert {:error, %{code: :db_context_required}} =
               DBContext.prepare(engine([db_context: :required], adapter), db_context: empty)
    end

    for adapter <- [PolicyAdapter, UnsupportedAdapter] do
      assert {:error, %{code: :invalid_db_context}} =
               DBContext.prepare(engine(config(), adapter),
                 db_context: [role: "bad", role: "app_user"]
               )
    end

    assert {:ok, _} =
             DBContext.prepare(engine(config()),
               db_context: [role: nil, settings: %{"app.tenant_id" => "7"}]
             )
  end

  test "a binding refuses absent context even in optional mode" do
    e = engine(allowed_settings: ["app."], tenant_binding: %{setting: "app.tenant_id"})
    assert {:error, %{code: :db_context_tenant_mismatch}} = DBContext.prepare(e, [])
  end
end
