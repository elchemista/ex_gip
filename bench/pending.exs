alias ExGIP.{Handle, Store.SQLite}
alias Exqlite.Sqlite3, as: DB

owner = "https://beta.example"
peer = "https://alpha.example"
{:ok, db} = SQLite.open([database: ":memory:"], owner)

try do
  :ok =
    SQLite.transaction(db, fn ->
      Enum.each(1..5000, fn number ->
        id = number |> Integer.to_string() |> String.pad_leading(5, "0")
        key = [peer, owner, id]
        :ok = SQLite.remember(db, key, "{}")

        latest = if number > 4975, do: "admitted", else: "completed"

        Enum.each([{1, "received"}, {2, latest}], fn {sequence, status} ->
          event = %{"sequence" => sequence, "id" => "#{id}.#{sequence}", "status" => status}
          :ok = SQLite.append(db, key, event, JSON.encode!(event), 100)
        end)
      end)
    end)

  legacy = fn ->
    {:ok, statement} =
      DB.prepare(db, """
      SELECT event.sender, event.request_id
      FROM events AS event
      WHERE event.recipient = ?
        AND (event.sender, event.request_id) > (?, ?)
        AND event.seq = (
          SELECT max(latest.seq) FROM events AS latest
          WHERE latest.sender = event.sender AND latest.recipient = event.recipient
            AND latest.request_id = event.request_id
        )
        AND json_extract(event.body, '$.status') IN
          ('received','needs_information','awaiting_approval','admitted')
      ORDER BY event.sender, event.request_id
      LIMIT ?
      """)

    try do
      :ok = DB.bind(statement, [owner, "", "", 25])
      {:ok, rows} = DB.fetch_all(db, statement)
      Enum.map(rows, fn [sender, id] -> %Handle{peer: sender, id: id} end)
    after
      DB.release(db, statement)
    end
  end

  indexed = fn -> SQLite.pending(db, owner, nil, 25) end
  true = legacy.() == indexed.()

  measure = fn reader ->
    sorted =
      1..120
      |> Enum.map(fn _ -> reader |> :timer.tc() |> elem(0) end)
      |> Enum.sort()

    %{median_us: Enum.at(sorted, 59), p95_us: Enum.at(sorted, 113)}
  end

  IO.puts(JSON.encode!(%{legacy_pending: measure.(legacy), indexed_pending: measure.(indexed)}))
after
  SQLite.close(db)
end
