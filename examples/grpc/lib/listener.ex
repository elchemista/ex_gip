defmodule ExGIP.GRPCExample.Server do
  @moduledoc false
  use GRPC.Server, service: ExGIP.GRPCExample.RPC.Gateway, codecs: [GRPC.Codec.Proto]

  alias ExGIP.GRPCExample.RPC.Request
  alias ExGIP.GRPCExample.Transport

  @typep server_stream :: %GRPC.Server.Stream{}

  @spec exchange(Request.t(), server_stream()) :: :noreply
  def exchange(request, stream) do
    request
    |> GRPC.Stream.unary(materializer: stream)
    |> GRPC.Stream.map(fn %Request{packet: packet} ->
      stream.local
      |> dispatch(packet)
      |> Transport.encode_reply()
    end)
    |> GRPC.Stream.run()
  end

  defp dispatch(gateway, packet) do
    ExGIP.dispatch(gateway, packet)
  catch
    :exit, _reason -> {:error, :gateway_unavailable}
  end
end

defmodule ExGIP.GRPCExample.Endpoint do
  @moduledoc false
  use GRPC.Endpoint

  run(ExGIP.GRPCExample.Server)
end

defmodule ExGIP.GRPCExample.Listener do
  @moduledoc """
  An OTP child hosting the unary exchange endpoint. `ExGIP.Node` supplies the
  gateway in `:gateway`. The example listens on loopback by default.
  """

  alias ExGIP.GRPCExample.Endpoint

  @doc "Builds the gRPC server child specification."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    gateway = Keyword.fetch!(opts, :gateway)
    port = Keyword.get(opts, :port, 0)
    adapter_opts = Keyword.get(opts, :adapter_opts, [])

    GRPC.Server.Supervisor.child_spec(Endpoint, port,
      local: gateway,
      max_body_size: Keyword.get(opts, :max_body_size, 2 * 1024 * 1024),
      adapter_opts: Keyword.put_new(adapter_opts, :ip, {127, 0, 0, 1})
    )
  end

  @doc "Returns the bound port of the example endpoint."
  @spec port() :: :inet.port_number()
  def port, do: :ranch.get_port(inspect(Endpoint))
end
