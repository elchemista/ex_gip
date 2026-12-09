defmodule ExGIP.Retention do
  @moduledoc false

  @defaults [
    max_age: 86_400,
    interval: 60_000,
    batch_size: 250
  ]

  @type t :: %{
          max_age: non_neg_integer(),
          interval: pos_integer() | false,
          batch_size: pos_integer()
        }

  @spec configure(false | keyword()) :: t()
  def configure(false),
    do: %{max_age: @defaults[:max_age], interval: false, batch_size: @defaults[:batch_size]}

  def configure(options) do
    config = @defaults |> Keyword.merge(options) |> Map.new()
    %{max_age: age, interval: interval, batch_size: size} = config

    unless is_integer(age) and age >= 0 and
             (interval == false or (is_integer(interval) and interval > 0)) and
             is_integer(size) and size in 1..1000 do
      raise ArgumentError, "invalid retention settings"
    end

    config
  end

  @spec schedule(t(), non_neg_integer()) :: reference() | :disabled
  def schedule(config, retired \\ 0)
  def schedule(%{interval: false}, _retired), do: :disabled

  def schedule(%{interval: interval, batch_size: retired}, retired),
    do: Process.send_after(self(), :prune, min(interval, 10))

  def schedule(%{interval: interval}, _retired), do: Process.send_after(self(), :prune, interval)

  @spec prune(ExGIP.Store.t(), t(), DateTime.t(), keyword()) :: ExGIP.result(non_neg_integer())
  def prune(store, config, now, options) do
    deadline = Keyword.get_lazy(options, :before, fn -> DateTime.add(now, -config.max_age) end)
    limit = Keyword.get(options, :limit, config.batch_size)

    if is_struct(deadline, DateTime) and DateTime.compare(deadline, now) != :gt and
         is_integer(limit) and limit in 1..1000 do
      {:ok, ExGIP.Store.prune(store, DateTime.to_unix(deadline), limit)}
    else
      {:error, :invalid_prune_options}
    end
  end
end
