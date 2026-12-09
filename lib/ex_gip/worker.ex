defmodule ExGIP.Worker do
  @moduledoc """
  Optional supervised inbox worker. Each tick scans one page and advances each
  interaction at most one step. Policy is still evaluated inside the gateway.
  Use a registered gateway name so the worker can reconnect after a restart.
  """

  use GenServer
  require Logger

  @doc "Starts a local worker with `:gateway`, `:interval` (milliseconds) and `:batch_size`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {registration, options} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, options, registration)
  end

  @doc false
  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, 1000)
    batch_size = Keyword.get(opts, :batch_size, 32)

    if is_integer(interval) and interval > 0 and is_integer(batch_size) and batch_size in 1..1000 do
      state = %{
        gateway: Keyword.fetch!(opts, :gateway),
        interval: interval,
        size: batch_size,
        cursor: nil
      }

      schedule(state)
      {:ok, state}
    else
      {:stop, :invalid_worker_options}
    end
  end

  @doc false
  @impl true
  def handle_info(:tick, state) do
    cursor = run_batch(state)
    schedule(state)
    {:noreply, %{state | cursor: cursor}}
  end

  defp run_batch(state) do
    page = ExGIP.pending(state.gateway, after: state.cursor, limit: state.size)

    Enum.each(page, fn handle ->
      case ExGIP.advance(state.gateway, handle.peer, handle.id) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning("ExGIP worker could not advance request: #{inspect(reason)}")
      end
    end)

    if length(page) == state.size, do: List.last(page)
  catch
    :exit, reason ->
      Logger.warning("ExGIP inbox gateway unavailable: #{inspect(reason)}")
      nil
  end

  defp schedule(state), do: Process.send_after(self(), :tick, state.interval)
end
