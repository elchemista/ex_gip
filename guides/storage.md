# Configure the interaction store

The gateway uses `ExGIP.Store` for request keys, observations, reviews, relationships and its staged local resources. Choose the backend with the `:store` gateway option or set the application default.

```elixir
# config/config.exs
import Config

config :ex_gip, store: :ets
```

| Backend | Configuration | Lifetime |
| --- | --- | --- |
| ETS | `store: :ets` | Default. Each gateway owns a private table that lives with its process. |
| Mnesia | `store: :mnesia` | Defaults to `:ram_copies`. A named table holds a separate namespace for each domain. |
| Mnesia with disk copies | `store: {:mnesia, table: :myapp_gip, storage: :disc_copies}` | Persists requests, effects and replay protection across restarts when the node uses a disk schema. |
| SQLite | `store: {:sqlite, database: "/var/lib/myapp/gip.sqlite3"}` | Preserves existing files and uses an indexed projection for new journal operations. |
| Custom | `store: {MyApp.GIPStore, connection: MyApp.Repo}` | Defined by the application's implementation of `ExGIP.Store`. |

An explicit `:store` takes precedence. An existing `:database` option without an explicit store selects SQLite for compatibility. To use SQLite in a consuming project, add `{:exqlite, "~> 0.43.0"}` to that project's dependencies. The reference project includes it for adapter tests and examples. ETS and Mnesia run with OTP.

## Start a durable Mnesia node

Use a stable BEAM node name and a writable, persistent directory. Configure `:mnesia` before the gateway starts. Provision the schema once on a stopped Mnesia instance.

```elixir
# config/runtime.exs
import Config

config :mnesia, dir: ~c"/var/lib/myapp/mnesia"
config :ex_gip, store: {:mnesia, table: :myapp_gip, storage: :disc_copies}
```

```elixir
# One-time provisioning in the configured node, before Mnesia starts.
:ok = :mnesia.create_schema([node()])
```

The gateway opens the table and waits for it when it starts. Keep the table name, node name and domain identity stable. A new gateway sees the previous journal when opened against the same table and domain. Provision and operate any Mnesia cluster separately. For local reference, see [Mnesia documentation](https://www.erlang.org/doc/apps/mnesia/mnesia.html).

## Retention and quotas

```elixir
opts =
  Keyword.merge(gateway_options,
    retention: [max_age: 86_400, interval: 60_000, batch_size: 250],
    journal: [max_requests: 100_000, max_reviews: 100_000, max_events: 256, max_document_bytes: 1_048_576]
  )

{:ok, gateway} = ExGIP.start_link(opts)
stats = ExGIP.store_stats(gateway)
{:ok, count} = ExGIP.prune(gateway, before: DateTime.add(DateTime.utc_now(), -86_400), limit: 500)
```

The defaults shown above retire terminal transcripts after one day. The gateway checks for eligible rows every minute and processes up to 250 interactions per pass. A full pass schedules another short pass so the gateway can drain a backlog without holding one long transaction. Use `retention: false` for manual scheduling. A prune pass retires terminal interactions whose last observation is at or before the cutoff. It also deletes expired reviews in a separate bounded batch. Use a cutoff suitable for clients that might still need to recover outcomes.

An open or uncertain interaction can still carry a responsibility. It stays available for local work and reconciliation. Use `ExGIP.Worker` or your own inbox scheduler to advance or expire incoming requests. The store retains application resources and current relationships independently of the interaction journal.

Retiring a transcript deletes original body and observation bytes. One compact tombstone reserves its identity permanently within the domain journal. A retransmission reports `:retired_request`. The same key stays reserved even if a signer changes its payload, deadline or relationship. This makes bounded cleanup compatible with replay protection. If a durable store reaches its request-key budget, it reports `:journal_full` for fresh requests. Size the budget for the lifetime of the journal, raise it deliberately, or opt out of the key limit with `max_requests: :infinity` for a durable store with independent capacity planning.

The review limit also covers pre-authorized requests that never arrive. Updates to an existing review reuse its slot. Expired reviews free slots during cleanup.

The event limit reserves a terminal slot for a receiver whose decision keeps changing. An oversized completed output is recorded as a failure and leaves resource changes unstaged. The caller can set a smaller import limit, in which case it keeps its last verified observation when the limit is reached. The application owns the size of its current resource state, relationship catalog and local administrative data.

`ExGIP.store_stats/1` reports request keys including tombstones, tombstones, event rows, review rows and backend-specific byte estimates. See [measurements and profiling](storage-performance.md) for how to compare estimates with process and machine memory.

## Implement a store against another database

Configure it with `store: MyApp.GIPStore` or pass its options in a tuple. Implement the callbacks documented under `ExGIP.Store`. A PostgreSQL adapter can open a domain-scoped connection, run the supplied closure in a local transaction, use one immutable row per request key and index observations by key and sequence. A sorted projection of pending and terminal keys keeps paging and cleanup independent of history size.

The closure uses the same store reference. Every write and read in it belongs to that transaction. Return the closure's result on success and roll back on `{:error, reason}` or exceptions. Keep the next event and the new resource state in that transaction. Adapters using multiple connections must also serialize competing operations for one domain. When a cleanup batch commits, it must either leave the old transcript intact or retain its tombstone with the related traces removed.

Implement the optional `request_count/1` and `review_count/1` callbacks with indexed or maintained counts for fast quota checks. The built-in adapters maintain both counts transactionally. Start with the [behaviour contract](../lib/ex_gip/store.ex) and the [SQLite adapter](../lib/ex_gip/store/sqlite.ex).
