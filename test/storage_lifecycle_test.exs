defmodule ExGIP.StorageLifecycleTest do
  use ExUnit.Case, async: false

  alias ExGIP.{Client, Example, Request, Transport, Wire}
  alias ExGIP.Store.ETS, as: ETSStore

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @edge "alpha-beta"
  @now ~U[2029-01-01 00:00:00Z]
  @moduletag tmp_dir: System.pid()

  defmodule CustomStore do
    @moduledoc false
    @behaviour ExGIP.Store

    # A custom backend can use its own connection and skip the optional count callback.
    @impl true
    def open(options, owner) do
      send(options[:observer], {:opened, owner})
      ETSStore.open(options, owner)
    end

    for {name, arity} <- ExGIP.Store.behaviour_info(:callbacks),
        name not in [:open, :request_count, :live_request_count, :review_count] do
      args = Macro.generate_arguments(arity, __MODULE__)
      @impl true
      defdelegate unquote(name)(unquote_splicing(args)), to: ETSStore
    end
  end

  defmodule External do
    @moduledoc false
    @behaviour ExGIP.Governance

    @impl true
    defdelegate disclose?(doc, context), to: Example

    @impl true
    def execute(_proposal, _resources, _context), do: :external
  end

  defmodule LargeOutcome do
    @moduledoc false
    @behaviour ExGIP.Governance

    @impl true
    def disclose?(doc, context), do: Example.disclose?(doc, context)

    @impl true
    def execute(_proposal, resources, _context) do
      units = for n <- 1..160, do: "unit-reference-#{n}"
      {:ok, %{"unit_refs" => units}, resources}
    end
  end

  setup %{tmp_dir: dir} do
    clock = start_supervised!({Agent, fn -> @now end})
    %{clock: clock, dir: dir, keys: Example.keys()}
  end

  defp gateway(domain, c, overrides) do
    clock = fn -> Agent.get(c.clock, & &1) end
    opts = Example.options(domain, c.keys, c.dir, Keyword.put(overrides, :clock, clock))
    start_supervised!({ExGIP, opts}, id: domain)
  end

  defp request(id, opts \\ []) do
    defaults = [
      id: id,
      from: @alpha,
      to: @beta,
      capability: "allocation.request@1.0",
      relation: %{"id" => "alpha-beta-partners", "generation" => 3},
      purpose: "capacity_planning",
      expires_at: DateTime.add(@now, 60),
      input: %{"unit_ref" => id},
      evidence_refs: ["attestation-482"]
    ]

    defaults |> Keyword.merge(opts) |> Request.new() |> Request.encode()
  end

  defp authorized(beta, raw) do
    :ok = ExGIP.put_relation(beta, Example.doc(@edge, "relation"))
    :ok = ExGIP.put_review(beta, raw, Example.facts(@edge))
  end

  defp completed(client, beta, raw) do
    authorized(beta, raw)
    {:ok, handle} = Client.submit(client, raw)
    {:ok, %{"status" => "admitted"}} = ExGIP.advance(beta, @alpha, handle.id)
    {:ok, %{"status" => "completed"}} = ExGIP.advance(beta, @alpha, handle.id)
    {:ok, %{"status" => "completed"}} = Client.sync(client, handle)
    handle
  end

  test "redelivery recovers only the original external result, including after archival and restart",
       c do
    alpha = gateway(@alpha, c, store: :ets)
    opts = [store: {:sqlite, hot_requests: 1}, adapter: External, external_worker: self()]
    beta = gateway(@beta, c, opts)
    client = Client.new(alpha, {Transport.Local, beta})

    completed = {:ok, %{"allocation_ref" => "ref-delivered"}}

    receipts =
      for {id, result} <- [{"delivered", completed}, {"failed", :failed}, {"recent", :failed}] do
        raw = request(id)
        authorized(beta, raw)
        assert {:ok, _} = Client.submit(client, raw)
        assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(beta, @alpha, id)
        assert {:ok, %{effect_id: digest}} = ExGIP.release_external(beta, @alpha, id)

        assert {:ok, %{"sequence" => 4} = event} =
                 ExGIP.reconcile_external(beta, @alpha, id, digest, result)

        {id, digest, result, event}
      end

    assert %{archived_requests: 2, events: 12} = ExGIP.store_stats(beta)
    stop_supervised!(@beta)
    beta = gateway(@beta, c, opts)

    for {id, digest, result, event} <- receipts do
      assert {:error, :invalid_transition} = ExGIP.release_external(beta, @alpha, id)
      assert {:ok, ^event} = ExGIP.reconcile_external(beta, @alpha, id, digest, result)

      assert {:error, :receipt_mismatch} =
               ExGIP.reconcile_external(beta, @alpha, id, "unrelated", result)

      assert {:error, :invalid_transition} =
               ExGIP.reconcile_external(
                 beta,
                 @alpha,
                 id,
                 digest,
                 {:ok, %{"allocation_ref" => "changed"}}
               )

      assert {:ok, ^event} = ExGIP.status(beta, :inbound, @alpha, id)
    end

    assert %{archived_requests: 2, events: 12} = ExGIP.store_stats(beta)
    assert [] == ExGIP.uncertain(beta)
    assert {:ok, 3} = ExGIP.prune(beta, before: @now)
    [{id, digest, result, _} | _] = receipts
    assert {:error, :retired_request} = ExGIP.reconcile_external(beta, @alpha, id, digest, result)
  end

  test "a local completion cannot be claimed as an external handoff", c do
    alpha = gateway(@alpha, c, store: :ets)
    beta = gateway(@beta, c, store: :ets, external_worker: self())
    client = Client.new(alpha, {Transport.Local, beta})
    body = request("local")
    handle = completed(client, beta, body)
    assert {:ok, %{"output" => output}} = Client.status(client, handle)

    assert {:error, :invalid_transition} =
             ExGIP.reconcile_external(beta, @alpha, handle.id, Wire.digest(body), {:ok, output})
  end

  test "invalid page cursors are rejected before reaching the gateway", c do
    beta = gateway(@beta, c, store: :ets)

    for cursor <- [:bad, %{peer: @alpha}, %ExGIP.Handle{peer: @alpha, id: nil}] do
      assert_raise ArgumentError, fn -> ExGIP.pending(beta, after: cursor) end
      assert_raise ArgumentError, fn -> ExGIP.uncertain(beta, after: cursor) end
    end

    assert [] = ExGIP.uncertain(beta)
  end

  test "custom adapter honours a hard quota and preserves retired keys", c do
    alpha = gateway(@alpha, c, store: {:sqlite, [database: Path.join(c.dir, "caller.db")]})
    opts = [store: {CustomStore, observer: self()}, journal: [max_requests: 1]]
    beta = gateway(@beta, c, opts)
    assert_receive {:opened, @beta}

    client = Client.new(alpha, {Transport.Local, beta})
    body = request("retained")
    handle = completed(client, beta, body)
    assert %{requests: 1, events: 3, reviews: 1, tombstones: 0} = ExGIP.store_stats(beta)
    {:ok, pre_prune_query} = ExGIP.event_request(alpha, @beta, handle.id, 3)

    assert {:ok, 1} = ExGIP.prune(beta, before: @now)
    assert %{requests: 1, events: 0, reviews: 0, tombstones: 1} = ExGIP.store_stats(beta)
    assert %{requests: %{remaining: 0, status: :full}, tombstones: 1} = ExGIP.capacity(beta)
    assert {:error, :unknown_event} = ExGIP.dispatch(beta, Wire.pack(pre_prune_query))
    assert {:error, :unknown_event} = ExGIP.send_event(beta, @alpha, handle.id, 3)
    assert {:error, {:delivery_failed, ^handle, :retired_request}} = Client.retry(client, handle)

    modified = request("retained", expires_at: DateTime.add(@now, 900))
    changed = modified |> Wire.sign(elem(c.keys[@alpha], 1)) |> Wire.pack()
    assert {:error, :retired_request} = ExGIP.dispatch(beta, changed)
    assert {:error, :retired_request} = ExGIP.put_review(beta, body, Example.facts(@edge))
    assert {:error, :retired_request} = ExGIP.advance(beta, @alpha, handle.id)
    assert {:error, :retired_request} = ExGIP.status(beta, :inbound, @alpha, handle.id)
    assert {:error, {:delivery_failed, _, :journal_full}} = Client.submit(client, request("new"))
    assert {:ok, 0} = ExGIP.prune(beta, before: @now)
  end

  for backend <- [:ets, :mnesia, :sqlite, :custom] do
    test "#{backend} frees live capacity without releasing a retired identity", c do
      store =
        case unquote(backend) do
          :ets ->
            :ets

          :sqlite ->
            {:sqlite, database: Path.join(c.dir, "retained.sqlite3")}

          :mnesia ->
            on_exit(fn -> :mnesia.delete_table(:ex_gip_live_test) end)
            {:mnesia, table: :ex_gip_live_test, compact: true}

          :custom ->
            {CustomStore, observer: self()}
        end

      alpha = gateway(@alpha, c, store: :ets)
      beta = gateway(@beta, c, store: store, journal: [max_live_requests: 1, max_requests: 2])
      client = Client.new(alpha, {Transport.Local, beta})
      first = completed(client, beta, request("first"))

      assert %{requests: %{remaining: 1}, live_requests: %{used: 1, status: :full}} =
               ExGIP.capacity(beta)

      assert {:error, {:delivery_failed, second, :journal_full}} =
               Client.submit(client, request("second"))

      assert {:ok, 1} = ExGIP.prune(beta, before: @now)
      assert %{live_requests: %{remaining: 1}, tombstones: 1} = ExGIP.capacity(beta)
      assert {:error, {:delivery_failed, ^first, :retired_request}} = Client.retry(client, first)
      assert {:ok, ^second} = Client.retry(client, second)
      assert {:ok, 0} = ExGIP.prune(beta, before: @now)
      assert %{requests: %{status: :full}, live_requests: %{used: 1}} = ExGIP.capacity(beta)
    end
  end

  test "live request limits must be positive or unlimited" do
    for invalid <- [0, -1, false] do
      assert_raise ArgumentError, fn -> ExGIP.Journal.configure(max_live_requests: invalid) end
    end
  end

  for backend <- [:ets, :sqlite] do
    test "#{backend} cold transcripts supply signed evidence and block replay after retirement",
         c do
      opts = [store: {unquote(backend), hot_requests: 1}, retention: false]
      alpha = gateway(@alpha, c, opts)
      beta = gateway(@beta, c, opts)
      client = Client.new(alpha, {Transport.Local, beta})
      raw = request("first")
      handle = completed(client, beta, raw)
      assert {:ok, original} = Client.status(client, handle)
      assert {:ok, proof} = ExGIP.send_event(beta, @alpha, handle.id, 3)
      assert {:ok, admission} = ExGIP.send_event(beta, @alpha, handle.id, 2)
      completed(client, beta, request("second"))
      assert %{archived_requests: 1, requests: 2, events: 6} = ExGIP.store_stats(alpha)
      assert %{archived_requests: 1, requests: 2, events: 6} = ExGIP.store_stats(beta)
      assert {:ok, ^proof} = ExGIP.send_event(beta, @alpha, handle.id, 3)
      assert {:ok, ^admission} = ExGIP.send_event(beta, @alpha, handle.id, 2)
      assert {:ok, ^original} = Client.status(client, handle)
      assert {:ok, ^handle} = Client.retry(client, handle)
      assert %{requests: 2, events: 6} = ExGIP.store_stats(beta)
      assert {:ok, 2} = ExGIP.prune(beta, before: @now)

      assert {:error, {:delivery_failed, ^handle, :retired_request}} =
               Client.retry(client, handle)
    end
  end

  test "pruning a caller projection keeps its saved identity unavailable for reuse", c do
    alpha = gateway(@alpha, c, store: :ets, retention: false)
    beta = gateway(@beta, c, store: :ets)
    client = Client.new(alpha, {Transport.Local, beta})
    raw = request("outbound")
    handle = completed(client, beta, raw)
    assert {:ok, packet} = ExGIP.send_event(beta, @alpha, handle.id, 3)

    assert {:ok, 0} = ExGIP.prune(alpha)
    assert {:ok, 1} = ExGIP.prune(alpha, before: @now)
    assert {:error, :retired_request} = Client.status(client, handle)
    assert {:error, :retired_request} = Client.retry(client, handle)
    assert {:error, :retired_request} = ExGIP.event_request(alpha, @beta, handle.id, 3)
    assert {:error, :retired_request} = Client.submit(client, raw)
    assert {:error, :retired_request} = ExGIP.ingest(alpha, packet)
  end

  test "configured cutoff and page size bound work and preserve open requests", c do
    alpha = gateway(@alpha, c, store: :ets)

    beta =
      gateway(@beta, c, store: :ets, retention: [max_age: 10, interval: 60_000, batch_size: 1])

    client = Client.new(alpha, {Transport.Local, beta})
    completed(client, beta, request("done-1"))
    completed(client, beta, request("done-2"))
    {:ok, pending} = Client.submit(client, request("open"))
    assert {:ok, 0} = ExGIP.prune(beta)
    assert {:error, :invalid_prune_options} = ExGIP.prune(beta, before: DateTime.add(@now, 1))
    assert {:error, :invalid_prune_options} = ExGIP.prune(beta, before: @now, limit: 0)

    Agent.update(c.clock, fn _ -> DateTime.add(@now, 10) end)
    assert {:ok, 1} = ExGIP.prune(beta)
    assert %{tombstones: 1, events: 4} = ExGIP.store_stats(beta)
    send(beta, :prune)
    assert %{tombstones: 2, events: 1} = ExGIP.store_stats(beta)
    assert [%ExGIP.Handle{peer: @alpha, id: "open"}] = ExGIP.pending(beta)
    assert {:ok, %{"status" => "received"}} = Client.sync(client, pending)
  end

  test "bounded history leaves a terminal slot for an interaction that keeps changing", c do
    alpha = gateway(@alpha, c, store: :ets)
    beta = gateway(@beta, c, store: :ets, journal: [max_events: 3])
    client = Client.new(alpha, {Transport.Local, beta})
    raw = request("history")
    authorized(beta, raw)
    :ok = ExGIP.put_review(beta, raw, %{"permit" => true})
    {:ok, handle} = Client.submit(client, raw)
    assert {:ok, %{"status" => "needs_information"}} = ExGIP.advance(beta, @alpha, handle.id)
    assert {:ok, %{"sequence" => 2}} = ExGIP.advance(beta, @alpha, handle.id)
    :ok = ExGIP.put_review(beta, raw, Example.facts(@edge))

    assert {:ok, %{"status" => "declined", "reason" => "history_limit", "sequence" => 3}} =
             ExGIP.advance(beta, @alpha, handle.id)

    assert {:ok, %{"status" => "declined"}} = Client.sync(client, handle)
    assert %{events: 3} = ExGIP.store_stats(beta)
  end

  test "each caller can cap imported event history and preserve its last good state", c do
    alpha = gateway(@alpha, c, store: :ets, journal: [max_events: 3])
    beta = gateway(@beta, c, store: :ets, journal: [max_requests: :infinity])
    client = Client.new(alpha, {Transport.Local, beta})
    raw = request("history")
    authorized(beta, raw)
    :ok = ExGIP.put_review(beta, raw, %{"permit" => true})
    {:ok, handle} = Client.submit(client, raw)
    assert {:ok, %{"status" => "needs_information"}} = ExGIP.advance(beta, @alpha, handle.id)
    :ok = ExGIP.put_review(beta, raw, Example.facts(@edge))
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(beta, @alpha, handle.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(beta, @alpha, handle.id)
    assert {:error, :history_limit} = Client.sync(client, handle)
    assert {:ok, %{"status" => "admitted"}} = Client.status(client, handle)
  end

  test "byte budget rejects oversized packets and persists a bounded output failure", c do
    alpha = gateway(@alpha, c, store: :ets, journal: [max_document_bytes: 1024])

    beta =
      gateway(@beta, c, store: :ets, journal: [max_document_bytes: 1024], adapter: LargeOutcome)

    client = Client.new(alpha, {Transport.Local, beta})

    large = request("large", input: %{"unit_ref" => String.duplicate("x", 2000)})
    packet = Wire.sign(large, elem(c.keys[@alpha], 1))
    assert {:error, :document_too_large} = ExGIP.ingest(beta, packet)
    assert {:error, :document_too_large} = ExGIP.ingest(beta, Wire.pack(packet))
    assert {:error, :document_too_large} = ExGIP.dispatch(beta, Wire.pack(packet))
    assert {:error, :document_too_large} = Client.submit(client, large)
    assert {:error, :document_too_large} = ExGIP.put_review(beta, large, %{})
    assert {:error, :invalid_packet} = ExGIP.ingest(beta, %{})

    query =
      request("query",
        capability: "capacity.search@1.0",
        input: %{"pool_ref" => "p"},
        evidence_refs: []
      )

    assert :ok = ExGIP.put_relation(beta, Example.doc(@edge, "relation"))

    assert {:error, :document_too_large} =
             ExGIP.put_review(beta, query, %{
               "permit" => true,
               "local_note" => String.duplicate("x", 2000)
             })

    assert :ok = ExGIP.put_review(beta, query, %{"permit" => true})
    {:ok, handle} = Client.submit(client, query)
    {:ok, _} = ExGIP.advance(beta, @alpha, handle.id)

    assert {:ok, %{"status" => "failed", "reason" => "output_too_large"}} =
             ExGIP.advance(beta, @alpha, handle.id)

    assert {:ok, %{"status" => "failed"}} = Client.sync(client, handle)
  end

  test "expired orphan reviews free capacity while same-body updates reuse the old slot", c do
    beta = gateway(@beta, c, store: {CustomStore, observer: self()}, journal: [max_reviews: 1])
    raw = request("orphan")
    other = request("replacement", expires_at: DateTime.add(@now, 600))
    assert :ok = ExGIP.put_review(beta, raw, %{"permit" => false})
    assert :ok = ExGIP.put_review(beta, raw, %{"permit" => true})
    assert {:error, :review_limit} = ExGIP.put_review(beta, other, %{"permit" => true})
    assert %{reviews: 1, requests: 0} = ExGIP.store_stats(beta)
    expiry = DateTime.add(@now, 60)
    Agent.update(c.clock, fn _ -> expiry end)
    assert {:ok, 0} = ExGIP.prune(beta, before: expiry)
    assert %{reviews: 0, requests: 0} = ExGIP.store_stats(beta)
    assert :ok = ExGIP.put_review(beta, other, %{"permit" => true})
  end

  test "Mnesia gateway resumes the same namespace and rejects an old retired identity", c do
    table = :ex_gip_gateway_lifecycle_test
    on_exit(fn -> :mnesia.delete_table(table) end)
    store = {:mnesia, table: table}
    alpha = gateway(@alpha, c, store: :ets)
    beta = gateway(@beta, c, store: store)
    client = Client.new(alpha, {Transport.Local, beta})
    handle = completed(client, beta, request("durable-tombstone"))
    assert {:ok, 1} = ExGIP.prune(beta, before: @now)
    :ok = stop_supervised(@beta)

    beta = gateway(@beta, c, store: store)
    assert %{reviews: 0, tombstones: 1} = ExGIP.store_stats(beta)
    resumed = Client.new(alpha, {Transport.Local, beta})
    assert {:error, {:delivery_failed, ^handle, :retired_request}} = Client.retry(resumed, handle)
  end

  test "selector defaults to ETS, supports the application setting, and keeps database compatibility",
       c do
    opts = Example.options(@beta, c.keys, c.dir) |> Keyword.delete(:database)

    {:ok, gateway} = start_supervised({ExGIP, opts}, id: :default_store)
    assert %{memory_bytes: n, disk_bytes: 0} = ExGIP.store_stats(gateway)
    assert is_integer(n) and n > 0

    Application.put_env(:ex_gip, :store, {CustomStore, observer: self()})
    on_exit(fn -> Application.delete_env(:ex_gip, :store) end)
    assert {:ok, _} = start_supervised({ExGIP, opts}, id: :application_store)
    assert_receive {:opened, @beta}

    persistent = gateway(@beta, c, [])
    assert %{memory_bytes: nil, disk_bytes: n} = ExGIP.store_stats(persistent)
    assert is_integer(n) and n > 0
  end
end
