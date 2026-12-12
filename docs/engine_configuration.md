# Engine configuration

`Selecto.configure/3` pairs a domain with a host-owned connection and an
explicit adapter. It returns `{:ok, engine}`, or `{:error, %Selecto.Error{}}`
when the domain or connection is refused; `Selecto.configure!/3` raises that
error instead. Invalid options and an unavailable adapter raise in both forms.
This guide covers the ways a host can
supply the adapter and the domain: external adapters, configuration providers,
a named domain registry and domain extensions. Strict mode is described in
[strict mode](strict_mode.md), tenant binding in [tenant scope](tenant_scope.md).

## Adapters

Adapter selection is explicit. Import the adapter package and pass its module
to `Selecto.configure/3`; importing `selecto` does not install or initialize a
database driver. Third-party packages can implement the public
`Selecto.DB.Adapter` behaviour (contract version
`Selecto.DB.Adapter.contract_version/0`), return that value from
`adapter_contract_version/0`, and use exactly the same path without a change to
Selecto core:

```elixir
selecto =
  Selecto.configure!(domain, connection,
    adapter: Acme.SelectoDB.AnalyticsAdapter
  )
```

Adapters own their driver and connection semantics. Importing an adapter must
not open a connection or change a process-global default; the host passes the
connection input explicitly.

The portable write side of the adapter contract is described in the
[write adapter protocol](write_adapter_protocol.md).

## Configuration providers

A trusted application provider can derive a domain from another configuration
system and execute reads through that system. For example, with the matching
`selecto_ash` integration:

```elixir
Selecto.configure!(MyApp.Blog.Post, MyApp.Repo,
  provider: SelectoAsh,
  adapter: SelectoDBPostgreSQL.Adapter,
  actor: current_user,
  tenant: tenant
)
|> Selecto.select(["title"])
|> Selecto.execute()
```

Providers implement `Selecto.Configuration.Provider`: `configure/2` supplies
the domain, core configuration options, and opaque execution context;
`execute/3` returns the normal Selecto row result. `execute_one/2` also uses the
provider. Optional provider callbacks handle metadata, counts, projection sums,
and streaming; missing callbacks return structured errors. Strict governance
is checked before dispatch. Each provider defines its query capabilities and
enforces its authorization.
Domain-map configuration uses the SQL executor.

## Named domain registry

At HTTP, LiveView, API, or other trust boundaries, pass an opaque domain name
and resolve the authored map from a server-owned registry:

```elixir
defmodule MyApp.SelectoDomains.OrdersDomain do
  use Selecto.Domain.Registry, id: "orders"

  def domain, do: %{...}
end

selecto =
  Selecto.configure_registered!("orders", Repo,
    adapter: SelectoDBPostgreSQL.Adapter,
    registry: MyApp.SelectoDomains.OrdersDomain,
    domain_context: %{actor: current_actor, tenant: current_tenant},
    mode: :strict
  )
```

A registry may instead implement the `fetch/2` callback from
`Selecto.Domain.Registry` for multiple domains. Registry results are validated,
`validate: false` is rejected, and
`Selecto.domain_ref/1` returns provenance without embedding the authored map.
The registry must authorize each name using server-owned context; choosing a
name is not itself authorization.

The `fetch/2` that `use Selecto.Domain.Registry, id: ...` generates matches the
id only and ignores the context. A registry that authorizes by actor or tenant
overrides `fetch/2` or implements the callback itself.

The normative rules are in the
[domain specification](domain_schema_v1.md#named-domain-resolution).

## Extensions

Selecto supports extension packages through the `:extensions` key on domains.

Example with PostGIS:

```elixir
domain = %{
  # ...
  extensions: [Selecto.Extensions.PostGIS]
}
```

Use extensions when a package needs to contribute domain metadata, overlay DSL, adapter type mapping, or companion-package integrations.
