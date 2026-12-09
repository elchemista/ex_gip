defmodule ExGIP.Spectre.Observer do
  @moduledoc "Runs one scoped observation in a supervised Spectre Activity."
  use Spectre.Activity

  alias Spectre.Server.Context

  @doc "Starts a scoped pull for one request reference."
  @impl Spectre.Activity
  @spec handle_start(map(), Context.t()) :: Context.t()
  def handle_start(%{request_ref: ref}, ctx),
    do: call_tool(ctx, {:gip, :observe}, %{request_ref: ref}, on_result: :observed)

  @doc "Completes with the verified projection or returns a portable error."
  @impl Spectre.Server
  @spec handle_result(term(), term(), Context.t()) :: Context.t()
  def handle_result(:observed, {:ok, observation}, ctx), do: complete(ctx, observation)
  def handle_result(:observed, {:error, reason}, ctx), do: fail(ctx, reason)
  def handle_result(tag, result, ctx), do: super(tag, result, ctx)
end
