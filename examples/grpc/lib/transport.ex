defmodule ExGIP.GRPCExample.Transport do
  @moduledoc """
  An implementation of `ExGIP.Transport` backed by a unary gRPC call.

  It takes an established `GRPC.Channel` under `:channel`.
  The caller owns the connection and can use it for subsequent exchanges.
  """

  @behaviour ExGIP.Transport

  alias ExGIP.GRPCExample.RPC.{Reply, Request, Stub}

  @rejections %{
    "disclosure_denied" => :disclosure_denied,
    "document_too_large" => :document_too_large,
    "gateway_unavailable" => :gateway_unavailable,
    "id_conflict" => :id_conflict,
    "invalid_contract" => :invalid_contract,
    "invalid_packet" => :invalid_packet,
    "journal_full" => :journal_full,
    "rejected" => :rejected,
    "retired_request" => :retired_request,
    "unauthenticated_or_misaddressed" => :unauthenticated_or_misaddressed,
    "unknown_event" => :unknown_event,
    "unknown_type" => :unknown_type
  }

  @impl true
  @spec exchange(binary(), keyword()) :: ExGIP.Transport.response()
  def exchange(packet, opts) do
    channel = Keyword.fetch!(opts, :channel)
    timeout = Keyword.get(opts, :timeout, 5_000)

    with {:ok, reply} <- Stub.exchange(channel, %Request{packet: packet}, timeout: timeout) do
      decode_reply(reply)
    end
  end

  @doc false
  @spec encode_reply(ExGIP.Transport.response()) :: Reply.t()
  def encode_reply({:ok, :accepted}), do: %Reply{result: {:accepted, true}}
  def encode_reply({:ok, packet}) when is_binary(packet), do: %Reply{result: {:packet, packet}}

  def encode_reply({:error, reason}) when is_atom(reason) do
    code = Atom.to_string(reason)
    rejection = if Map.has_key?(@rejections, code), do: code, else: "rejected"
    %Reply{result: {:rejection, rejection}}
  end

  def encode_reply({:error, _reason}), do: %Reply{result: {:rejection, "rejected"}}

  defp decode_reply(%Reply{result: {:accepted, true}}), do: {:ok, :accepted}

  defp decode_reply(%Reply{result: {:packet, packet}}) when byte_size(packet) > 0,
    do: {:ok, packet}

  defp decode_reply(%Reply{result: {:rejection, rejection}}),
    do: {:error, Map.get(@rejections, rejection, :invalid_grpc_reply)}

  defp decode_reply(_reply), do: {:error, :invalid_grpc_reply}
end
