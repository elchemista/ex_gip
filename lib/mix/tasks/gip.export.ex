defmodule Mix.Tasks.Gip.Export do
  use Mix.Task

  @shortdoc "Exports a GIP service's public contract bundle"

  @moduledoc """
  Exports JSON contracts from an `ExGIP.Service` declaration.

      mix gip.export MyApp.Service --output priv/gip

  The output defaults to `priv/gip`. The command compiles the service and writes
  its manifest and declared payload schemas. The default HTTP-compatible
  binding also writes the OpenAPI description.
  Older schema files remain available. Change the capability version when
  publishing changed input, output or governance requirements.
  """
  alias ExGIP.Bundle

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {service, directory} = service_args!(args)
    Mix.Task.run("compile")

    case Bundle.export(service, directory) do
      {:ok, paths} ->
        Enum.each(paths, &Mix.shell().info(Path.join(directory, &1)))

      {:error, reason} ->
        Mix.raise("could not export #{inspect(service)}: #{inspect(reason)}")
    end
  end

  @doc false
  @spec service_args!([String.t()]) :: {module(), Path.t()}
  def service_args!(args) do
    case OptionParser.parse!(args, strict: [output: :string], aliases: [o: :output]) do
      {options, [module_name]} ->
        {Module.concat([module_name]), Keyword.get(options, :output, "priv/gip")}

      _ ->
        Mix.raise("provide one service module and an optional --output directory")
    end
  end
end
