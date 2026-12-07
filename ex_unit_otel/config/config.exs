import Config

if config_env() == :test do
  # Spans are captured in-process by the tests, never exported.
  config :opentelemetry, span_processor: :simple, traces_exporter: :none
end
