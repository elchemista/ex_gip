defmodule ExGIP.SpectreExample.MixProject do
  use Mix.Project

  def project do
    [
      app: :ex_gip_spectre_example,
      version: "0.1.0",
      elixir: "~> 1.19",
      deps: [
        {:ex_gip, path: "../..", override: true},
        source(:spectre_gip, "SPECTRE_GIP_PATH", "db4f5aa69191efddae6e296779fa85307052c248"),
        source(:spectre, "SPECTRE_PATH", "e406947f8315375c10afbe637108bf2c8eee0300"),
        source(:ex_gam, "SPECTRE_EX_GAM_PATH", "34c35370430aed33bdb56cf3493b56db17896472"),
        {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
        {:dialyxir, "~> 1.4", only: :dev, runtime: false}
      ]
    ]
  end

  defp source(app, variable, revision) do
    case System.get_env(variable) do
      nil -> {app, git: "https://github.com/elchemista/#{app}.git", ref: revision, override: true}
      path -> {app, path: Path.expand(path, __DIR__), override: true}
    end
  end
end
