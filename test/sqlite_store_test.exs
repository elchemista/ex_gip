defmodule ExGIP.SQLiteStoreTest do
  use ExUnit.Case, async: true

  alias ExGIP.{Handle, Wire}
  alias ExGIP.Store.SQLite
  alias Exqlite.Sqlite3, as: DB

  @owner "https://beta.example"
  @peer "https://alpha.example"
  @moduletag tmp_dir: System.pid()

  test "opens new stores, rejects invalid options and refuses foreign journal ownership", %{
    tmp_dir: dir
  } do
    assert {:error, :invalid_sqlite_options} = SQLite.open([], @owner)
    assert {:error, :invalid_sqlite_options} = SQLite.open([database: "", cache_kib: 256], @owner)

    assert {:error, :invalid_sqlite_options} =
             SQLite.open([database: ":memory:", cache_kib: :bad], @owner)

    assert {:error, _} =
             SQLite.open([database: Path.join([dir, "missing", "journal.sqlite3"])], @owner)

    path = Path.join(dir, "journal.sqlite3")
    invalid = Path.join(dir, "invalid.sqlite3")
    File.write!(invalid, "not a database")
    assert {:error, {:sqlite_initialisation_failed, _}} = SQLite.open([database: invalid], @owner)

    assert {:ok, db} = SQLite.open([database: path, cache_kib: 256], @owner)

    assert %{
             requests: 0,
             tombstones: 0,
             events: 0,
             reviews: 0,
             memory_bytes: nil,
             disk_bytes: bytes
           } =
             SQLite.transaction(db, fn -> SQLite.stats(db) end)

    assert bytes > 0
    assert :ok = SQLite.close(db)
    assert {:error, {:database_owner_mismatch, @owner}} = SQLite.open([database: path], @peer)

    assert {:ok, reopened} = SQLite.open([database: path], @owner)
    assert :ok = SQLite.close(reopened)
  end

  test "folded event history survives rollback, reopen, corrections and retirement", %{
    tmp_dir: dir
  } do
    file = Path.join(dir, "history.sqlite3")

    assert {:error, :invalid_sqlite_options} =
             SQLite.open([database: file, hot_requests: 0], @owner)

    {:ok, db} = SQLite.open([database: file, hot_requests: 1], @owner)
    old = [@peer, @owner, "z"]
    new = [@peer, @owner, "a"]

    finish = fn ->
      SQLite.remember(db, new, "new")
      append(db, new, 1, "declined", 10)
    end

    SQLite.transaction(db, fn ->
      SQLite.remember(db, old, "body")
      append(db, old, 1, "received")
      append(db, old, 2, "admitted")
      append(db, old, 3, "completed", 10)
    end)

    original = SQLite.event(db, old, 2)
    latest = SQLite.latest(db, old)

    assert {:error, :rollback} =
             SQLite.transaction(db, fn ->
               finish.()
               assert %{archived_requests: 1, events: 4} = SQLite.stats(db)
               {:error, :rollback}
             end)

    assert %{archived_requests: 0, events: 3} = SQLite.stats(db)
    :ok = SQLite.transaction(db, finish)
    :ok = SQLite.close(db)
    {:ok, db} = SQLite.open([database: file], @owner)
    assert %{archived_requests: 1, events: 4, archive_bytes: bytes} = SQLite.stats(db)
    assert bytes > 0
    assert SQLite.latest(db, old) == latest
    assert SQLite.request(db, old) == "body"
    assert SQLite.event(db, old, 2) == original
    assert SQLite.event(db, old, 4) == nil
    assert SQLite.event(db, old, 0) == nil
    assert SQLite.event_id?(db, old, "event-2")
    refute SQLite.event_id?(db, old, "invalid")

    SQLite.transaction(db, fn ->
      :ok = append(db, old, 4, "failed", 12)
      assert %{archived_requests: 0, events: 5} = SQLite.stats(db)
      assert SQLite.event(db, old, 2) == original
      assert SQLite.prune(db, 12, 10) == 2
      assert SQLite.request(db, old) == :pruned
    end)

    :ok = SQLite.close(db)
  end

  test "a short terminal result and an open request stay readable during rotation" do
    {:ok, db} = SQLite.open([database: ":memory:", hot_requests: 1], @owner)

    SQLite.transaction(db, fn ->
      for id <- ["closed", "new", "pending"] do
        key = [@peer, @owner, id]
        SQLite.remember(db, key, id)
        append(db, key, 1, if(id == "pending", do: "uncertain", else: "failed"), 10)
      end

      assert %{archived_requests: 0, events: 3} = SQLite.stats(db)
      assert 2 == SQLite.prune(db, 10, 4)
      assert is_binary(SQLite.latest(db, [@peer, @owner, "pending"]))
    end)

    SQLite.close(db)
  end

  test "an installation without the optional SQLite driver explains how to enable it" do
    ebin = Application.app_dir(:ex_gip, "ebin")

    print_open_result =
      ~s|IO.inspect(ExGIP.Store.SQLite.open([database: ":memory:"], "https://beta.example"))|

    {output, 0} =
      System.cmd(System.find_executable("elixir"), ["-pa", ebin, "-e", print_open_result],
        stderr_to_stdout: true,
        env: [{"ERL_FLAGS", "+S 2:2 +SDio 1 +SDcpu 1"}]
      )

    assert output =~ ":missing_sqlite_driver"
    assert output =~ "Add :exqlite"
  end

  test "commits ordered writes, rolls back failures, and maintains a constant-time key count" do
    {:ok, db} = SQLite.open([database: ":memory:"], @owner)
    key = [@peer, @owner, "r"]
    raw = ~s({"test":"request"})

    assert {:error, :declined} =
             SQLite.transaction(db, fn ->
               assert SQLite.resources(db) == "{}"
               assert SQLite.request(db, key) == nil
               assert SQLite.request_count(db) == 0
               :ok = SQLite.put_resources(db, ~s({"internal":"changed"}))
               :ok = SQLite.remember(db, key, raw)
               assert SQLite.request_count(db) == 1
               assert SQLite.request(db, key) == raw
               append(db, key, 1, "received")
               assert SQLite.event_id?(db, key, "event-1")
               {:error, :declined}
             end)

    assert_raise RuntimeError, "forced rollback", fn ->
      SQLite.transaction(db, fn ->
        :ok = SQLite.put_relation(db, "partner", ~s({"kind":"fixture"}))
        raise "forced rollback"
      end)
    end

    SQLite.transaction(db, fn ->
      assert SQLite.resources(db) == "{}"
      assert SQLite.request(db, key) == nil
      assert SQLite.relation(db, "partner") == nil
      assert SQLite.latest(db, key) == nil
      assert SQLite.event(db, key, 1) == nil
      refute SQLite.event_id?(db, key, "event-1")
      assert SQLite.stats(db).disk_bytes == nil

      :ok = SQLite.put_relation(db, "partner", ~s({"kind":"kept"}))
      :ok = SQLite.put_resources(db, ~s({"internal":"kept"}))
      :ok = SQLite.put_review(db, Wire.digest(raw), "{}", 20)
      :ok = SQLite.remember(db, key, raw)
      append(db, key, 1, "received")
    end)

    SQLite.transaction(db, fn ->
      assert SQLite.latest(db, key) == SQLite.event(db, key, 1)
      assert SQLite.request_count(db) == 1
      assert SQLite.relation(db, "partner") == ~s({"kind":"kept"})
      assert SQLite.review(db, Wire.digest(raw)) == "{}"
      assert SQLite.resources(db) == ~s({"internal":"kept"})
    end)

    assert :ok = SQLite.close(db)
  end

  test "paginates open inbox work and compacts eligible history in bounded transactions" do
    {:ok, db} = SQLite.open([database: ":memory:"], @owner)
    a = [@peer, @owner, "a"]
    b = [@peer, @owner, "b"]
    c = [@peer, @owner, "c"]
    outbound = [@owner, @peer, "outbound"]
    uncertainty = [@peer, @owner, "uncertain"]
    completed = [@peer, @owner, "complete"]

    SQLite.transaction(db, fn ->
      for [_, _, id] = key <- [b, a, completed, c, outbound, uncertainty] do
        raw = JSON.encode!(%{"id" => id})
        :ok = SQLite.remember(db, key, raw)
        :ok = SQLite.put_review(db, Wire.digest(raw), "{}", 100)
        append(db, key, 1, "received")
      end

      append(db, c, 2, "declined", 13)
      append(db, completed, 2, "completed", 15)
      append(db, uncertainty, 2, "uncertain", 10)
      append(db, a, 2, "awaiting_approval", 15)
      :ok = SQLite.put_review(db, "orphan-a", "{}", 10)
      :ok = SQLite.put_review(db, "orphan-b", "{}", 11)
    end)

    SQLite.transaction(db, fn ->
      assert [%Handle{peer: @peer, id: "a"} = first] = SQLite.pending(db, @owner, nil, 1)
      assert [%Handle{peer: @peer, id: "b"}] = SQLite.pending(db, @owner, first, 3)
      assert SQLite.pending(db, @peer, nil, 5) == [%Handle{peer: @owner, id: "outbound"}]

      assert SQLite.prune(db, 12, 1) == 0
      assert SQLite.review(db, "orphan-a") == nil
      assert SQLite.review(db, "orphan-b") == "{}"
      assert SQLite.prune(db, 15, 1) == 1
      assert :pruned = SQLite.request(db, c)
      assert nil == SQLite.event(db, c, 1)
      assert nil == SQLite.latest(db, c)
      refute SQLite.event_id?(db, c, "event-1")
      assert nil == SQLite.review(db, Wire.digest(JSON.encode!(%{"id" => "c"})))
      assert nil == SQLite.review(db, "orphan-b")
      assert SQLite.prune(db, 15, 1) == 1
      assert SQLite.prune(db, 15, 1) == 0
      assert :pruned = SQLite.request(db, completed)
      assert is_binary(SQLite.latest(db, uncertainty))
      assert %{requests: 6, tombstones: 2, reviews: 4, events: 6} = SQLite.stats(db)
    end)

    assert :ok = SQLite.close(db)
  end

  test "migrates original journals once and preserves retained identity after reopen", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "legacy.sqlite3")
    create_legacy_journal(path)

    options = [database: path, clock: fn -> DateTime.from_unix!(100) end]
    assert {:ok, db} = SQLite.open(options, @owner)
    assert :ok = SQLite.close(db)

    later = Keyword.put(options, :clock, fn -> DateTime.from_unix!(1_000) end)
    assert {:ok, db} = SQLite.open(later, @owner)

    SQLite.transaction(db, fn ->
      key = [@peer, @owner, "legacy"]
      assert SQLite.resources(db) == ~s({"existing":true})
      assert SQLite.request(db, key) == ~s({"existing":"request"})
      assert SQLite.review(db, Wire.digest(SQLite.request(db, key))) == "{}"
      assert [%Handle{peer: @peer, id: "open"}] = SQLite.pending(db, @owner, nil, 10)
      assert SQLite.live_request_count(db) == 2
      assert SQLite.prune(db, 99, 5) == 0
      assert SQLite.prune(db, 100, 5) == 1
      assert :pruned = SQLite.request(db, key)
      assert nil == SQLite.review(db, Wire.digest(~s({"existing":"request"})))
      assert SQLite.request_count(db) == 2
      assert SQLite.live_request_count(db) == 1
    end)

    # Simulate the previous schema with an already retired request.
    :ok = DB.execute(db, "DROP TRIGGER store_count_retired; DROP TABLE store_tombstone_count;")
    assert :ok = SQLite.close(db)
    assert {:ok, reopened} = SQLite.open(later, @owner)
    assert SQLite.live_request_count(reopened) == 1
    assert %{requests: 2, tombstones: 1} = SQLite.stats(reopened)

    assert :pruned =
             SQLite.transaction(reopened, fn ->
               SQLite.request(reopened, [@peer, @owner, "legacy"])
             end)

    assert :ok = SQLite.close(reopened)
  end

  test "compaction recovers allocated SQLite pages across bounded passes", %{tmp_dir: dir} do
    path = Path.join(dir, "compact.sqlite3")
    {:ok, db} = SQLite.open([database: path], @owner)

    key = [@peer, @owner, "large"]
    raw = JSON.encode!(%{"payload" => String.duplicate("x", 350_000)})

    SQLite.transaction(db, fn ->
      :ok = SQLite.remember(db, key, raw)
      append(db, key, 1, "completed", 42)
    end)

    before_bytes = SQLite.transaction(db, fn -> SQLite.stats(db).disk_bytes end)
    assert before_bytes > 350_000

    assert {:error, :rollback} =
             SQLite.transaction(db, fn ->
               assert SQLite.prune(db, 42, 1) == 1
               {:error, :rollback}
             end)

    assert ^raw = SQLite.transaction(db, fn -> SQLite.request(db, key) end)
    assert 1 = SQLite.transaction(db, fn -> SQLite.prune(db, 42, 1) end)
    assert 0 = SQLite.transaction(db, fn -> SQLite.prune(db, 42, 1) end)
    after_bytes = SQLite.transaction(db, fn -> SQLite.stats(db).disk_bytes end)

    assert after_bytes < div(before_bytes, 2)
    assert :ok = SQLite.close(db)
  end

  test "separate SQLite connections serialize request identity bindings", %{tmp_dir: dir} do
    path = Path.join(dir, "share.sqlite3")
    options = [database: path]
    {:ok, first} = SQLite.open(options, @owner)
    {:ok, second} = SQLite.open(options, @owner)
    key = [@peer, @owner, "one"]

    results =
      [first, second]
      |> Task.async_stream(fn db ->
        SQLite.transaction(db, fn ->
          case SQLite.request(db, key) do
            nil ->
              :ok = SQLite.remember(db, key, "{}")
              :added

            "{}" ->
              :duplicate
          end
        end)
      end)
      |> Enum.sort()

    assert results == [ok: :added, ok: :duplicate]
    assert 1 = SQLite.transaction(first, fn -> SQLite.request_count(first) end)
    assert :ok = SQLite.close(first)
    assert :ok = SQLite.close(second)
  end

  defp append(db, key, seq, state, time \\ 0) do
    event = %{"id" => "event-#{seq}", "sequence" => seq, "status" => state}
    SQLite.append(db, key, event, JSON.encode!(event), time)
  end

  defp create_legacy_journal(path) do
    {:ok, db} = DB.open(path)

    :ok =
      DB.execute(db, """
      CREATE TABLE domain (singleton INTEGER PRIMARY KEY CHECK(singleton=1), id TEXT NOT NULL);
      CREATE TABLE requests (sender TEXT, recipient TEXT, id TEXT, body TEXT NOT NULL,
        PRIMARY KEY(sender,recipient,id));
      CREATE TABLE events (sender TEXT, recipient TEXT, request_id TEXT, seq INTEGER, body TEXT NOT NULL,
        PRIMARY KEY(sender,recipient,request_id,seq));
      CREATE TABLE resources (singleton INTEGER PRIMARY KEY, body TEXT NOT NULL);
      CREATE TABLE reviews (digest TEXT PRIMARY KEY, body TEXT NOT NULL);
      INSERT INTO domain VALUES (1,'#{@owner}');
      INSERT INTO resources VALUES (1,'{"existing":true}');
      INSERT INTO requests VALUES ('#{@peer}','#{@owner}','legacy','{"existing":"request"}');
      INSERT INTO requests VALUES ('#{@peer}','#{@owner}','open','{"existing":"open"}');
      INSERT INTO reviews VALUES ('#{Wire.digest(~s({"existing":"request"}))}','{}');
      INSERT INTO events VALUES ('#{@peer}','#{@owner}','legacy',1,'{"id":"r","status":"received"}');
      INSERT INTO events VALUES ('#{@peer}','#{@owner}','legacy',2,'{"id":"d","status":"completed"}');
      INSERT INTO events VALUES ('#{@peer}','#{@owner}','open',1,'{"id":"r","status":"received"}');
      """)

    :ok = DB.close(db)
  end
end
