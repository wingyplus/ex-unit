# ExUnitOtel

An `ExUnit` formatter that exports your test run as an OpenTelemetry trace.

It is a port of [pytest_otel](https://github.com/dagger/pytest/tree/main/pytest_otel)
from [dagger/pytest](https://github.com/dagger/pytest), and works nicely with
[Dagger](https://dagger.io): it honours `TRACEPARENT` and sets
`dagger.io/ui.boundary` so tests show up nested in the Dagger TUI/Cloud.

## Installation

With [Igniter](https://hexdocs.pm/igniter):

```sh
mix igniter.install ex_unit_otel
```

This adds `ex_unit_otel` as a test-only dependency and registers the formatter
in `config/test.exs`:

```elixir
config :ex_unit, formatters: [ExUnit.CLIFormatter, ExUnitOtel]
```

Until it is published to Hex, install it from a checkout with
`mix igniter.install ex_unit_otel@path:path/to/ex_unit_otel`.

Or by hand:

```elixir
def deps do
  [
    {:ex_unit_otel, "~> 0.1.0", only: :test}
  ]
end
```

Register the formatter in `config/test.exs` as above, or in `test/test_helper.exs`:

```elixir
ExUnit.start(formatters: [ExUnit.CLIFormatter, ExUnitOtel])
```

or per run:

```sh
mix test --formatter ExUnit.CLIFormatter --formatter ExUnitOtel
```

## Configuration

Spans are exported by `opentelemetry_exporter`, so the standard environment
variables apply:

```sh
OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318 \
OTEL_SERVICE_NAME=my_app_tests \
mix test
```

The formatter is a no-op unless `OTEL_EXPORTER_OTLP_ENDPOINT` or
`OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` is set. If you configure the exporter in
`config/*.exs` instead, turn it on explicitly:

```elixir
config :ex_unit_otel, enabled: true
```

If `TRACEPARENT` is set, the trace is attached to that parent span and the
session span is skipped (same as pytest-otel).

If `:opentelemetry` is not running yet (for example when the formatter is
injected into a project that does not depend on it), the formatter starts it.

At the end of the suite the formatter stops the `:opentelemetry` application,
which does a blocking export of any pending spans before the VM exits. If
something still needs the SDK after the formatter is done, keep it running
and flush it yourself:

```elixir
config :ex_unit_otel, stop_sdk: false
```

Errors from OpenTelemetry (for example a test that stops the
`:opentelemetry` application) are reported once as a warning and never fail
the test run.

## Compared with pytest_otel

| pytest_otel | ex_unit_otel |
|-------------|--------------|
| pytest plugin, auto-loaded through an entry point | ExUnit formatter, registered in config or `--formatter` |
| `pytest session` span, then one span per test | `ExUnit` session span, one span per test module, then one per test |
| module and class only as `test.suite.name` | module spans (one per parameter set for parameterized modules) |
| captured stdout/stderr and `logging` records as OTel logs | failure reports and captured `Logger` output as OTel logs |
| session span skipped when `TRACEPARENT` is set | same |
| logs endpoint derived from the traces endpoint | same |

## Dagger

The [Dagger module](../README.md) in this repository runs `mix test` with this
formatter on any Mix project, without adding it to `mix.exs`.

## Trace shape

```
ExUnit                               session (omitted when TRACEPARENT is set)
├── MyApp.UserTest                   one span per test module
│   ├── test creates a user          one span per test
│   └── test rejects bad emails
└── MyApp.OrderTest
    └── test totals line items
```

| Span    | Attributes |
|---------|------------|
| all     | `dagger.io/ui.boundary` |
| session | `test.suite.name` (Mix app name), `test.suite.run.status` (`success` / `failure` / `aborted`) |
| module  | `test.suite.name`, `test.suite.run.status`, `code.filepath`, `test.case.parameters`* |
| test    | `test.case.name`, `test.suite.name`, `test.case.result.status` (`pass` / `fail` / `skipped`), `code.filepath`, `code.lineno`, `test.case.skip_reason`, `test.case.parameters`* |

\* only for parameterized test modules. Each parameter set runs as its own module
span, named with its parameters (`MyApp.ParserTest %{base: 10}`); those names are
also used in `test.suite.name` and `test.case.name`.

A failed test or `setup_all` sets the span status to `error` and records one
`exception` event per failure, with `exception.type`, `exception.message` and
`exception.stacktrace`. Excluded tests do not produce spans.

## Logs

Each test's output is also exported as OTLP log records linked to its span.
pytest-otel does the same, and the Dagger UI shows these logs under each test:

| Output | `stdio.stream` | Severity |
|--------|----------------|----------|
| Captured logs (`capture_log: true` or `@tag :capture_log`) | `1` (stdout) | `INFO` |
| Failure report, exactly as `ExUnit.CLIFormatter` prints it (no colors) | `2` (stderr) | `ERROR` |
| `setup_all` failure report, on the module span | `2` (stderr) | `ERROR` |

Logs are sent in one request at the end of the run. They go to
`OTEL_EXPORTER_OTLP_LOGS_ENDPOINT`, or to `OTEL_EXPORTER_OTLP_ENDPOINT` + `/v1/logs`.
The `*_LOGS_HEADERS`, `*_LOGS_PROTOCOL` and `*_LOGS_COMPRESSION` variables work
the same way. If only `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` is set (as in Dagger),
the logs endpoint is derived from it by swapping `/v1/traces` for `/v1/logs`.
Captured logs are truncated at 8,192 characters and failure reports at 16,384.

Logs need no extra dependency: they are encoded with the OTLP protobuf
definitions that ship with `opentelemetry_exporter`. The experimental
`otel_log_handler` is not used because it puts every multi-line message on a
single line. To turn logs off:

```elixir
config :ex_unit_otel, logs: false
```
