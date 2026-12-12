defmodule ExGIP.Store.SQLite do
  @moduledoc """
  Transactional file-backed storage using SQLite. Include the optional `:exqlite`
  dependency and set `:database` to an existing file or a path for a new file.
  The adapter opens an original ExGIP journal in place and adds its pending and
  retention indexes in one transaction.

  New files use incremental vacuum to reclaim freed pages in bounded batches.
  Original files reuse freed pages within the current file size. The adapter
  uses full synchronous durability and caps the connection cache at 1 MiB by
  default. Override its cache target with `:cache_kib`.
  """

  @behaviour ExGIP.Store
  @compile {:no_warn_undefined, Exqlite.Sqlite3}

  alias ExGIP.{Handle, Wire}
  alias ExGIP.Store.Archive
  alias Exqlite.Sqlite3, as: DB

  @type connection :: DB.db()
  @type key :: [String.t()]
  @terminal ~w(alternative declined expired completed failed)
  @open_list "'received','needs_information','awaiting_approval','admitted'"
  @terminal_list Enum.map_join(@terminal, ",", &"'#{&1}'")

  @doc "Opens a journal owned by the given domain and migrates an original journal if needed."
  @impl true
  @spec open(keyword(), ExGIP.identity()) :: {:ok, connection()} | {:error, term()}
  def open(options, owner) do
    path = Keyword.get(options, :database)
    cache_kib = Keyword.get(options, :cache_kib, 1024)
    hot = Keyword.get(options, :hot_requests, :infinity)

    with true <- is_binary(path) and byte_size(path) > 0,
         true <- hot == :infinity or (is_integer(hot) and hot > 0),
         true <- is_integer(cache_kib) and cache_kib > 0,
         :ok <- load_driver(),
         {:ok, db} <- DB.open(path) do
      initialise_connection(db, owner, cache_kib, options)
    else
      false -> {:error, :invalid_sqlite_options}
      {:error, _} = error -> error
    end
  end

  @doc "Closes the SQLite connection."
  @impl true
  @spec close(connection()) :: :ok | {:error, term()}
  def close(db), do: DB.close(db)

  @doc "Runs an operation atomically, rolling back an error return or exception."
  @impl true
  @spec transaction(connection(), (-> result)) :: result when result: var
  def transaction(db, function) do
    :ok = DB.execute(db, "BEGIN IMMEDIATE")

    try do
      result = function.()
      sql = if match?({:error, _}, result), do: "ROLLBACK", else: "COMMIT"
      :ok = DB.execute(db, sql)
      result
    catch
      kind, reason ->
        _ = DB.execute(db, "ROLLBACK")
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  @doc "Returns the archived request bytes or a compact marker for a retired identity."
  @impl true
  @spec request(connection(), key()) :: binary() | :pruned | nil
  def request(db, key) do
    case query(
           db,
           """
           SELECT body FROM requests WHERE sender=?1 AND recipient=?2 AND id=?3
           UNION ALL
           SELECT NULL FROM store_tombstones WHERE sender=?1 AND recipient=?2 AND request_id=?3
           LIMIT 1
           """,
           key
         ) do
      [[nil]] -> :pruned
      [[body]] -> body
      [] -> nil
    end
  end

  @doc "Records the request bytes for a previously unused interaction key."
  @impl true
  @spec remember(connection(), key(), binary()) :: :ok
  def remember(db, key, raw), do: write(db, "INSERT INTO requests VALUES (?,?,?,?)", key ++ [raw])

  @doc "Reads an original signed event body by sequence."
  @impl true
  @spec event(connection(), key(), pos_integer()) :: binary() | nil
  def event(db, key, seq) do
    one(
      db,
      "SELECT body FROM events WHERE sender=? AND recipient=? AND request_id=? AND seq=?",
      key ++ [seq]
    ) || archived_event(db, key, trunc(seq))
  end

  defp archived_event(db, key, seq) when seq > 0 do
    case Enum.at(archived_events(db, key), seq - 1) do
      nil -> nil
      {raw, _} -> raw
    end
  end

  defp archived_event(_, _, _), do: nil

  @doc "Checks if an event ID already belongs to this interaction."
  @impl true
  @spec event_id?(connection(), key(), String.t()) :: boolean()
  def event_id?(db, key, id) do
    one(
      db,
      "SELECT 1 FROM events WHERE sender=? AND recipient=? AND request_id=? AND json_extract(body,'$.id')=?",
      key ++ [id]
    ) == 1 or List.keymember?(archived_events(db, key), id, 1)
  end

  @doc "Reads the latest observation from the interaction journal."
  @impl true
  @spec latest(connection(), key()) :: binary() | nil
  def latest(db, key),
    do:
      one(
        db,
        "SELECT body FROM events WHERE sender=? AND recipient=? AND request_id=? ORDER BY seq DESC LIMIT 1",
        key
      )

  @doc "Appends an event and updates the pending and retention indexes."
  @impl true
  @spec append(connection(), key(), ExGIP.document(), binary(), integer()) :: :ok
  def append(db, key, event, raw, observed_at) do
    terminal_at = if event["status"] in @terminal, do: observed_at
    :ok = restore_prefix(db, key)
    :ok = insert_event(db, key, event["sequence"], raw)

    :ok =
      write(
        db,
        """
        INSERT INTO store_projection VALUES (?,?,?,?,?)
        ON CONFLICT(sender,recipient,request_id)
        DO UPDATE SET status=excluded.status, terminal_at=excluded.terminal_at
        """,
        key ++ [event["status"], terminal_at]
      )

    if terminal_at, do: rotate(db, key), else: :ok
  end

  defp insert_event(db, key, sequence, raw),
    do: write(db, "INSERT INTO events VALUES (?,?,?,?,?)", key ++ [sequence, raw])

  @history_key "sender=? AND recipient=? AND request_id=?"

  defp archived_events(db, key), do: history(db, key) || []

  # A queued row has no packet yet. For a packed row, require the entire
  # recorded prefix before allowing a correction to remove its archive.
  defp history(db, key) do
    case query(db, "SELECT event_count,packet FROM store_history WHERE #{@history_key}", key) do
      [] ->
        nil

      [[0, nil]] ->
        []

      [[count, packet]] ->
        case Archive.unpack(packet) do
          {"", items} when length(items) == count -> items
          _ -> raise ArgumentError, "inconsistent SQLite journal archive"
        end
    end
  end

  # A correction must pass the same sequence and ID uniqueness checks as
  # an append to a plain transcript. Undo the fold inside this transaction.
  defp restore_prefix(db, key) do
    case history(db, key) do
      nil ->
        :ok

      events ->
        Enum.with_index(events, 1)
        |> Enum.each(fn {{raw, _}, sequence} -> insert_event(db, key, sequence, raw) end)

        write(db, "DELETE FROM store_history WHERE #{@history_key}", key)
    end
  end

  # Serial numbers order completions, but corrections and pruning leave holes.
  # Count actual queue entries. The second eviction drains a smaller window
  # gradually after reopening without scanning the queue or blocking startup.
  defp rotate(db, key) do
    case one(db, "SELECT keep FROM temp.history_policy") do
      nil ->
        :ok

      keep ->
        :ok =
          write(db, "INSERT INTO store_history (sender,recipient,request_id) VALUES (?,?,?)", key)

        sql = """
        SELECT serial,sender,recipient,request_id FROM store_history
        WHERE packet IS NULL ORDER BY serial
        LIMIT (SELECT max(0,min(2,recent - ?)) FROM store_history_count WHERE singleton=1)
        """

        Enum.each(query(db, sql, [keep]), fn [serial | old] ->
          :ok = pack_prefix(db, serial, old)
        end)
    end
  end

  # Keep the request and its final JSON event directly readable. Only move
  # contiguous earlier observations. Preflight sizes before loading any bodies.
  defp pack_prefix(db, serial, key) do
    sql = """
    SELECT min(seq),count(*),sum(length(CAST(body AS BLOB)))
    FROM events WHERE #{@history_key} AND seq < ?
    """

    with n when n in 3..32 <- one(db, "SELECT max(seq) FROM events WHERE #{@history_key}", key),
         [[1, count, bytes]] when count == n - 1 and bytes <= 262_144 <-
           query(db, sql, key ++ [n]),
         {:ok, packet} <- prefix_packet(db, key, n) do
      :ok =
        write(db, "UPDATE store_history SET packet=?,event_count=? WHERE serial=?", [
          {:blob, packet},
          n - 1,
          serial
        ])

      write(db, "DELETE FROM events WHERE #{@history_key} AND seq < ?", key ++ [n])
    else
      _ -> write(db, "DELETE FROM store_history WHERE serial=?", [serial])
    end
  end

  defp prefix_packet(db, key, n) do
    sql =
      "SELECT body, json_extract(body,'$.id') FROM events WHERE #{@history_key} AND seq < ? ORDER BY seq"

    items = Enum.map(query(db, sql, key ++ [n]), fn [raw, id] -> {raw, id} end)
    Archive.encode("", items)
  end

  @doc "Returns a sorted page of inbound interactions awaiting a local operation."
  @impl true
  @spec pending(connection(), ExGIP.identity(), Handle.t() | nil, pos_integer()) :: [Handle.t()]
  def pending(db, owner, cursor, limit), do: page(db, owner, cursor, limit, @open_list)

  @impl true
  @spec uncertain(connection(), ExGIP.identity(), Handle.t() | nil, pos_integer()) :: [Handle.t()]
  def uncertain(db, owner, cursor, limit), do: page(db, owner, cursor, limit, "'uncertain'")

  defp page(db, owner, cursor, limit, statuses) do
    {peer, id} = if cursor, do: {cursor.peer, cursor.id}, else: {"", ""}

    db
    |> query(
      """
      SELECT sender, request_id FROM store_projection
      WHERE recipient=? AND (sender,request_id)>(?,?) AND status IN (#{statuses})
      ORDER BY sender,request_id LIMIT ?
      """,
      [owner, peer, id, limit]
    )
    |> Enum.map(fn [sender, request_id] -> %Handle{peer: sender, id: request_id} end)
  end

  @doc "Reads the current stored relationship by stable ID."
  @impl true
  @spec relation(connection(), String.t()) :: binary() | nil
  def relation(db, id), do: one(db, "SELECT body FROM relations WHERE id=?", [id])

  @doc "Persists the relationship selected by the gateway's local governance."
  @impl true
  @spec put_relation(connection(), String.t(), binary()) :: :ok
  def put_relation(db, id, raw),
    do: write(db, "INSERT OR REPLACE INTO relations VALUES (?,?)", [id, raw])

  @doc "Reads the local review for the exact request digest."
  @impl true
  @spec review(connection(), String.t()) :: binary() | nil
  def review(db, digest), do: one(db, "SELECT body FROM reviews WHERE digest=?", [digest])

  @doc "Persists a local review and its original request deadline."
  @impl true
  @spec put_review(connection(), String.t(), binary(), integer()) :: :ok
  def put_review(db, digest, raw, expires_at) do
    :ok =
      write(
        db,
        "INSERT INTO reviews VALUES (?,?) ON CONFLICT(digest) DO UPDATE SET body=excluded.body",
        [
          digest,
          raw
        ]
      )

    write(db, "INSERT OR REPLACE INTO store_review_expiry VALUES (?,?)", [digest, expires_at])
  end

  @doc "Reads the domain's application resource document."
  @impl true
  @spec resources(connection()) :: binary()
  def resources(db), do: one(db, "SELECT body FROM resources WHERE singleton=1")

  @doc "Writes the resource document in the current transaction."
  @impl true
  @spec put_resources(connection(), binary()) :: :ok
  def put_resources(db, raw),
    do: write(db, "UPDATE resources SET body=? WHERE singleton=1", [raw])

  @doc "Retires up to the supplied limit of old terminal requests while preserving reserved identities."
  @impl true
  @spec prune(connection(), integer(), pos_integer()) :: non_neg_integer()
  def prune(db, before, limit) do
    candidates = terminal_candidates(db, before, limit)
    :ok = retire(db, candidates)
    :ok = expire_reviews(db, before, limit)

    # Later batches can reclaim pages freed by an earlier cleanup, even when no
    # more transcripts cross the cutoff.
    :ok = DB.execute(db, "PRAGMA incremental_vacuum(128)")
    length(candidates)
  end

  defp terminal_candidates(db, before, limit) do
    # A digest is only needed to remove a review. Avoid reading large request
    # bodies in the common case of an empty review table.
    body = if review_count(db) == 0, do: "NULL", else: "requests.body"

    sql = """
    SELECT projection.sender, projection.recipient, projection.request_id, #{body}
    FROM store_projection AS projection
    JOIN requests ON (requests.sender, requests.recipient, requests.id) =
      (projection.sender, projection.recipient, projection.request_id)
    WHERE projection.terminal_at <= ?
    ORDER BY projection.terminal_at, projection.sender, projection.recipient, projection.request_id
    LIMIT ?
    """

    statement(db, sql, [before, limit], &candidate_keys(db, &1, []))
  end

  # Step a row at a time to avoid accumulating raw bodies of an entire batch.
  defp candidate_keys(db, statement, keys) do
    case DB.step(db, statement) do
      {:row, [sender, recipient, id, body]} ->
        digest = if body, do: Wire.digest(body)
        candidate_keys(db, statement, [[sender, recipient, id, digest] | keys])

      :done ->
        keys
    end
  end

  defp expire_reviews(db, before, limit) do
    write(
      db,
      """
      DELETE FROM reviews WHERE digest IN (
        SELECT digest FROM store_review_expiry
        WHERE expires_at <= ? ORDER BY expires_at,digest LIMIT ?
      )
      """,
      [before, limit]
    )
  end

  @doc "Returns the total reserved request keys in constant time."
  @impl true
  @spec request_count(connection()) :: non_neg_integer()
  def request_count(db), do: one(db, "SELECT request_count FROM store_metadata WHERE singleton=1")

  @doc "Counts unpruned requests without scanning bodies or retired keys."
  @impl true
  @spec live_request_count(connection()) :: non_neg_integer()
  def live_request_count(db) do
    one(db, """
    SELECT request_count - count
    FROM store_metadata JOIN store_tombstone_count USING (singleton)
    WHERE singleton=1
    """)
  end

  @doc "Returns the retained review count in constant time."
  @impl true
  @spec review_count(connection()) :: non_neg_integer()
  def review_count(db), do: one(db, "SELECT count FROM store_review_count WHERE singleton=1")

  @doc "Reports journal counts and allocated file bytes. Driver cache bytes are unavailable."
  @impl true
  @spec stats(connection()) :: ExGIP.Store.stats()
  def stats(db) do
    [[requests, tombstones, reviews, events, packed, bytes]] =
      query(db, """
      SELECT request_count, retired.count, reviews.count, events, archived, bytes
      FROM store_metadata
      JOIN store_tombstone_count AS retired USING (singleton)
      JOIN store_review_count AS reviews USING (singleton)
      JOIN store_history_count USING (singleton)
      WHERE singleton=1
      """)

    %{
      requests: requests,
      tombstones: tombstones,
      events: events,
      archived_requests: packed,
      archive_bytes: bytes,
      reviews: reviews,
      memory_bytes: nil,
      disk_bytes: disk_bytes(db)
    }
  end

  defp disk_bytes(db) do
    case query(db, "PRAGMA database_list") do
      [[_, "main", ""] | _] -> nil
      [[_, "main", _path] | _] -> one(db, "PRAGMA page_size") * one(db, "PRAGMA page_count")
    end
  end

  defp retire(_db, []), do: :ok

  defp retire(db, keys) do
    :ok =
      DB.execute(db, """
      CREATE TEMP TABLE IF NOT EXISTS store_retiring (
        sender TEXT NOT NULL, recipient TEXT NOT NULL, request_id TEXT NOT NULL, digest TEXT,
        PRIMARY KEY(sender,recipient,request_id)) WITHOUT ROWID;
      """)

    :ok =
      write(
        db,
        """
        INSERT INTO temp.store_retiring
        SELECT json_extract(value,'$[0]'), json_extract(value,'$[1]'),
               json_extract(value,'$[2]'), json_extract(value,'$[3]')
        FROM json_each(?)
        """,
        [JSON.encode!(keys)]
      )

    DB.execute(db, """
    INSERT INTO store_tombstones
      SELECT sender,recipient,request_id FROM temp.store_retiring;
    DELETE FROM events WHERE (sender,recipient,request_id) IN
      (SELECT sender,recipient,request_id FROM temp.store_retiring);
    DELETE FROM store_projection WHERE (sender,recipient,request_id) IN
      (SELECT sender,recipient,request_id FROM temp.store_retiring);
    DELETE FROM reviews WHERE digest IN (SELECT digest FROM temp.store_retiring);
    DELETE FROM requests WHERE (sender,recipient,id) IN
      (SELECT sender,recipient,request_id FROM temp.store_retiring);
    DELETE FROM temp.store_retiring;
    """)
  end

  defp load_driver do
    if Code.ensure_loaded?(DB) do
      :ok
    else
      {:error, {:missing_sqlite_driver, "Add :exqlite to your application's Mix dependencies."}}
    end
  end

  defp initialise_connection(db, owner, cache_kib, options) do
    result = configure(db, owner, cache_kib, options)
    if match?({:error, _}, result), do: close(db)
    result
  end

  defp configure(db, owner, cache_kib, options) do
    :ok = DB.set_busy_timeout(db, 5000)
    :ok = DB.execute(db, "PRAGMA synchronous=FULL; PRAGMA cache_size=-#{cache_kib};")
    enable_incremental_vacuum(db)

    transaction(db, fn -> migrate(db, owner, options) end)
  rescue
    error -> {:error, {:sqlite_initialisation_failed, error}}
  end

  # SQLite requires auto_vacuum before creating tables in a new file. Existing
  # journals retain their setting and safely reuse space on the freelist.
  defp enable_incremental_vacuum(db) do
    if one(db, "SELECT 1 FROM sqlite_schema WHERE type='table' LIMIT 1") == nil do
      :ok = DB.execute(db, "PRAGMA auto_vacuum=INCREMENTAL")
    end
  end

  defp migrate(db, owner, options) do
    :ok = original_schema(db)
    :ok = write(db, "INSERT OR IGNORE INTO domain VALUES (1,?)", [owner])

    case one(db, "SELECT id FROM domain WHERE singleton=1") do
      ^owner -> migrate_projection(db, options)
      other -> {:error, {:database_owner_mismatch, other}}
    end
  end

  defp original_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS domain (singleton INTEGER PRIMARY KEY CHECK(singleton=1), id TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS relations (id TEXT PRIMARY KEY, body TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS reviews (digest TEXT PRIMARY KEY, body TEXT NOT NULL) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS resources (singleton INTEGER PRIMARY KEY, body TEXT NOT NULL);
    INSERT OR IGNORE INTO resources VALUES (1,'{}');
    CREATE TABLE IF NOT EXISTS requests (
      sender TEXT, recipient TEXT, id TEXT, body TEXT NOT NULL,
      PRIMARY KEY(sender,recipient,id)) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS events (
      sender TEXT, recipient TEXT, request_id TEXT, seq INTEGER, body TEXT NOT NULL,
      PRIMARY KEY(sender,recipient,request_id,seq)) WITHOUT ROWID;
    CREATE UNIQUE INDEX IF NOT EXISTS event_identity ON events
      (sender,recipient,request_id,json_extract(body,'$.id'));
    """)
  end

  defp migrate_projection(db, options) do
    :ok =
      DB.execute(db, """
      CREATE TEMP TABLE history_policy (keep INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS store_history (
        serial INTEGER PRIMARY KEY AUTOINCREMENT, sender TEXT NOT NULL, recipient TEXT NOT NULL,
        request_id TEXT NOT NULL, event_count INTEGER NOT NULL DEFAULT 0, packet BLOB,
        UNIQUE(sender,recipient,request_id));
      CREATE INDEX IF NOT EXISTS store_recent ON store_history(serial) WHERE packet IS NULL;
      CREATE TRIGGER IF NOT EXISTS store_delete_history AFTER DELETE ON requests
        BEGIN DELETE FROM store_history WHERE sender=old.sender AND recipient=old.recipient AND request_id=old.id; END;
      CREATE TABLE IF NOT EXISTS store_tombstones (
        sender TEXT NOT NULL, recipient TEXT NOT NULL, request_id TEXT NOT NULL,
        PRIMARY KEY(sender,recipient,request_id)) WITHOUT ROWID;
      CREATE TABLE IF NOT EXISTS store_projection (
        sender TEXT NOT NULL, recipient TEXT NOT NULL, request_id TEXT NOT NULL,
        status TEXT NOT NULL, terminal_at INTEGER,
        PRIMARY KEY(sender,recipient,request_id)) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS store_uncertain ON store_projection
        (recipient,sender,request_id) WHERE status IN ('uncertain');
      CREATE INDEX IF NOT EXISTS store_pending ON store_projection
        (recipient,sender,request_id) WHERE status IN (#{@open_list});
      CREATE INDEX IF NOT EXISTS store_terminal ON store_projection
        (terminal_at,sender,recipient,request_id) WHERE terminal_at IS NOT NULL;
      CREATE TABLE IF NOT EXISTS store_review_expiry (
        digest TEXT PRIMARY KEY NOT NULL, expires_at INTEGER NOT NULL
      ) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS store_review_deadline ON store_review_expiry (expires_at,digest);
      CREATE TRIGGER IF NOT EXISTS store_delete_review AFTER DELETE ON reviews
        BEGIN DELETE FROM store_review_expiry WHERE digest=old.digest; END;
      CREATE TABLE IF NOT EXISTS store_metadata (
        singleton INTEGER PRIMARY KEY CHECK(singleton=1), request_count INTEGER NOT NULL);
      CREATE TRIGGER IF NOT EXISTS store_count_request AFTER INSERT ON requests
        BEGIN UPDATE store_metadata SET request_count=request_count+1 WHERE singleton=1; END;
      CREATE TABLE IF NOT EXISTS store_tombstone_count (
        singleton INTEGER PRIMARY KEY CHECK(singleton=1), count INTEGER NOT NULL);
      INSERT INTO store_tombstone_count
        SELECT 1, (SELECT count(*) FROM store_tombstones)
        WHERE NOT EXISTS (SELECT 1 FROM store_tombstone_count);
      CREATE TRIGGER IF NOT EXISTS store_count_retired AFTER INSERT ON store_tombstones
        BEGIN UPDATE store_tombstone_count SET count=count+1 WHERE singleton=1; END;
      CREATE TABLE IF NOT EXISTS store_review_count (
        singleton INTEGER PRIMARY KEY CHECK(singleton=1), count INTEGER NOT NULL);
      INSERT INTO store_review_count
        SELECT 1, (SELECT count(*) FROM reviews)
        WHERE NOT EXISTS (SELECT 1 FROM store_review_count);
      CREATE TRIGGER IF NOT EXISTS store_count_review_insert AFTER INSERT ON reviews
        BEGIN UPDATE store_review_count SET count=count+1 WHERE singleton=1; END;
      CREATE TRIGGER IF NOT EXISTS store_count_review_delete AFTER DELETE ON reviews
        BEGIN UPDATE store_review_count SET count=count-1 WHERE singleton=1; END;
      """)

    :ok = migrate_history_count(db)

    case Keyword.get(options, :hot_requests, :infinity) do
      :infinity -> :ok
      keep -> :ok = write(db, "INSERT INTO temp.history_policy VALUES (?)", [keep])
    end

    if one(db, "SELECT 1 FROM store_metadata WHERE singleton=1") == nil do
      clock = Keyword.get(options, :clock, &DateTime.utc_now/0)
      :ok = backfill(db, DateTime.to_unix(clock.()))
    end

    {:ok, db}
  end

  # Maintain the logical event total across packing, restoring and deleting.
  # Only the first open of a legacy database counts existing records. No
  # transcript is expanded or rewritten during migration.
  defp migrate_history_count(db) do
    :ok =
      DB.execute(db, """
      CREATE TABLE IF NOT EXISTS store_history_count (
        singleton INTEGER PRIMARY KEY CHECK(singleton=1), recent INTEGER NOT NULL,
        archived INTEGER NOT NULL, events INTEGER NOT NULL, bytes INTEGER NOT NULL);
      CREATE TRIGGER IF NOT EXISTS store_event_insert AFTER INSERT ON events
        BEGIN UPDATE store_history_count SET events=events+1 WHERE singleton=1; END;
      CREATE TRIGGER IF NOT EXISTS store_event_delete AFTER DELETE ON events
        BEGIN UPDATE store_history_count SET events=events-1 WHERE singleton=1; END;
      CREATE TRIGGER IF NOT EXISTS store_history_insert AFTER INSERT ON store_history
        BEGIN UPDATE store_history_count SET
          recent=recent+(new.packet IS NULL), archived=archived+(new.packet IS NOT NULL),
          events=events+new.event_count, bytes=bytes+coalesce(length(new.packet),0)
          WHERE singleton=1; END;
      CREATE TRIGGER IF NOT EXISTS store_history_pack AFTER UPDATE OF packet,event_count ON store_history
        BEGIN UPDATE store_history_count SET
          recent=recent+(new.packet IS NULL)-(old.packet IS NULL),
          archived=archived+(new.packet IS NOT NULL)-(old.packet IS NOT NULL),
          events=events+new.event_count-old.event_count,
          bytes=bytes+coalesce(length(new.packet),0)-coalesce(length(old.packet),0)
          WHERE singleton=1; END;
      CREATE TRIGGER IF NOT EXISTS store_history_delete AFTER DELETE ON store_history
        BEGIN UPDATE store_history_count SET
          recent=recent-(old.packet IS NULL), archived=archived-(old.packet IS NOT NULL),
          events=events-old.event_count, bytes=bytes-coalesce(length(old.packet),0)
          WHERE singleton=1; END;
      """)

    if one(db, "SELECT 1 FROM store_history_count WHERE singleton=1") == nil do
      DB.execute(db, """
      INSERT INTO store_history_count
      SELECT 1, count(*)-count(packet), count(packet),
             (SELECT count(*) FROM events)+coalesce(sum(event_count),0),
             coalesce(sum(length(packet)),0)
      FROM store_history
      """)
    else
      :ok
    end
  end

  defp backfill(db, migrated_at) do
    :ok =
      DB.execute(db, """
      INSERT INTO store_metadata
        SELECT 1, (SELECT count(*) FROM requests) + (SELECT count(*) FROM store_tombstones);
      """)

    write(
      db,
      """
      INSERT INTO store_projection
      SELECT sender,recipient,request_id,json_extract(body,'$.status'),
             CASE WHEN json_extract(body,'$.status') IN (#{@terminal_list}) THEN ? END
      FROM events
      WHERE (sender,recipient,request_id,seq) IN
        (SELECT sender,recipient,request_id,max(seq) FROM events GROUP BY sender,recipient,request_id)
      """,
      [migrated_at]
    )
  end

  defp one(db, sql, params \\ []) do
    case query(db, sql, params) do
      [[value]] -> value
      [] -> nil
    end
  end

  defp query(db, sql, params \\ []) do
    statement(db, sql, params, fn prepared ->
      {:ok, rows} = DB.fetch_all(db, prepared)
      rows
    end)
  end

  defp write(db, sql, params) do
    statement(db, sql, params, fn prepared ->
      :done = DB.step(db, prepared)
      :ok
    end)
  end

  defp statement(db, sql, params, function) do
    {:ok, prepared} = DB.prepare(db, sql)

    try do
      :ok = DB.bind(prepared, params)
      function.(prepared)
    after
      DB.release(db, prepared)
    end
  end
end
