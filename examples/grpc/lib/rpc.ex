defmodule ExGIP.GRPCExample.RPC.Request do
  @moduledoc false
  use Protobuf, syntax: :proto3

  field(:packet, 1, type: :bytes)
end

defmodule ExGIP.GRPCExample.RPC.Reply do
  @moduledoc false
  use Protobuf, syntax: :proto3

  oneof(:result, 0)
  field(:accepted, 1, type: :bool, oneof: 0)
  field(:packet, 2, type: :bytes, oneof: 0)
  field(:rejection, 3, type: :string, oneof: 0)
end

defmodule ExGIP.GRPCExample.RPC.Gateway do
  @moduledoc false
  use GRPC.Service, name: "ex_gip.transport.v1.Gateway"

  rpc(:Exchange, ExGIP.GRPCExample.RPC.Request, ExGIP.GRPCExample.RPC.Reply)
end

defmodule ExGIP.GRPCExample.RPC.Stub do
  @moduledoc false
  use GRPC.Stub, service: ExGIP.GRPCExample.RPC.Gateway
end
