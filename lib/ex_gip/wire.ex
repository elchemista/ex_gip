defmodule ExGIP.Wire do
  @moduledoc "Detached Ed25519 binding for an exact UTF-8 GIP document."
  @prefix "GIP/0.1" <> <<0>>

  @type packet :: %{body: binary(), signature: binary()}

  @doc "Computes the lowercase SHA-256 digest of the exact document bytes."
  @spec digest(binary()) :: String.t()
  def digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  @doc "Signs the original document using the binding context and an Ed25519 seed."
  @spec sign(binary(), binary()) :: packet()
  def sign(bytes, secret) do
    signature = :crypto.sign(:eddsa, :none, @prefix <> bytes, [secret, :ed25519])
    %{body: bytes, signature: signature}
  end

  @doc "Encode a detached packet for storage or delivery over a byte transport."
  @spec pack(packet()) :: binary()
  def pack(%{body: raw, signature: sig}) do
    JSON.encode!(%{"body" => Base.encode64(raw), "signature" => Base.encode64(sig)})
  end

  @doc "Recover the exact signed bytes from a transport packet."
  @spec unpack(binary()) :: ExGIP.result(packet())
  def unpack(packet) when is_binary(packet) do
    with {:ok, %{"body" => body, "signature" => signature} = fields} when map_size(fields) == 2 <-
           decode(packet),
         true <- is_binary(body) and is_binary(signature),
         {:ok, raw} <- Base.decode64(body),
         {:ok, sig} <- Base.decode64(signature),
         true <- byte_size(sig) == 64 do
      {:ok, %{body: raw, signature: sig}}
    else
      _ -> {:error, :invalid_packet}
    end
  end

  @doc "Decodes one UTF-8 JSON object, rejecting trailing content and duplicate member names."
  @spec decode(binary()) :: {:ok, ExGIP.document()} | {:error, :invalid_json | :duplicate_key}
  def decode(bytes) when is_binary(bytes) do
    push = fn key, value, map ->
      if Map.has_key?(map, key), do: throw(:duplicate_key)
      Map.put(map, key, value)
    end

    opts = [
      object_start: fn _ -> %{} end,
      object_push: push,
      object_finish: fn m, a -> {m, a} end
    ]

    case JSON.decode(bytes, nil, opts) do
      {doc, nil, rest} when is_map(doc) ->
        if Regex.match?(~r/\A[ \n\t\r]*\z/, rest), do: {:ok, doc}, else: {:error, :invalid_json}

      _ ->
        {:error, :invalid_json}
    end
  catch
    :duplicate_key -> {:error, :duplicate_key}
  end

  @doc """
  Encodes a value as a JSON object and returns the exact bytes and string-keyed document.

  Use the decoded object when validating application data that may contain atom
  keys. The function rejects duplicate keys after conversion and values that
  cannot be represented as a UTF-8 JSON object.
  """
  @spec encode_object(term()) ::
          {:ok, binary(), ExGIP.document()} | {:error, :invalid_json | :duplicate_key}
  def encode_object(value) when is_map(value) do
    bytes = JSON.encode!(value)
    with {:ok, object} <- decode(bytes), do: {:ok, bytes, object}
  rescue
    _ in [ArgumentError, Protocol.UndefinedError] ->
      {:error, :invalid_json}

    error in ErlangError ->
      case error.original do
        {:invalid_byte, _} -> {:error, :invalid_json}
        _ -> reraise error, __STACKTRACE__
      end
  end

  def encode_object(_), do: {:error, :invalid_json}

  @doc "Verifies the signature against the pinned sender key and signed destination."
  @spec verify(packet(), ExGIP.identity(), %{ExGIP.identity() => binary()}) ::
          ExGIP.result(ExGIP.document())
  def verify(%{body: raw, signature: sig}, owner, peers) when is_binary(raw) and is_binary(sig) do
    with {:ok, doc} <- decode(raw),
         {:ok, public} <- Map.fetch(peers, doc["from"]),
         true <-
           byte_size(sig) == 64 and
             :crypto.verify(:eddsa, :none, @prefix <> raw, sig, [public, :ed25519]),
         true <- doc["to"] == owner and doc["from"] != owner do
      {:ok, doc}
    else
      _ -> {:error, :unauthenticated_or_misaddressed}
    end
  end

  def verify(_, _, _), do: {:error, :invalid_packet}
end
