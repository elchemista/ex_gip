# Changelog

## 0.1.1

ExGIP 0.1.1 keeps the GIP 0.1 wire format. `ExGIP.version/0` reports the
package version, which also supplies the default MCP server version.

### Delivery and recovery

* Verify receipt of an exact request with `ExGIP.Client.delivery_receipt/2`.
  The caller checks its saved bytes before contacting the peer. A verified
  receipt establishes intake even when the recipient declines.
* Preserve retry handles when a carrier raises or throws. Synchronization
  checks the packed response size, signature, peer, request and sequence
  before updating the journal. Concurrent readers can reuse a newer verified
  observation.
* Remote GIP handlers and runtime bindings with declared effects can return
  `:external`. A designated application worker can release the operation
  once, look up unresolved effects and reconcile a verified provider result.
  The gateway reserves room for the uncertain and terminal observations.
* Disabling a capability blocks further releases. A worker can still report
  the result of an earlier handoff against its historical contract. Repeating
  the same confirmation returns the retained event. A conflicting result is
  rejected.

See [interaction recovery](guides/interaction-lifecycle.md) and
[external effects](guides/governance-adapters.md#external-effects).

### Storage and upgrades

* Configure `hot_requests` to archive eligible terminal history and
  `max_live_requests` to bound retained request bodies independently of
  lifetime identities. `ExGIP.capacity/1` exposes remaining slots and
  warnings. Retired keys stay reserved.
* Compact ETS uses OTP row compression and keeps one original value per
  modified key for rollback. New compact Mnesia tables also compress rows
  in memory. Repeated uncertain observations keep one queue entry.
* SQLite tracks events and archive size with transactional counters. Window
  rotation handles corrections, pruning and smaller limits after reopening.
  The original request and final event remain directly readable.
* Upgrade persistent journal readers before enabling compact Mnesia records
  or archived history. The first SQLite open initializes missing counters
  without rewriting transcripts. See the [migration guide](guides/storage.md#upgrade-a-persistent-journal).

### Spectre example

The optional standalone demo uses the SpectreGIP bridge with Spectre 0.5.1
and ExGAM 0.1.2. The core ExGIP application remains independent of these
libraries.
