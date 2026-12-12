# Implement a store adapter

Implement `ExGIP.Store` to keep a gateway's journal in your own database. The store holds the original request bodies, ordered observations, reviews, relationships and the current application resource document. Choose the adapter per gateway or as the application default. See [storage configuration](storage.md) for ETS, Mnesia, SQLite, quotas and retention settings.

```elixir
# config/runtime.exs
import Config

config :ex_gip, Beta.Service,
  store: {MyApp.PostgresStore, repo: MyApp.Repo}
```

Declare `@behaviour ExGIP.Store` in your module and mark its callbacks with `@impl ExGIP.Store`. In this example `MyApp.PostgresStore` interprets `:repo` as one of its own options. `c:ExGIP.Store.open/2` receives those options, the gateway's zero-argument `:clock` function and the local domain identity. Return `{:ok, reference}` for a usable journal or `{:error, reason}` to fail startup. Every subsequent callback receives that reference. Use it to scope the connection or every query to the same domain. Release connection resources in `c:ExGIP.Store.close/1`. A persistent store should keep the same domain namespace across gateway restarts.

## Run each gateway operation in one transaction

`c:ExGIP.Store.transaction/2` receives a zero-argument function. Run its reads and writes on the same connection or session. Later reads in the function must see its earlier writes. Serialize competing writers for the same domain, including separate gateway processes or database connections. The gateway can check the request key and quota, then reserve the key and append a receipt in one transaction. When an admitted operation completes, the same transaction stores its outcome and its updated resource document.

Return the function's result directly. Commit successful results of any shape, including lists and counts. Roll back a returned `{:error, reason}` and pass that tuple through. Roll back a raised exception and propagate it. A transaction helper from another database library may wrap its result in `{:ok, result}`. Unwrap that response in the adapter to preserve the gateway's return value.

