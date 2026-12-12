defmodule ExGIP.OTPStoreTest do
  use ExUnit.Case, async: false

  alias ExGIP.{Handle, Wire}
  alias ExGIP.Store.{ETS, Mnesia}

  @owner "https://beta.example"
  @peer "https://alpha.example"
  @third "https://gamma.example"

  test "compact storage options must be booleans" do
    assert {:error, :invalid_ets_options} = ETS.open([compact: :auto], @owner)
    assert {:error, :invalid_mnesia_options} = Mnesia.open([compact: :auto], @owner)
    assert {:error, :invalid_ets_options} = ETS.open([hot_requests: 0], @owner)
    assert {:error, :invalid_mnesia_options} = Mnesia.open([hot_requests: -1], @owner)
  end

  for adapter <- [ETS, Mnesia] do
    test "#{inspect(adapter)} uses OTP row compression only for newly created compact tables" do
      adapter = unquote(adapter)
      {:ok, compact} = adapter.open([table: :ex_gip_compact_rows, compact: true], @owner)
      {:ok, plain} = adapter.open([table: :ex_gip_plain_rows, compact: false], @owner)

      on_exit(fn ->
        cleanup(adapter, compact)
        cleanup(adapter, plain)
      end)

      assert :ets.info(compact.location, :compressed)
      refute :ets.info(plain.location, :compressed)
    end

    test "#{inspect(adapter)} keeps a single uncertain entry until resolution" do
      adapter = unquote(adapter)
      {:ok, store} = adapter.open([table: :ex_gip_uncertain_updates], @owner)
      on_exit(fn -> cleanup(adapter, store) end)
      key = [@peer, @owner, "hold"]

      adapter.transaction(store, fn ->
        :ok = adapter.remember(store, key, "original")
        add(adapter, store, key, 1, "admitted", 1)
        add(adapter, store, key, 2, "uncertain", 2)
        add(adapter, store, key, 3, "uncertain", 3)
        assert [%Handle{id: "hold"}] = adapter.uncertain(store, @owner, nil, 2)
        assert [] = adapter.pending(store, @owner, nil, 2)
        assert 0 = adapter.prune(store, 10, 10)
        add(adapter, store, key, 4, "completed", 4)
        assert [] = adapter.uncertain(store, @owner, nil, 2)
      end)
    end

    test "#{inspect(adapter)} detaches the domain namespace from a larger buffer" do
      adapter = unquote(adapter)

      packet =
        "https://" <>
          String.duplicate("a", 48) <>
          "." <> String.duplicate("b", 48) <> ".example" <> String.duplicate(" ", 1_000_000)

      owner = binary_part(packet, 0, byte_size(packet) - 1_000_000)
      assert :binary.referenced_byte_size(owner) == byte_size(packet)
      {:ok, store} = adapter.open([table: :ex_gip_detached_owner], owner)
      on_exit(fn -> cleanup(adapter, store) end)
      assert store.owner == owner
      assert :binary.referenced_byte_size(store.owner) == byte_size(owner)
    end

    test "#{inspect(adapter)} rolls back batched pruning of compressed and indexed history" do
      adapter = unquote(adapter)
      opts = [table: :ex_gip_archive_prune, compact: false, hot_requests: 1]
      {:ok, store} = adapter.open(opts, @owner)
      on_exit(fn -> cleanup(adapter, store) end)
      [old, recent, last] = keys = for id <- ~w(a b c), do: [@peer, @owner, id]
      body = fn key -> String.duplicate("payload", 80) <> List.last(key) end
      digest = fn key -> Wire.digest(body.(key)) end

      adapter.transaction(store, fn ->
        for key <- keys do
          :ok = adapter.remember(store, key, body.(key))
          add(adapter, store, key, 1, "admitted", 10)
          add(adapter, store, key, 2, "completed", 15)
        end

        :ok = adapter.put_review(store, digest.(old), "retain until retired", 100)
        :ok = adapter.put_review(store, digest.(recent), "expired", 5)
        :ok = adapter.put_review(store, "orphan", "expired", 6)
        assert %{events: 6, reviews: 3, archived_requests: 2} = adapter.stats(store)
      end)

      assert {:error, :rollback} =
               adapter.transaction(store, fn ->
                 assert 3 = adapter.prune(store, 15, 3)
                 assert %{events: 0, reviews: 0, archived_requests: 0} = adapter.stats(store)
                 assert 0 = adapter.live_request_count(store)
                 {:error, :rollback}
               end)

      adapter.transaction(store, fn ->
        assert %{events: 6, reviews: 3, archived_requests: 2} = adapter.stats(store)
        assert adapter.request(store, old) == body.(old)
        assert adapter.event_id?(store, last, "event-2")
        assert 3 = adapter.live_request_count(store)
        assert 2 = adapter.prune(store, 15, 2)

        assert %{events: 2, reviews: 0, tombstones: 2, archived_requests: 0} =
                 adapter.stats(store)

        assert :pruned = adapter.request(store, old)
        assert nil == adapter.review(store, digest.(old))
        assert 1 = adapter.live_request_count(store)
        assert 1 = adapter.prune(store, 15, 2)
        assert 0 = adapter.live_request_count(store)
        assert 3 = adapter.request_count(store)
      end)
    end

    test "#{inspect(adapter)} archives by completion order and restores bytes even after rollback" do
      adapter = unquote(adapter)

      {:ok, store} =
        adapter.open([table: :ex_gip_archive, compact: true, hot_requests: 1], @owner)

      on_exit(fn -> cleanup(adapter, store) end)
      [old, recent, uncertain] = for id <- ["z", "a", "m"], do: [@peer, @owner, id]
      body = String.duplicate("the original request ", 30)

      adapter.transaction(store, fn ->
        for key <- [old, recent, uncertain] do
          :ok = adapter.remember(store, key, body)
          add(adapter, store, key, 1, "received", 10)
        end

        add(adapter, store, old, 2, "completed", 11)
        add(adapter, store, uncertain, 2, "uncertain", 11)
        assert %{archived_requests: 0} = adapter.stats(store)
      end)

      assert {:error, :rollback} =
               adapter.transaction(store, fn ->
                 add(adapter, store, recent, 2, "completed", 11)
                 assert %{archived_requests: 1} = adapter.stats(store)
                 {:error, :rollback}
               end)

      adapter.transaction(store, fn ->
        assert %{archived_requests: 0, events: 5} = adapter.stats(store)
        assert adapter.latest(store, recent) == "1:received"
        add(adapter, store, recent, 2, "completed", 11)
        assert %{archived_requests: 1, archive_bytes: bytes, events: 6} = adapter.stats(store)
        assert bytes > 0 and bytes < byte_size(body)
        assert {:archive, {2, "completed", 11}, _} = adapter.get(store, {:latest, old, nil})
        assert {:inline, _, _, _} = adapter.get(store, {:latest, recent, nil})
        assert adapter.request(store, old) == body
        assert adapter.event(store, old, 1) == "1:received"
        assert adapter.latest(store, old) == "2:completed"
        assert adapter.event_id?(store, old, "event-2")
        refute adapter.event_id?(store, old, "missing")
        assert adapter.event(store, old, 3) == nil
        assert [%Handle{id: "m"}] = adapter.uncertain(store, @owner, nil, 1)
        assert adapter.prune(store, 11, 10) == 2

        assert %{archived_requests: 0, archive_bytes: 0, tombstones: 2, events: 2} =
                 adapter.stats(store)

        assert adapter.request(store, old) == :pruned
        assert adapter.latest(store, uncertain) == "2:uncertain"
      end)
    end

    test "#{inspect(adapter)} archived indexed transcripts allow a later store update" do
      adapter = unquote(adapter)

      {:ok, store} =
        adapter.open([table: :ex_gip_archive_indexed, compact: false, hot_requests: 1], @owner)

      on_exit(fn -> cleanup(adapter, store) end)
      first = [@peer, @owner, "indexed"]
      second = [@peer, @owner, "second"]
      body = String.duplicate("receipt", 80)

      adapter.transaction(store, fn ->
        for key <- [first, second] do
          :ok = adapter.remember(store, key, body)
          for n <- 1..8, do: add(adapter, store, key, n, "received", 10)
          add(adapter, store, key, 9, "alternative", 11)
        end

        assert adapter.get(store, {:event, first, 3}) == nil
        assert adapter.get(store, {:event_id, first, "event-3"}) == nil
        assert adapter.event(store, first, 3) == "3:received"
        add(adapter, store, first, 10, "completed", 12)
        assert adapter.request(store, first) == body
        assert adapter.latest(store, first) == "10:completed"
        assert adapter.event_id?(store, first, "event-3")
        assert adapter.event(store, first, 9) == "9:alternative"
        assert %{archived_requests: 1, events: 19} = adapter.stats(store)
        assert adapter.prune(store, 11, 2) == 1
        assert adapter.request(store, second) == :pruned
        assert adapter.prune(store, 12, 2) == 1
      end)
    end

    test "#{inspect(adapter)} an oversized history keeps its indexed representation" do
      adapter = unquote(adapter)
      {:ok, store} = adapter.open([table: :ex_gip_archive_large, hot_requests: 1], @owner)
      on_exit(fn -> cleanup(adapter, store) end)
      long = [@peer, @owner, "long"]
      big = [@peer, @owner, "large"]
      last = [@peer, @owner, "last"]

      adapter.transaction(store, fn ->
        :ok = adapter.remember(store, long, "request")
        for n <- 1..32, do: add(adapter, store, long, n, "received", 1)
        add(adapter, store, long, 33, "completed", 1)
        :ok = adapter.remember(store, big, "request")
        event = %{"sequence" => 1, "id" => "id", "status" => "completed"}
        :ok = adapter.append(store, big, event, String.duplicate("x", 270_000), 2)
        :ok = adapter.remember(store, last, "last")
        add(adapter, store, last, 1, "declined", 3)
        assert %{archived_requests: 0} = adapter.stats(store)
        assert byte_size(adapter.latest(store, big)) == 270_000
        assert adapter.event(store, long, 3) == "3:received"
        assert adapter.prune(store, 4, 3) == 3
      end)
    end

    test "#{inspect(adapter)} short histories share a row and spill atomically at the event limit" do
      adapter = unquote(adapter)
      {:ok, store} = adapter.open([table: :ex_gip_small_history, compact: true], @owner)
      on_exit(fn -> cleanup(adapter, store) end)
      key = [@peer, @owner, "inline"]

      adapter.transaction(store, fn ->
        :ok = adapter.remember(store, key, "original")
        for n <- 1..8, do: add(adapter, store, key, n, "received", n)
        assert {:inline, {8, "received", 8}, _, _} = adapter.get(store, {:latest, key, nil})
        assert nil == adapter.get(store, {:event, key, 1})
        assert adapter.event(store, key, 1) == "1:received"
        assert adapter.event(store, key, 8) == "8:received"
        assert adapter.event(store, key, 9) == nil
        assert adapter.event_id?(store, key, "event-1")
        refute adapter.event_id?(store, key, "event-9")
      end)

      assert {:error, :rollback} =
               adapter.transaction(store, fn ->
                 add(adapter, store, key, 9, "completed", 9)
                 assert {9, "completed", 9} = adapter.get(store, {:latest, key, nil})
                 {:error, :rollback}
               end)

      adapter.transaction(store, fn ->
        assert {:inline, _, _, _} = adapter.get(store, {:latest, key, nil})
        assert nil == adapter.get(store, {:event_id, key, "event-1"})
        assert adapter.latest(store, key) == "8:received"
        assert adapter.prune(store, 100, 1) == 0
        add(adapter, store, key, 9, "uncertain", 9)
        assert [%Handle{id: "inline"}] = adapter.uncertain(store, @owner, nil, 1)
        assert adapter.prune(store, 100, 1) == 0
        add(adapter, store, key, 10, "completed", 10)

        for n <- 1..10 do
          assert adapter.event_id?(store, key, "event-#{n}")
          assert adapter.event(store, key, n) != nil
        end

        assert %{events: 10, requests: 1} = adapter.stats(store)
        assert adapter.prune(store, 10, 1) == 1
        assert adapter.request(store, key) == :pruned
        assert %{events: 0, requests: 1, tombstones: 1} = adapter.stats(store)
        refute adapter.event_id?(store, key, "event-1")
      end)
    end

    test "#{inspect(adapter)} large documents and legacy rows stay individually indexed" do
      adapter = unquote(adapter)
      {:ok, store} = adapter.open([table: :ex_gip_large_history, compact: true], @owner)
      on_exit(fn -> cleanup(adapter, store) end)

      adapter.transaction(store, fn ->
        for source <- ["large", "legacy", "switched"] do
          key = [@peer, @owner, source]
          :ok = adapter.remember(store, key, "original")
          add(adapter, %{store | compact: source != "legacy"}, key, 1, "received", 1)
          raw = if source == "large", do: String.duplicate("a", 8192), else: "small"
          event = %{"id" => "id-2", "sequence" => 2, "status" => "completed"}
          target = %{store | compact: source != "switched"}
          assert adapter.latest(target, key) == "1:received"
          :ok = adapter.append(target, key, event, raw, 2)
          assert {2, "completed", 2} = adapter.get(target, {:latest, key, nil})
          assert adapter.event_id?(target, key, "event-1")
          assert adapter.event_id?(target, key, "id-2")
          assert adapter.event(target, key, 1) == "1:received"
          assert adapter.event(target, key, 2) == raw
        end
      end)
    end

    test "#{inspect(adapter)} maintains ordered indexes and prunes terminal transcripts and orphan reviews" do
      adapter = unquote(adapter)
      {:ok, store} = adapter.open([table: :ex_gip_test_retention], @owner)
      on_exit(fn -> cleanup(adapter, store) end)

      adapter.transaction(store, fn ->
        first = [@peer, @owner, "a"]
        second = [@peer, @owner, "b"]
        uncertain = [@peer, @owner, "c"]
        later = [@third, @owner, "d"]
        outbound = [@owner, @third, "out"]
        assert adapter.resources(store) == "{}"
        assert adapter.pending(store, @owner, nil, 2) == []
        assert adapter.latest(store, first) == nil
        assert adapter.event(store, first, 1) == nil
        assert adapter.relation(store, "rel") == nil
        assert adapter.review(store, "absent") == nil
        assert adapter.request_count(store) == 0

        for key <- [later, second, first, outbound, uncertain] do
          assert :ok = adapter.remember(store, key, List.last(key))
          add(adapter, store, key, 1, "received", 10)
        end

        cursor = %Handle{peer: @peer, id: "a"}

        assert adapter.pending(store, @owner, nil, 1) == [cursor]

        assert adapter.pending(store, @owner, cursor, 10) == [
                 %Handle{peer: @peer, id: "b"},
                 %Handle{peer: @peer, id: "c"},
                 %Handle{peer: @third, id: "d"}
               ]

        assert adapter.latest(store, first) == "1:received"
        assert adapter.event_id?(store, first, "event-1")
        refute adapter.event_id?(store, first, "missing")
        assert :ok = adapter.put_relation(store, "rel", "relationship")
        assert adapter.relation(store, "rel") == "relationship"
        assert :ok = adapter.put_resources(store, ~s({"persistent":"resource"}))

        digest = Wire.digest("a")
        assert :ok = adapter.put_review(store, digest, "verified", 100)
        assert :ok = adapter.put_review(store, digest, "updated", 100)
        assert :ok = adapter.put_review(store, digest, "new deadline", 200)
        assert adapter.review(store, digest) == "new deadline"
        assert :ok = adapter.put_review(store, "old-orphan", "old", 4)
        assert :ok = adapter.put_review(store, "new-orphan", "new", 5)

        add(adapter, store, first, 2, "admitted", 11)
        add(adapter, store, first, 3, "completed", 20)
        add(adapter, store, second, 2, "failed", 20)
        add(adapter, store, uncertain, 2, "uncertain", 19)
        assert [%Handle{peer: @peer, id: "c"}] = adapter.uncertain(store, @owner, nil, 1)
        add(adapter, store, later, 2, "declined", 30)
        add(adapter, store, outbound, 2, "alternative", 40)
        add(adapter, store, outbound, 3.0, "completed", 50)
        assert adapter.event(store, outbound, 3) == "3.0:completed"
        assert adapter.event(store, outbound, 3.0) == "3.0:completed"

        assert adapter.prune(store, 19, 1) == 0
        assert adapter.review(store, "old-orphan") == nil
        assert adapter.review(store, "new-orphan") == "new"
        assert adapter.prune(store, 20, 1) == 1
        assert adapter.review(store, "new-orphan") == nil
        assert adapter.review(store, digest) == nil
        assert adapter.request(store, first) == :pruned
        assert adapter.request(store, second) == "b"
        assert adapter.event(store, first, 1) == nil
        assert adapter.latest(store, first) == nil
        refute adapter.event_id?(store, first, "event-1")
        assert adapter.prune(store, 45, 4) == 2
        assert adapter.request(store, outbound) == "out"
        assert adapter.prune(store, 50, 4) == 1
        assert adapter.request(store, uncertain) == "c"
        assert adapter.latest(store, uncertain) == "2:uncertain"
        assert adapter.request_count(store) == 5
        assert adapter.resources(store) == ~s({"persistent":"resource"})
        assert adapter.relation(store, "rel") == "relationship"

        assert %{requests: 5, tombstones: 4, events: 2, reviews: 0, memory_bytes: bytes} =
                 adapter.stats(store)

        assert bytes > 0
      end)
    end

    test "#{inspect(adapter)} tombstones do not retain the old packet through a sub-binary" do
      adapter = unquote(adapter)
      {:ok, store} = adapter.open([table: :ex_gip_test_packet_memory], @owner)
      on_exit(fn -> cleanup(adapter, store) end)

      raw = :crypto.strong_rand_bytes(1_000_000)
      id = binary_part(raw, 2048, 96)
      event_id = binary_part(raw, 4096, 96)
      assert :binary.referenced_byte_size(id) == byte_size(raw)
      key = [@peer, @owner, id]

      adapter.transaction(store, fn ->
        assert :ok = adapter.remember(store, key, raw)
        event = %{"id" => event_id, "status" => "completed", "sequence" => 1}
        assert :ok = adapter.append(store, key, event, "result", 10)
        assert :binary.referenced_byte_size(stored_id(adapter, store, :event_id)) == 96
        assert :binary.referenced_byte_size(stored_id(adapter, store, :request)) == 96

        assert adapter.prune(store, 10, 1) == 1
        assert adapter.request(store, key) == :pruned
        refute adapter.event_id?(store, key, event_id)
        assert :binary.referenced_byte_size(stored_id(adapter, store, :request)) == 96
      end)
    end

    test "#{inspect(adapter)} rolls back writes on errors and exceptions" do
      adapter = unquote(adapter)
      {:ok, store} = adapter.open([table: :ex_gip_test_rollback], @owner)
      on_exit(fn -> cleanup(adapter, store) end)
      key = [@peer, @owner, "undo"]

      assert :ok = adapter.transaction(store, fn -> adapter.put_resources(store, "before") end)

      assert {:error, :rollback} =
               adapter.transaction(store, fn ->
                 :ok = adapter.remember(store, key, "new")
                 add(adapter, store, key, 1, "received", 1)
                 :ok = adapter.put_resources(store, "after")
                 {:error, :rollback}
               end)

      assert_raise RuntimeError, "rollback raised", fn ->
        adapter.transaction(store, fn ->
          :ok = adapter.remember(store, key, "new")
          add(adapter, store, key, 1, "received", 1)
          :ok = adapter.put_resources(store, "after")
          raise "rollback raised"
        end)
      end

      assert :thrown ==
               catch_throw(
                 adapter.transaction(store, fn ->
                   :ok = adapter.put_resources(store, "after")
                   throw(:thrown)
                 end)
               )

      adapter.transaction(store, fn ->
        assert adapter.request(store, key) == nil
        assert adapter.event(store, key, 1) == nil
        assert adapter.pending(store, @owner, nil, 1) == []
        assert adapter.resources(store) == "before"
        assert adapter.request_count(store) == 0
      end)
    end
  end

  test "ETS belongs exclusively to its gateway process and the journal can be closed directly" do
    {:ok, store} = ETS.open([], @owner)
    key = [@peer, @owner, "private"]

    assert :ok = ETS.remember(store, key, "body")
    assert ETS.request(store, key) == "body"

    task =
      Task.async(fn ->
        assert_raise ArgumentError, fn -> ETS.request(store, key) end
      end)

    assert %ArgumentError{} = Task.await(task)
    assert :ok = ETS.close(store)
    assert :ets.info(store.location) == :undefined
  end

  test "nested ETS writes preserve the outer rollback point and release intermediate bodies" do
    {:ok, store} = ETS.open([], @owner)
    key = [@peer, @owner, "nested"]
    :ok = ETS.put_resources(store, "initial")

    assert {:error, :rollback} =
             ETS.transaction(store, fn ->
               Enum.each(1..20, fn i ->
                 :ok = ETS.put_resources(store, :binary.copy(<<i>>, 128_001))
               end)

               :erlang.garbage_collect(self())
               {:binary, binaries} = Process.info(self(), :binary)
               assert Enum.count(binaries, &match?({_, 128_001, _}, &1)) <= 1

               current = ETS.resources(store)

               assert {:error, :rollback} =
                        ETS.transaction(store, fn ->
                          :ok = ETS.put_resources(store, "discard")
                          {:error, :rollback}
                        end)

               assert ETS.resources(store) == current

               :ok =
                 ETS.transaction(store, fn ->
                   :ok = ETS.put_resources(store, "keep until outer rollback")
                   :ok = ETS.remember(store, key, "new")
                 end)

               assert ETS.request(store, key) == "new"
               {:error, :rollback}
             end)

    assert ETS.resources(store) == "initial"
    assert ETS.request(store, key) == nil
    assert ETS.request_count(store) == 0
    assert :ok = ETS.transaction(store, fn -> ETS.put_resources(store, "fresh") end)
    assert ETS.resources(store) == "fresh"
  end

  test "Mnesia isolates namespaces and serializes operations by the domain key" do
    {:ok, a} = Mnesia.open([table: :ex_gip_test_isolation], @owner)
    {:ok, b} = Mnesia.open([table: :ex_gip_test_isolation], @third)
    on_exit(fn -> cleanup(Mnesia, a) end)

    assert {:error, :invalid_mnesia_options} = Mnesia.open([storage: :unsupported], @owner)

    assert {:error, {:mnesia_table, _}} =
             Mnesia.open([table: :ex_gip_test_disc_while_ram, storage: :disc_copies], @owner)

    assert {:atomic, :ok} =
             :mnesia.create_table(:ex_gip_test_bad_schema, attributes: [:key, :value])

    on_exit(fn -> :mnesia.delete_table(:ex_gip_test_bad_schema) end)

    assert {:error, :incompatible_mnesia_table} =
             Mnesia.open([table: :ex_gip_test_bad_schema], @owner)

    work = fn i ->
      Mnesia.transaction(a, fn ->
        :ok = Mnesia.remember(a, [@peer, @owner, Integer.to_string(i)], "body")
      end)
    end

    assert Enum.to_list(Task.async_stream(1..20, work, max_concurrency: 8)) ==
             List.duplicate({:ok, :ok}, 20)

    assert :ok = Mnesia.close(a)
    {:ok, reopened} = Mnesia.open([table: :ex_gip_test_isolation, compact: true], @owner)
    refute :ets.info(reopened.location, :compressed)
    assert Mnesia.transaction(reopened, fn -> Mnesia.request_count(reopened) end) == 20
    assert Mnesia.transaction(b, fn -> Mnesia.request(b, [@peer, @owner, "1"]) end) == nil
    assert Mnesia.transaction(b, fn -> Mnesia.pending(b, @third, nil, 10) end) == []
  end

  test "Mnesia aborts an operation when its table or transaction becomes unavailable" do
    {:ok, store} = Mnesia.open([table: :ex_gip_test_abort], @owner)
    on_exit(fn -> cleanup(Mnesia, store) end)

    assert {:mnesia_transaction_failed, :cancelled} =
             catch_exit(
               Mnesia.transaction(store, fn ->
                 :ok = Mnesia.put_resources(store, "pending")
                 :mnesia.abort(:cancelled)
               end)
             )

    assert Mnesia.transaction(store, fn -> Mnesia.resources(store) end) == "{}"
    assert {:atomic, :ok} = :mnesia.delete_table(store.location)

    assert {:mnesia_transaction_failed, {:no_exists, _table}} =
             catch_exit(Mnesia.transaction(store, fn -> :ok end))
  end

  @tag tmp_dir: System.pid()
  test "Mnesia disk journal retains resources and replay tombstones across BEAM restarts", %{
    tmp_dir: dir
  } do
    key = [@peer, @owner, "durable"]
    app_ebin = Application.app_dir(:ex_gip, "ebin")

    prelude = """
    alias ExGIP.Store.Mnesia
    Application.put_env(:mnesia, :dir, #{inspect(String.to_charlist(dir))})
    key = #{inspect(key)}
    """

    write = """
    :ok = :mnesia.create_schema([node()])
    {:ok, store} = Mnesia.open([storage: :disc_copies, compact: true, hot_requests: 1], #{inspect(@owner)})
    true = :ets.info(store.location, :compressed)
    Mnesia.transaction(store, fn ->
      :ok = Mnesia.remember(store, key, "record")
      :ok = Mnesia.put_resources(store, "resource")
      :ok = Mnesia.append(store, key, %{"id" => "event", "status" => "completed", "sequence" => 1}, "outcome", 40)
      1 = Mnesia.prune(store, 40, 100)
      live = List.replace_at(key, 2, "live")
      :ok = Mnesia.remember(store, live, "another")
      :ok = Mnesia.append(store, live, %{"id" => "next", "status" => "uncertain", "sequence" => 1}, "hold", 41)
      for id <- ["archive", "current"] do
        ref = List.replace_at(key, 2, id)
        :ok = Mnesia.remember(store, ref, String.duplicate("payload", 100))
        :ok = Mnesia.append(store, ref, %{"id" => id, "status" => "completed", "sequence" => 1}, "proof", 42)
      end
    end)
    :stopped = :mnesia.stop()
    """

    assert {_output, 0} =
             System.cmd("elixir", ["-pa", app_ebin, "-e", prelude <> write],
               env: [{"ERL_FLAGS", "+S 2:2"}]
             )

    read = """
    {:ok, store} = Mnesia.open([storage: :disc_copies], #{inspect(@owner)})
    true = :ets.info(store.location, :compressed)
    Mnesia.transaction(store, fn ->
      :pruned = Mnesia.request(store, key)
      "resource" = Mnesia.resources(store)
      nil = Mnesia.latest(store, key)
      live = List.replace_at(key, 2, "live")
      "hold" = Mnesia.latest(store, live)
      "hold" = Mnesia.event(store, live, 1)
      true = Mnesia.event_id?(store, live, "next")
      3 = Mnesia.live_request_count(store)
      ref = List.replace_at(key, 2, "archive")
      "proof" = Mnesia.event(store, ref, 1)
      true = Mnesia.request(store, ref) == String.duplicate("payload", 100)
      %{requests: 4, tombstones: 1, events: 3, archived_requests: 1, disk_bytes: bytes} = Mnesia.stats(store)
      2 = Mnesia.prune(store, 42, 3)
      :pruned = Mnesia.request(store, ref)
      true = bytes > 0
    end)
    :stopped = :mnesia.stop()
    """

    assert {_output, 0} =
             System.cmd("elixir", ["-pa", app_ebin, "-e", prelude <> read],
               env: [{"ERL_FLAGS", "+S 2:2"}]
             )
  end

  defp stored_id(ETS, store, :event_id) do
    [{_, {:inline, _, _, [{_, id}]}}] =
      :ets.match_object(store.location, {{:latest, [@peer, @owner, :_], nil}, :_})

    id
  end

  defp stored_id(ETS, store, :request) do
    [{{:request, [@peer, @owner, id], nil}, _value}] =
      :ets.match_object(store.location, {{:request, [@peer, @owner, :_], nil}, :_})

    id
  end

  defp stored_id(Mnesia, store, tag) do
    [{_, {@owner, {^tag, [@peer, @owner, id], field}}, _value}] =
      :mnesia.match_object({store.location, {@owner, {tag, [@peer, @owner, :_], :_}}, :_})

    if tag == :event_id, do: field, else: id
  end

  defp add(adapter, store, key, sequence, status, time) do
    event = %{"id" => "event-#{sequence}", "status" => status, "sequence" => sequence}
    assert :ok = adapter.append(store, key, event, "#{sequence}:#{status}", time)
  end

  defp cleanup(ETS, _store), do: :ok
  defp cleanup(Mnesia, store), do: :mnesia.delete_table(store.location)
end
