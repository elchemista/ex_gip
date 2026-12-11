defmodule ExGIP.RuntimeBridges.MixProject do
  use Mix.Project

  @root Path.expand("../..", __DIR__)

  def project do
    [
      app: :ex_gip_runtime_bridges,
      version: "0.1.0",
      elixir: "~> 1.19",
      deps: [
        {:ex_gip, path: @root, override: true},
        {:ex_gip_kinetic, path: checkout!("EX_GIP_KINETIC_PATH", ["../ex_gip_kinetic"])},
        {:spectre_pulse,
         path:
           checkout!("SPECTRE_PULSE_PATH", ["../spectre_pulse", "../../spectre/spectre_pulse"])},
        {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
      ]
    ]
  end

  defp checkout!(variable, defaults) do
    candidates =
      case System.get_env(variable) do
        nil -> Enum.map(defaults, &Path.expand(&1, @root))
        path -> [Path.expand(path)]
      end

    Enum.find(candidates, &File.regular?(Path.join(&1, "mix.exs"))) ||
      Mix.raise("Set #{variable} to the absolute path of the corresponding bridge checkout.")
  end
end