The SQLite implementation starts a write transaction before executing the function. Its error branch rolls back writes already performed by the operation. [Complete SQLite adapter](https://github.com/elchemista/ex_gip/blob/main/lib/ex_gip/store/sqlite.ex)

```elixir
@impl ExGIP.Store
def transaction(connection, function) do
  alias Exqlite.Sqlite3, as: DB

  :ok = DB.execute(connection, "BEGIN IMMEDIATE")

  try do
    result = function.()
    command = if match?({:error, _}, result), do: "ROLLBACK", else: "COMMIT"
    :ok = DB.execute(connection, command)
    result
  catch
    kind, reason ->
      _ = DB.execute(connection, "ROLLBACK")
      :erlang.raise(kind, reason, __STACKTRACE__)
  end
end
```

Some databases retry a transaction after a write conflict. Keep application handlers and policy callbacks free of external side effects so they can be evaluated again. For the other built-in approaches, see the [ETS adapter](https://github.com/elchemista/ex_gip/blob/main/lib/ex_gip/store/ets.ex) and the [Mnesia adapter](https://github.com/elchemista/ex_gip/blob/main/lib/ex_gip/store/mnesia.ex).

## Store keys, bytes and projections

The interaction key is `[sender, recipient, request_id]` from the original proposal. Use that same ordering for rows and lookups even when the local domain is the sender. Enforce uniqueness per domain. Keep the original request and observation bytes unchanged, including whitespace. The gateway uses the request digest and exact byte comparison for replay and conflict detection.

| Callbacks | Adapter responsibility |
| --- | --- |
| `request/2`, `remember/3` | Read or reserve the request key. Return the original request body, `:pruned` for a reserved key whose history was retired, or `nil` for an unused key. `remember/3` persists a previously unused key and returns `:ok`. |
| `event/3`, `event_id?/3` | Read exact observation bytes at a position or return `nil`. Test whether a given event ID already belongs to that interaction. Index the interaction key with the sequence and separately with the event ID. |
| `append/5`, `latest/2` | Append one observation and update its latest-event pointer and projections atomically. Return `:ok` from the write and the latest observation bytes or `nil` from the read. |
| `pending/4` | Return at most `limit` inbound handles for the given owner, ordered by sender and request ID. Use the supplied handle as an exclusive cursor, or start at the beginning for `nil`. A handle's `:peer` is the sender and its `:id` is the request ID. |
| `relation/2`, `put_relation/3` | Read the current relationship JSON by its stable ID or return `nil`. Replace the saved value and return `:ok`. |
| `review/2`, `put_review/4` | Read local review JSON by request body digest or return `nil`. Insert or replace it with its request deadline in Unix seconds and return `:ok`. Reviews can exist before a proposal arrives. |
| `resources/1`, `put_resources/2` | Read the local resource document as JSON bytes. A new gateway starts with `"{}"`. Replace the document inside the same transaction as the outcome and return `:ok`. |

`append/5` supplies both the parsed observation and its original bytes. Use its string-keyed `"status"`, `"sequence"` and `"id"` fields for metadata. Use the supplied local observation time in Unix seconds for retention. Normalize the sequence to one integer position because JSON Schema accepts an integral number such as `3.0`. Keep the original numeric representation in the bytes you return.

The pending index contains inbox requests whose latest status is `received`, `needs_information`, `awaiting_approval` or `admitted`. Remove a key from that index as it leaves those states. Keep an index by recipient, sender and request ID so the worker can page efficiently even when the cursor interaction has already left the inbox. [Reference projections](https://github.com/elchemista/ex_gip/blob/main/lib/ex_gip/store/key_value.ex)

## Retire history and retain replay protection

`c:ExGIP.Store.prune/3` receives a Unix-second cutoff and a batch limit. Select up to that limit of transcripts whose latest status is `alternative`, `declined`, `expired`, `completed` or `failed` and whose last observation time is at or before the cutoff. Retain open and uncertain interactions for processing or reconciliation.

For each retiring transcript, derive the review key with `ExGIP.Wire.digest/1` from the stored request bytes. Atomically replace the body with a tombstone, remove the observation rows and indexes, and delete the associated review. A retired key remains reserved, so `request/2` always returns `:pruned` for it. Keep current resources and relationships. A separate bounded pass removes up to `limit` reviews with request deadlines at or before the same cutoff, including reviews for proposals that never arrived. Return only the number of retired transcripts.

`c:ExGIP.Store.stats/1` returns the keys `:requests`, `:tombstones`, `:events`, `:reviews`, `:memory_bytes` and `:disk_bytes`. The request count includes tombstones. Count each observation once even when several share a row or use multiple indexes. Report size in bytes or use `nil` when the backend cannot supply that estimate.

`request_count/1`, `live_request_count/1` and `review_count/1` are optional.
The gateway falls back to `stats/1` and computes live requests as
`requests - tombstones`. Update counts transactionally with the journal.
An aborted prune must leave both the transcript and its live slot intact.

## Verify the adapter

Run the same scenarios against your adapter and database. Start with a transaction that stages a resource update, then returns an error. Read the resource again in a separate transaction to verify the rollback. This example uses the optional `:exqlite` dependency.

```elixir
adapter = ExGIP.Store.SQLite
{:ok, journal} = adapter.open([database: ":memory:"], "https://beta.example")

try do
  {:error, :forced_rollback} =
    adapter.transaction(journal, fn ->
      :ok = adapter.put_resources(journal, ~s({"capacity":1}))
      ~s({"capacity":1}) = adapter.resources(journal)
      {:error, :forced_rollback}
    end)

  "{}" = adapter.transaction(journal, fn -> adapter.resources(journal) end)
after
  :ok = adapter.close(journal)
end
```

Also verify that simultaneous submissions reserve one key, an exception rolls back all staged writes, pending pages stay ordered as requests change state, and retirement blocks replay after reopening a durable journal. Send changed bytes under an existing key and check that its original request and outcome remain intact. The repository exercises these cases against real backends and through the gateway. [SQLite tests](https://github.com/elchemista/ex_gip/blob/main/test/sqlite_store_test.exs) · [ETS and Mnesia tests](https://github.com/elchemista/ex_gip/blob/main/test/otp_store_test.exs) · [Gateway storage tests](https://github.com/elchemista/ex_gip/blob/main/test/storage_lifecycle_test.exs)
