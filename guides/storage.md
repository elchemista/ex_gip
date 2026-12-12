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

With `compact: true`, ETS and Mnesia store a short transcript in the same row
as its latest observation. The limit is eight events and 8,192 bytes of event
bodies plus IDs. Crossing either limit moves all observations to indexed
rows in the same transaction. The layout preserves the original bytes,
sequence, identities and replay checks.

| Backend | Default layout | Effect of `compact: true` |
| --- | --- | --- |
| ETS | Compact | Enables short transcripts and OTP row compression. `compact: false` creates an uncompressed table with separate event and identity rows. |
| Mnesia | Indexed | Enables short transcripts. Creating a table with this setting also enables OTP row compression in RAM for every domain sharing the table. Reopening an existing table preserves its RAM layout. |
| SQLite | Indexed | Uses its own indexed layout. Configure older history with `hot_requests`. |

Row compression trades CPU on reads and writes for potentially lower RAM
usage. Savings depend on the data. A large binary can dominate the size of
a row even when the table uses compression. During an ETS transaction the
undo log holds the original value of each changed key once. Repeated writes
to the same key can release intermediate values before the transaction ends.

## Keep recent results ready to read

The window counts completed or otherwise terminal interactions in each
gateway. Open and uncertain requests always stay available to the worker.
Compression leaves logical event counts, original bytes and replay checks
intact. The original observation bodies are available until retention retires
the transcript. A compressed request still consumes a live request slot.

```elixir
# Choose one backend when starting a gateway.
store = {:ets, hot_requests: 1_000}
store = {:mnesia, storage: :disc_copies, compact: true, hot_requests: 1_000}
store = {:sqlite, database: "/var/lib/myapp/gip.sqlite3", hot_requests: 1_000}
```

The default window is 1,000 for compact ETS. Indexed ETS, Mnesia and SQLite
default to `:infinity`. Set a positive integer to keep that many recent
terminal interactions out of the archive. A finite window adds an order
index, so a small journal can cost more until enough results have moved to
the archive. Set `hot_requests: :infinity` to stop archiving future results.
The independent row compression setting stays in effect.

* ETS and Mnesia move the request body and its observations into a single
  compressed record. The latest status, sequence and observation time remain
  in its header. Ordering follows completion, even for equal timestamps.
* SQLite leaves the original request and final JSON event directly readable.
  It compresses the earlier observations together when there are at least
  two. A later correction restores them inside the same transaction before
  checking uniqueness.

A completion rotates at most two older entries. Lowering the window drains
the tracked backlog gradually as more work completes. Pruning and corrections
remove entries from the queue. Enabling a window starts tracking new
completions and leaves older untracked results in place.

The stores skip histories above 32 events, inputs over 256 KiB and values
that do not compress. The input bound includes encoding overhead. In SQLite
it applies to the earlier observations being packed, so a large final event
can remain directly readable alongside a small archived prefix. An archived
read can require decompressing the whole packet for one event. Recent
results and histories skipped by compression keep their normal layout.

Use the same calls to inspect either format. For an incoming request on
the receiving gateway, this example returns a short summary and asks the
gateway to sign the original second event under current disclosure policy.

```elixir
{:ok, event} = ExGIP.status(gateway, :inbound, peer, request_id)
summary = Map.take(event, ["status", "sequence", "reason"])
{:ok, packet} = ExGIP.send_event(gateway, peer, request_id, 2)
stats = ExGIP.store_stats(gateway)
Map.take(stats, [:requests, :events, :archived_requests, :archive_bytes, :tombstones])
```

`archive_bytes` includes the packed payloads only. Backing indexes, active
data, allocator overhead and replay keys also occupy space.

## Upgrade a persistent journal

1. Preserve a consistent backup. Upgrade all readers and writers, including
   maintenance tools, before enabling a finite archive window or compact
   Mnesia transcripts.
2. Keep the same domain and file or table. On the first open of an older
   SQLite journal, ExGIP initializes missing counters from existing records
   in a transaction. This can take time on a large file. Existing transcripts
   stay in place. The original journal format also needs a one-time backfill
   of pending and retention indexes. Terminal records from that format start
   their retention window at migration.
