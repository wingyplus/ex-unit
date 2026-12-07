defmodule Mix.Tasks.ExUnitOtel.Install.Docs do
  @moduledoc false

  def short_doc do
    "Installs ExUnitOtel: test runs exported as OpenTelemetry traces"
  end

  def example do
    "mix igniter.install ex_unit_otel"
  end

  def long_doc do
    """
    #{short_doc()}

    Adds `ex_unit_otel` as a test-only dependency and registers the `ExUnitOtel`
    formatter next to `ExUnit.CLIFormatter` in `config/test.exs`:

        config :ex_unit, formatters: [ExUnit.CLIFormatter, ExUnitOtel]

    The formatter only records when `OTEL_EXPORTER_OTLP_ENDPOINT` or
    `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` is set, so plain `mix test` runs are
    unaffected.

    ## Example

    ```sh
    #{example()}
    ```
    """
  end
end

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.ExUnitOtel.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()}"

    @moduledoc __MODULE__.Docs.long_doc()

    use Igniter.Mix.Task

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :ex_unit_otel,
        example: __MODULE__.Docs.example(),
        only: [:test]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      Igniter.Project.Config.configure(
        igniter,
        "test.exs",
        :ex_unit,
        [:formatters],
        [ExUnit.CLIFormatter, ExUnitOtel],
        # Keep formatters that are already configured and add ours.
        updater: &Igniter.Code.List.append_new_to_list(&1, ExUnitOtel)
      )
      |> Igniter.add_notice("""
      ExUnitOtel is set up. Point it at an OTLP endpoint to export test runs:

          OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318 mix test
      """)
    end
  end
else
  defmodule Mix.Tasks.ExUnitOtel.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()} | Install `igniter` to use"

    @moduledoc __MODULE__.Docs.long_doc()

    use Mix.Task

    @impl Mix.Task
    def run(_argv) do
      Mix.shell().error("""
      The task 'ex_unit_otel.install' requires igniter. Please install igniter and try again.

      For more information, see: https://hexdocs.pm/igniter/readme.html#installation
      """)

      exit({:shutdown, 1})
    end
  end
end
