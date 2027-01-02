# Confirmation by a person

A domain can say that an action needs a person's yes. Then nothing else will do: Selecto
refuses the action until the host says who confirmed it, and carries it out only if it is
still what that person was shown.

```elixir
actions: %{
  pay: %{
    type: :update,
    capability: "orders.pay",
    confirmation: %{required: true, message: "Pay this order?", show: [:number, :total, :state]},
    execution: %{kind: :updato, operation: :update, set: %{state: "paid"}}
  }
}
```

- `required` is true or false. Without it, the other members are texts for a dialog.
- `show` lists the fields of the row that the person sees and by which it is compared.
  They are stored columns of the domain's own table that it does not hide. Without
  `show`, these are all such columns. Shorten the list if a harmless change, such as a new
  `updated_at`, should not mean asking again.

## In the host

```elixir
pay = engine |> Selecto.action(:pay) |> SelectoUpdato.target(17)

{:ok, shown} = SelectoUpdato.preview(pay, capability_resolver: resolver)
# Show the person shown.review.row. Keep shown.review.token.

SelectoUpdato.execute(pay,
  capability_resolver: resolver,
  confirmed: %{by: user.id, token: token}
)
```

`by`, a text, comes from your own login, never from the request. An agent may prepare the action, but
its text does not belong on the screen where the person says yes: show what `preview`
returned.

If a host wants a confirmation that the domain does not ask for, it passes `review: true`
to the preview. A confirmation that is passed is always checked.

An action with `scope: :bulk` may name a list of rows: `SelectoUpdato.target(%{ids: ids})`.
Then `review.rows` has each row, in the order of the primary keys, and one token stands for
all of them. Show a field by which the person tells them apart. The action changes every
row of the list or none: if one of them changed, is gone, or is not the caller's to change,
it is refused, and a preview then shows none of the others either.

A host with its own `SelectoUpdato.ActionExecutionAdapter` passes the same options to
`dry_run/4` and `execute/4`. The review is in the result of `dry_run/4` under `:review`,
and the name in the context of `execute_action/3` under `:confirmed_by`. The adapter has to
run the plan's `operation_builder` as it is, since that carries what is to be compared. An
operation of such an action that carries no confirmation is refused, also if the host runs
it on its own.

A host that builds its own write from a plan, or writes past Selecto, has no such comparison:
Selecto does not see that write. This is also so after `SelectoUpdato.authorize_domain_action/4`,
which only says whether the caller may use the action.

## What the token stands for

It is a digest of the table, of the planned action with its inputs, changes and
conditions (the rows it names among them), of the tenant, and of the shown fields as the database stores them. Where a
domain has a second scope beside the tenant, such as a site, it stands for that too. It has no
value in it, and does not depend on the other limits of the engine that made the preview. When
the action runs, each row is locked and compared in the transaction of the change. A row
that another session is changing is waited for.

## One yes, one action

**A yes must not serve twice, and Selecto does not keep count.** The token has no time limit, and
works again while the rows stay the same. An insert has no row, so there it works each time. The
host keeps the record of each yes that was used, and removes old ones when it likes.

Store the token under a unique key, in the transaction of the action. Here `given` is an engine
for a table of the host with the primary key `token`, and `engine` is the one of the orders:

```elixir
Selecto.transaction(engine, fn tx ->
  with {:ok, given} <- Selecto.join_transaction(given, tx),
       {:ok, _used} <-
         given.domain
         |> SelectoUpdato.new()
         |> SelectoUpdato.insert(%{token: token, confirmed_by: user.id})
         |> SelectoUpdato.execute(given),
       {:ok, done} <-
         tx
         |> Selecto.action(:pay)
         |> SelectoUpdato.target(17)
         |> SelectoUpdato.execute(
           capability_resolver: resolver,
           confirmed: %{by: user.id, token: token}
         ) do
    done
  else
    {:error, reason} -> Selecto.rollback(tx, reason)
  end
end)
```

A second use breaks the unique key and changes nothing. If the action fails, the record goes with
it, and the yes can still be used. A host that wants a yes to end after a while also stores when it
showed the preview.

## Refusals

| Code | When |
| --- | --- |
| `:action_needs_confirmation` | the domain requires a confirmation and there is none |
| `:action_confirmation_outdated` | the action, its inputs, the tenant or a shown field is not what was shown, or the action does not apply to every row any more. Preview and ask again |
| `:invalid_action_confirmation` | no name, no token of a preview, or a confirmation of something else than an action. Also a malformed `confirmation` in the domain |
| `:action_confirmation_unsupported` | event streams, collection and document changes, upserts, or no rows named by their primary keys |
| `:write_capability_missing` | a database other than PostgreSQL and SQLite, for an action that changes a stored row |
