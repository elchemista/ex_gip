defmodule ExGIP.OTPStoreTest do
  use ExUnit.Case, async: false

  alias ExGIP.{Handle, Wire}
  alias ExGIP.Store.{ETS, Mnesia}

  @owner "https://beta.example"
  @peer "https://alpha.example"
  @third "https://gamma.example"

  for adapter <- [ETS, Mnesia] do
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
    {:ok, reopened} = Mnesia.open([table: :ex_gip_test_isolation], @owner)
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
    #{if File.exists?(Path.join(dir, "schema.DAT")), do: "", else: ":ok = :mnesia.create_schema([node()])"}
    {:ok, store} = Mnesia.open([storage: :disc_copies], #{inspect(@owner)})
    key = #{inspect(key)}
    """

    write = """
    Mnesia.transaction(store, fn ->
      :ok = Mnesia.remember(store, key, "record")
      :ok = Mnesia.put_resources(store, "resource")
      :ok = Mnesia.append(store, key, %{"id" => "event", "status" => "completed", "sequence" => 1}, "outcome", 40)
      1 = Mnesia.prune(store, 40, 100)
    end)
    :stopped = :mnesia.stop()
    """

    assert {_output, 0} =
             System.cmd("elixir", ["-pa", app_ebin, "-e", prelude <> write],
               env: [{"ERL_FLAGS", "+S 2:2"}]
             )

    read = """
    Mnesia.transaction(store, fn ->
      :pruned = Mnesia.request(store, key)
      "resource" = Mnesia.resources(store)
      nil = Mnesia.latest(store, key)
      %{requests: 1, tombstones: 1, events: 0, disk_bytes: bytes} = Mnesia.stats(store)
      true = bytes > 0
    end)
    :stopped = :mnesia.stop()
    """

    # Disk schema already exists on the second BEAM startup.
    restart = String.replace(prelude, ":ok = :mnesia.create_schema([node()])", "")

    assert {_output, 0} =
             System.cmd("elixir", ["-pa", app_ebin, "-e", restart <> read],
               env: [{"ERL_FLAGS", "+S 2:2"}]
             )
  end

  defp stored_id(ETS, store, tag) do
    [{{^tag, [@peer, @owner, id], field}, _value}] =
      :ets.match_object(store.location, {{tag, [@peer, @owner, :_], :_}, :_})

    if tag == :event_id, do: field, else: id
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
