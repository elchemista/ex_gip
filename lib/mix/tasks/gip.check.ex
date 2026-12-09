defmodule Mix.Tasks.Gip.Check do
  use Mix.Task

  @shortdoc "Checks that generated GIP JSON matches its service declaration"

  @moduledoc """
  Checks a bundle for missing or changed artifacts without writing to disk.

      mix gip.check MyApp.Service --output priv/gip

  The output directory defaults to `priv/gip`. Run `mix gip.export` after
  updating the declaration. The check covers the manifest, the active payload schemas and
  the OpenAPI file when the binding generates one.
  """

  alias Mix.Tasks.Gip.Export

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    {service, directory} = Export.service_args!(args)
    Mix.Task.run("compile")

    case ExGIP.Bundle.check(service, directory) do
      :ok ->
        Mix.shell().info("GIP contracts match #{inspect(service)} in #{directory}")

      {:error, {:drift, paths}} ->
        Mix.raise("missing or changed contracts in #{directory}: #{Enum.join(paths, ", ")}")

      {:error, reason} ->
        Mix.raise("could not check #{inspect(service)}: #{inspect(reason)}")
    end
  end
end
