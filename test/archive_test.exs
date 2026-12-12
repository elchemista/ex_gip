defmodule ExGIP.ArchiveTest do
  use ExUnit.Case, async: true
  alias ExGIP.Store.{Archive, ETS}

  test "reads existing compressed terms and rejects malformed, trailing or oversized data" do
    request = String.duplicate("signed request", 100)
    items = [{"signed body", "event-1"}]
    original = :erlang.term_to_binary({request, items}, compressed: 3)
    assert {^request, ^items} = Archive.unpack(original)
    assert {:ok, encoded} = Archive.encode(request, items)
    assert {^request, ^items} = Archive.unpack(encoded)

    for invalid <- [[], [{"missing identity", nil}], List.duplicate(hd(items), 33)] do
      assert :skip == Archive.encode(request, invalid)
      malformed = :erlang.term_to_binary({request, invalid}, compressed: 3)
      assert_raise ArgumentError, "invalid journal archive", fn -> Archive.unpack(malformed) end
    end

    for malformed <- [original <> "extra", <<131, 80, 262_145::32, 0>>] do
      assert_raise ArgumentError, "invalid journal archive", fn -> Archive.unpack(malformed) end
    end
  end

  test "an incomplete indexed history cannot break rotation of an unrelated result" do
    {:ok, store} = ETS.open([compact: false, hot_requests: 1], "owner")
    [old, recent] = for id <- ~w(old recent), do: ["peer", "owner", id]

    ETS.transaction(store, fn ->
      for key <- [old, recent] do
        ETS.remember(store, key, "request")
        event = %{"id" => "event-1", "sequence" => 1, "status" => "completed"}
        ETS.append(store, key, event, JSON.encode!(event), 10)
        if key == old, do: ETS.delete(store, {:event, old, 1})
      end

      assert ETS.request(store, old) == "request"
      assert ETS.event_id?(store, old, "event-1")
      assert ETS.latest(store, recent)
      assert %{archived_requests: 0, requests: 2} = ETS.stats(store)
    end)

    :ok = ETS.close(store)
  end
end