3. Check `ExGIP.store_stats/1`, read a known retained event and verify the
   pending and uncertain queues. Then enable the desired window. SQLite
   updates event and archive counts on writes, corrections and retirement.
   Reading the counters no longer scans the archive.
4. To pause new archiving, set `hot_requests: :infinity`. Existing packed
   records remain readable in the upgraded version. Turning off `compact`
   likewise leaves existing short transcripts readable. Older releases
   cannot decode these layouts. Keep upgraded readers while such records
   remain in the journal.

New SQLite files use incremental vacuum to reclaim free pages in bounded
passes. Older files may reuse free pages without shrinking. A drop in
`archive_bytes` therefore need not produce a matching drop in file size.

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

The defaults shown above retire terminal transcripts after one day. The
gateway checks for eligible rows every minute and processes up to 250
interactions per pass. A full pass schedules another short pass so the
gateway can drain a backlog without holding one long transaction. Use
`retention: false` for manual scheduling. A prune pass retires terminal
interactions whose last observation is at or before the cutoff. It also
deletes expired reviews in a separate bounded batch. Use a cutoff suitable
for clients that might still need to recover outcomes.

Open and uncertain interactions stay available for work and reconciliation.
By default, the optional `ExGIP.Worker` scans one page of up to 32 pending
requests, advances each at most once and waits 1,000 ms between passes.
Tune `batch_size` and `interval` for the expected load. A separate application
worker handles [uncertain requests](interaction-lifecycle.md#recover-a-released-effect-on-the-receiver).
The store retains application resources and current relationships
independently of the journal.

Retiring a transcript deletes the original body and observation bytes. One
compact tombstone reserves its identity permanently within the domain journal.
A retransmission reports `:retired_request`. The same key stays reserved even
if a signer changes its payload, deadline or relationship. Raise the key
limit before saturation or set `max_requests: :infinity` when you manage
durable storage capacity independently.

### Size the two request limits independently

* `max_requests` counts all identities ever retained, including retired keys.
  At 10,000 fresh requests per day, 100,000 slots cover ten days. Plan a
  higher lifetime limit before reaching that ceiling.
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

Each capacity entry includes `used`, `remaining`, `limit` and `status`.
An unlimited entry reports `remaining: :infinity` and `status: :ok`.
`tombstones` is a separate count. Send warnings to the application's
monitoring system. For example, when usage reaches 80%, check physical
storage, raise the affected limit if appropriate and restart the gateway
with its existing durable journal. Recheck capacity before accepting more
traffic. Deleting tombstones to free keys would lose replay protection.

### Other limits

* `max_reviews` also covers pre-authorized requests that never arrive.
  Updates reuse the existing slot. A new review at the limit returns
  `:review_limit`. Cleanup removes expired reviews.
* `max_events` defaults to 256 and accepts values of at least three. A
  receiver reserves a terminal slot. An external release needs two slots
  after admission, one for uncertainty and one for the final outcome.
  The shortest external history therefore needs four events. With only
  one slot left, release returns `:history_limit` and an ordinary advance
  of that external request records `declined` with reason `history_limit`.
  Allow headroom for review changes. A caller with a lower import limit
  keeps its last verified observation when that limit is reached.
* `max_document_bytes` defaults to 1 MiB and accepts values of at least
  1,024. The gateway also bounds packed responses before decoding. A local
  completed event that is too large becomes a failure without staging a
  resource change. An oversized external confirmation returns
  `:document_too_large` and leaves the attempt uncertain. The application
  manages the size of its current resources, relationships and local
  administrative data.

`ExGIP.store_stats/1` reports request keys including tombstones, the tombstone count, logical events, reviews and backend-specific byte estimates. See [measurements and profiling](storage-performance.md) for how to compare estimates with process and machine memory.

## Implement a store against another database

Use `store: MyApp.GIPStore` or pass backend options with `store: {MyApp.GIPStore, options}`. The [store adapter guide](store-adapters.md) explains how to implement `ExGIP.Store`, preserve transaction semantics and test replay protection after retention.
