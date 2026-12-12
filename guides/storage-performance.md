# Storage performance and memory

Run the benchmark from the ExGIP checkout. Each backend can run in a fresh BEAM with the same scheduler count.

```sh
mix deps.get

for backend in ets mnesia sqlite; do
  ERL_FLAGS='+S 4:4' MIX_ENV=prod mix run bench/storage.exs \
    --backends "$backend" --warmup 200 --count 2000 --profile-count 100
done
```

The final JSON line contains the measurements. The optional call profiler requires OTP Tools. Omit `--profile-count` to collect timing and memory alone. Every round starts two gateways with temporary keys and an empty journal. The Mnesia round creates an isolated disk schema and uses `disc_copies`. The SQLite round creates fresh files with synchronous commits. The ETS stores belong to their gateway processes.

A journey writes a review, submits a signed read-only proposal, advances the receiver through admission and completion, then verifies three independently signed observations on the caller. It uses the in-VM carrier, so timings include gateway messaging, contract validation and cryptography. Each journey uses a distinct request ID and leaves the application resource map unchanged.

The script measures a warmup phase and a larger measured phase. It records counts, table storage, directory bytes and gateway process memory after each phase. It then prunes all eligible interactions on both gateways in batches of at most 1,000. The separate optional OTP `cprof` pass counts calls into selected gateway and store modules. It runs after the timing and memory snapshots. Each phase reports p50 and p95 in microseconds.

To compare layouts in fresh test journals, run both commands with the same
workload. The JSON reports the effective `compact` setting. SQLite uses its
own schema and ignores the compact switch. All three stores accept
`--hot-requests 1000`. Use `--hot-requests 0` to disable archival in the
benchmark. For a fair comparison of the two event layouts alone, keep
archival disabled in both runs.

```sh
MIX_ENV=test mix run bench/storage.exs --backends ets,mnesia --warmup 20 --count 320 --no-compact --hot-requests 0
MIX_ENV=test mix run bench/storage.exs --backends ets,mnesia --warmup 20 --count 320 --compact --hot-requests 0
```

## Reading the counters

| Counter | Scope |
| --- | --- |
| `table_rows` | Physical ETS or Mnesia records, including indexes and counters. Count the shared Mnesia value once. Compare `events` for the number of logical observations. |
| `memory_bytes` | ETS allocator words converted to bytes. For Mnesia this is the shared table total, reported by each domain. Add the ETS values across domains and count the Mnesia value once. Large reference-counted binaries can live outside the table allocation. |
| `vm_binary_bytes` | Binary allocation for the BEAM, including payloads retained outside ETS. It varies with garbage collection and unrelated BEAM allocation. |
| `gateway_process_bytes` | Sum of reported process memory for the two gateways after an explicit collection. This is measured separately from the table. |
| `disk_bytes` | SQLite main database page allocation or Mnesia table files. SQLite's native page cache is outside the BEAM counters. |
| `store_directory_bytes` | Files in the benchmark's temporary storage directory for the chosen backend. The Mnesia number includes the shared transaction log. |

SQLite may keep freed pages for future writes. New databases use incremental vacuum, so it can also release some pages during bounded cleanup. Mnesia records durable deletes in its logs. The script records the immediate disk total and a second observation after an explicit local log dump. The dump runs on the temporary benchmark node and can leave history in the table log. [Mnesia log dump](https://www.erlang.org/doc/apps/mnesia/mnesia.html#dump_log/0)

## Reference run with separate event rows

Elixir 1.20.4, OTP 29, Linux x86-64 on an Intel Core Ultra 5 125H with four BEAM schedulers. Each run warmed up with 200 distinct requests and measured 2,000 more. The current adapters ran sequentially in one BEAM. The legacy row uses the same workload in a separate BEAM on the original SQLite-only implementation. Timings are a snapshot of one host and workload. Use the script with representative payloads and disks for capacity decisions.

| Backend | Warmup journeys/s | Measured journeys/s | p50 ms | p95 ms | Cleanup ms across both journals |
| --- | ---: | ---: | ---: | ---: | ---: |
| Original SQLite | 234.0 | 250.3 | 3.919 | 5.118 | — |
| ETS | 419.8 | 349.1 | 2.943 | 3.381 | 149 |
| Mnesia disc copies | 174.8 | 205.0 | 4.655 | 7.214 | 1,273 |
| SQLite adapter | 242.0 | 217.1 | 4.281 | 6.422 | 149 |

Live table allocation, in MiB across both journals.

| Backend | After 200 journeys | After 2,200 journeys | After pruning |
| --- | ---: | ---: | ---: |
| ETS | 1.27 | 13.80 | 1.06 |
| Mnesia disc copies | 1.54 | 16.82 | 1.36 |

Temporary storage files, in MiB across both journals.

| Backend | After 200 journeys | After 2,200 journeys | Immediately after pruning | After Mnesia log dump |
| --- | ---: | ---: | ---: | ---: |
| Original SQLite | 1.03 | 10.23 | — | — |
| ETS | 0.00 | 0.00 | 0.00 | — |
| Mnesia disc copies | 1.66 | 14.55 | 27.72 | 28.08 |
| SQLite adapter | 1.21 | 11.28 | 8.41 | — |

The cleanup removed **13,200 event rows and 2,200 reviews**, leaving **4,400 compact tombstones** across the two gateways. ETS table allocation dropped **92.3%** and the Mnesia table dropped **91.9%**. SQLite file allocation dropped **25.5%** with bounded incremental vacuum. Mnesia's immediate disk usage grew as the durable transaction history recorded the deletes. The explicit local log dump in this run still retained table-log history.

## Indexed inbox lookup

Run `ERL_FLAGS="+S 4:4" mix run bench/pending.exs` for the focused SQLite benchmark. It loads 5,000 transcripts (10,000 events), leaves 25 pending and checks that the original query and the projection index return the same page. Over 120 reads per implementation, median latency dropped from 9.29 ms to 50 µs and p95 from 11.27 ms to 68 µs on the same host.

## Profile findings

Signed observation retrieval was the largest measured stage. Its p50 was **2.13 ms** with ETS, **3.04 ms** with Mnesia and **2.85 ms** with SQLite. The caller pulls and verifies three events per journey. The wire object parser ran 152 field callbacks per journey on every backend. This is a count from OTP `cprof`. Time by stage comes from the uninstrumented run.

The SQLite adapter prepared 54 statements per journey in the call profile. The original implementation prepared 44. The new adapter maintains projection, retention and quota metadata inside the same transaction. The cost appears in the measured throughput and disk footprint before cleanup. The ETS default avoids those disk commits and loses its journal when its gateway exits. Choose the backing store using both timing and each domain's persistence requirements.

The first Mnesia benchmark with transactional event iteration hit the gateway's five-second call timeout on a 1,000-interaction cleanup batch. Pruning now reads the due indexes before mutating them and removes each event by its known sequence key. The measured **1.27 seconds** covers all six cleanup batches across both journals.
