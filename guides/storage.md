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

## Compact transcripts

ETS stores a short transcript in the same row as its latest observation. The
limit is eight events and 8,192 bytes of event bodies plus event IDs. Crossing
either limit moves the entire transcript to indexed rows in the same
transaction. Event order, signatures, IDs and replay checks stay intact.
Use `store: {:ets, compact: false}` to select the indexed layout from the start.

Mnesia keeps the indexed layout by default. Upgrade **every reader** of the
table before enabling `store: {:mnesia, storage: :disc_copies, compact: true}`.
Existing indexed transcripts stay indexed. The new reader accepts both
formats. Turning the option off leaves previously compact records readable by
the new version. Older releases cannot read those records. Keep all readers
upgraded until every compact history has been retired or converted.

New SQLite stores use the primary key directly for requests, events and
reviews. Opening an existing file preserves those tables and initializes a
transactional count of retired keys from its existing tombstones.

## Keep recent results ready to read

The window counts completed or otherwise terminal interactions in each
gateway. Open and uncertain requests always stay available to the worker.
Compression leaves logical event counts, original bytes and replay checks
intact. The signed observations are available until normal retention retires
the transcript. A compressed request still consumes a live request slot.

```elixir
# Choose one backend when starting a gateway.
store = {:ets, hot_requests: 1_000}
store = {:mnesia, storage: :disc_copies, compact: true, hot_requests: 1_000}
store = {:sqlite, database: "/var/lib/myapp/gip.sqlite3", hot_requests: 1_000}
```

ETS uses 1,000 by default when compact storage is on. The other backends
default to `:infinity`. A finite window keeps an order index, so a small
journal can use more space until enough results have moved to the archive.
Set `hot_requests: :infinity` to stop new compression.

* ETS and Mnesia move the request body and its observations into a single
  compressed record. The latest status, sequence and observation time remain
  in its header. Ordering follows completion, even for equal timestamps.
* SQLite leaves the original request and final JSON event directly readable.
  It compresses the earlier observations together when there are at least
  two. A later correction restores them inside the same transaction before
  checking uniqueness.

The stores skip histories above 32 events, packed inputs over 256 KiB and
values that do not compress. Rotation is incremental. Enabling the option
does not scan or rewrite existing history. For persistent journals, first
upgrade all readers and writers, including maintenance tools. Older clients
cannot read archived events. Disabling new compression keeps existing
archives accessible to the upgraded readers.

Use the same calls to inspect either format. For an incoming request on
the receiving gateway, this example returns a short summary and the original
signed second event.

```elixir
{:ok, event} = ExGIP.status(gateway, :inbound, peer, request_id)
summary = Map.take(event, ["status", "sequence", "reason"])
{:ok, packet} = ExGIP.send_event(gateway, peer, request_id, 2)
stats = ExGIP.store_stats(gateway)
Map.take(stats, [:requests, :events, :archived_requests, :archive_bytes, :tombstones])
```

`archive_bytes` includes the packed payloads only. Backing indexes, active
data, allocator overhead and replay keys also occupy space.

## Retention and quotas

```elixir
opts =
  Keyword.merge(gateway_options,
    retention: [max_age: 86_400, interval: 60_000, batch_size: 250],
    journal: [
      max_requests: 100_000,
      max_live_requests: :infinity,
      max_reviews: 100_000,
      max_events: 256,
      max_document_bytes: 1_048_576
    ]
  )

{:ok, gateway} = ExGIP.start_link(opts)
stats = ExGIP.store_stats(gateway)
{:ok, count} = ExGIP.prune(gateway, before: DateTime.add(DateTime.utc_now(), -86_400), limit: 500)
```

The defaults shown above retire terminal transcripts after one day. The gateway checks for eligible rows every minute and processes up to 250 interactions per pass. A full pass schedules another short pass so the gateway can drain a backlog without holding one long transaction. Use `retention: false` for manual scheduling. A prune pass retires terminal interactions whose last observation is at or before the cutoff. It also deletes expired reviews in a separate bounded batch. Use a cutoff suitable for clients that might still need to recover outcomes.

An open or uncertain interaction can still carry a responsibility. It stays available for local work and reconciliation. Use `ExGIP.Worker` or your own inbox scheduler to advance or expire incoming requests. The store retains application resources and current relationships independently of the interaction journal.

Retiring a transcript deletes original body and observation bytes. One compact tombstone reserves its identity permanently within the domain journal. A retransmission reports `:retired_request`. The same key stays reserved even if a signer changes its payload, deadline or relationship. This makes bounded cleanup compatible with replay protection. If a durable store reaches its request-key budget, it reports `:journal_full` for fresh requests. Size the budget for the lifetime of the journal, raise it deliberately, or opt out of the key limit with `max_requests: :infinity` for a durable store with independent capacity planning.

### Size the two request limits independently

* `max_requests` counts all identities ever retained, including retired keys.
  At 10,000 fresh requests per day, 100,000 slots cover ten days. Plan a
  larger lifetime budget before reaching that ceiling.
* `max_live_requests` counts requests that still have a body. This includes
  open and uncertain interactions and terminal results awaiting cleanup.
  Each retired transcript frees one live slot. Size this limit for the
  recovery window, peak traffic and unresolved backlog.

For example, a durable gateway handling 10,000 new requests per day could
start with `journal: [max_requests: 5_000_000, max_live_requests: 50_000]`.
That allows 500 days of identities and five days of bodies at a constant
rate. Verify actual byte usage and provision headroom for traffic spikes.
These limits count requests. Large payloads also require a suitable
`max_document_bytes` and monitoring of the underlying storage.

Use `ExGIP.capacity(gateway)` to monitor `requests`, `live_requests` and
`reviews`. A finite limit reports `:warning` from 80% and `:full` at 100%.
Either request limit blocks new identities with `:journal_full`. Existing
interactions can still advance or reconcile. Investigate stalled work before
shortening retention. A client cannot recover a receipt after its removal.

The review limit also covers pre-authorized requests that never arrive. Updates to an existing review reuse its slot. Expired reviews free slots during cleanup.

The event limit reserves a terminal slot for a receiver whose decision keeps changing. An oversized completed output is recorded as a failure and leaves resource changes unstaged. The caller can set a smaller import limit, in which case it keeps its last verified observation when the limit is reached. The application owns the size of its current resource state, relationship catalog and local administrative data.

`ExGIP.store_stats/1` reports request keys including tombstones, the tombstone count, logical events, reviews and backend-specific byte estimates. See [measurements and profiling](storage-performance.md) for how to compare estimates with process and machine memory.

## Implement a store against another database

Use `store: MyApp.GIPStore` or pass backend options with `store: {MyApp.GIPStore, options}`. The [store adapter guide](store-adapters.md) explains how to implement `ExGIP.Store`, preserve transaction semantics and test replay protection after retention.
