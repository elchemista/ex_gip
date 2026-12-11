defmodule ExGIP.Service.HandlerRegistry do
  @moduledoc """
  The host-side list of handlers and binding adapters available to a service.

  Register local functions under string IDs in `:handlers`. Register modules
  implementing `ExGIP.Service.Binding` under string type names in `:adapters`.
  The definition selects a name from this list. `"local"` is reserved for
  registered functions that stage JSON resources in the gateway transaction.
  """

  @typedoc "A trusted callback that stages a local effect."
  @type handler ::
          (ExGIP.document(), ExGIP.document(), term() ->
             {:ok, ExGIP.document(), ExGIP.document()} | {:error, term()})

  @enforce_keys [:handlers, :adapters]
  defstruct [:handlers, :adapters]

  @opaque t :: %__MODULE__{
            handlers: %{String.t() => handler()},
            adapters: %{String.t() => module()}
          }

  @doc "Builds the binding allowlist from deployment configuration."
  @spec new(keyword()) :: t()
  def new(options \\ []) do
    handlers = Map.new(Keyword.get(options, :handlers, %{}))
    adapters = Map.new(Keyword.get(options, :adapters, %{}))

    Enum.each(handlers, fn {id, handler} ->
      unless is_binary(id) and id != "" and is_function(handler, 3),
        do: raise(ArgumentError, "expected a named three-argument service handler")
    end)

    Enum.each(adapters, fn {type, adapter} ->
      unless valid_adapter?(type, adapter),
        do: raise(ArgumentError, "expected a named ExGIP.Service.Binding adapter")
    end)

    %__MODULE__{handlers: handlers, adapters: adapters}
  end

  defp valid_adapter?(type, adapter) do
    is_binary(type) and type not in ["", "local"] and is_atom(adapter) and
      Code.ensure_loaded?(adapter) and function_exported?(adapter, :validate, 1) and
      function_exported?(adapter, :execute, 4)
  end

  @doc "Checks that the binding refers to a trusted implementation and valid configuration."
  @spec validate(t(), term()) :: :ok | {:error, term()}
  def validate(registry, binding) do
    case resolve(registry, binding) do
      {:local, _handler} -> :ok
      {:adapter, adapter, config} -> normalize_validation(adapter.validate(config))
      :error -> {:error, :unknown_binding}
    end
  rescue
    _ -> {:error, :invalid_binding_validation}
  end

  @doc false
  @spec validate_catalog(t(), [ExGIP.Service.capability()]) :: :ok | {:error, term()}
  def validate_catalog(registry, catalog) do
    Enum.reduce_while(catalog, :ok, fn cap, :ok ->
      case validate(registry, cap.binding) do
        :ok ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, {:invalid_binding, cap.id <> "@" <> cap.version, reason}}}
      end
    end)
  end

  @doc false
  @spec execute(t(), map(), ExGIP.document(), ExGIP.document(), term()) :: term()
  def execute(registry, binding, request, resources, context) do
    case resolve(registry, binding) do
      {:local, handler} -> handler.(request, resources, context)
      {:adapter, adapter, config} -> adapter.execute(config, request, resources, context)
      :error -> {:error, :unknown_binding}
    end
  rescue
    _ -> {:error, :handler_failed}
  end

  defp resolve(registry, %{"type" => "local", "handler" => id} = binding)
       when map_size(binding) == 2 do
    case Map.fetch(registry.handlers, id) do
      {:ok, handler} -> {:local, handler}
      :error -> :error
    end
  end

  defp resolve(registry, %{"type" => type} = binding) do
    case Map.fetch(registry.adapters, type) do
      {:ok, adapter} -> {:adapter, adapter, Map.delete(binding, "type")}
      :error -> :error
    end
  end

  defp resolve(_, _), do: :error

  defp normalize_validation(:ok), do: :ok
  defp normalize_validation({:error, reason}), do: {:error, reason}
  defp normalize_validation(_), do: {:error, :invalid_binding_validation}
end
