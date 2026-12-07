defmodule ExUnitOtel.MixProject do
  use Mix.Project

  def project do
    [
      app: :ex_unit_otel,
      version: "0.1.0",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "An ExUnit formatter that exports test runs as OpenTelemetry traces.",
      package: [licenses: ["Apache-2.0"], links: %{}]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:opentelemetry_api, "~> 1.5"},
      {:opentelemetry, "~> 1.7"},
      {:opentelemetry_exporter, "~> 1.11"}
    ] ++ installer_deps()
  end

  # Igniter powers `mix igniter.install ex_unit_otel`. The Dagger module sets
  # EX_UNIT_OTEL_RUNTIME_ONLY to build just what the formatter needs at runtime.
  defp installer_deps do
    if System.get_env("EX_UNIT_OTEL_RUNTIME_ONLY") do
      []
    else
      [{:igniter, "~> 0.9", optional: true}]
    end
  end
end
