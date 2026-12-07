defmodule Two.MixProject do
  use Mix.Project

  def project,
    do: [
      app: :two,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock"
    ]
end
