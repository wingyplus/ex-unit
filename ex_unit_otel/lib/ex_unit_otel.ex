defmodule ExUnitOtel do
  @moduledoc """
  An `ExUnit` formatter that exports a test run as an OpenTelemetry trace.

  Inspired by [pytest-otel](https://github.com/dagger/pytest/tree/main/pytest_otel).

  ## Usage

  Add the formatter next to the default CLI formatter in `test/test_helper.exs`:

      ExUnit.start(formatters: [ExUnit.CLIFormatter, ExUnitOtel])

  or pass it on the command line:

      mix test --formatter ExUnit.CLIFormatter --formatter ExUnitOtel

  The trace is exported with the `opentelemetry_exporter` application, so the
  standard `OTEL_EXPORTER_OTLP_*` environment variables apply. The formatter is
  only active when `OTEL_EXPORTER_OTLP_ENDPOINT` or
  `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` is set, or when it is forced on with:

      config :ex_unit_otel, enabled: true

  ## Trace shape

      ExUnit                         (session, only without TRACEPARENT)
      └── MyApp.SomeTest             (one span per test module)
          ├── test does a thing      (one span per test)
          └── test does another

  When the `TRACEPARENT` environment variable is set (as Dagger does), the
  session span is skipped and module spans become children of that parent span.

  ## Attributes

    * every span: `dagger.io/ui.boundary` = `true`
    * session: `test.suite.name`, `test.suite.run.status`
      (`success`, `failure` or `aborted`)
    * module: `test.suite.name`, `code.filepath`,
      `test.suite.run.status`
    * test: `test.case.name`, `test.suite.name`, `test.case.result.status`
      (`pass`, `fail` or `skipped`), `code.filepath`, `code.lineno`, and
      `test.case.parameters` for parameterized modules

  Failures set the span status to error and record an `exception` event.

  ## Logs

  Captured logs (`stdio.stream` 1) and failure reports (`stdio.stream` 2) are
  exported as OTLP log records attached to the test (or module) span. Disable
  with `config :ex_unit_otel, logs: false`.
  """

  use GenServer

  require OpenTelemetry.Tracer, as: Tracer

  alias OpenTelemetry.Span

  @ui_boundary :"dagger.io/ui.boundary"

  ## GenServer callbacks

  @impl true
  def init(_opts) do
    enabled? = enabled?() and start_sdk()

    state = %{
      enabled?: enabled?,
      parent_ctx: nil,
      session: nil,
      logs?: Application.get_env(:ex_unit_otel, :logs, true),
      # OTLP log records, newest first
      logs: [],
      # numbers failure reports like the CLI formatter does
      reports: 0,
      failures: 0,
      aborted?: false,
      warned?: false,
      # module key => {start time, file}, recorded until the module span is created
      module_starts: %{},
      # module key => span ctx
      modules: %{},
      # test key => span ctx
      tests: %{}
    }

    {:ok, state}
  end

  @impl true
  def handle_cast(_event, %{enabled?: false} = state), do: {:noreply, state}

  # A formatter crash fails the whole test run, so OpenTelemetry errors (for
  # example a test that stops the :opentelemetry application) are reported
  # once and otherwise ignored.
  def handle_cast(event, state) do
    handle_event(event, state)
  rescue
    exception -> {:noreply, report_error(state, event, :error, exception, __STACKTRACE__)}
  catch
    kind, reason -> {:noreply, report_error(state, event, kind, reason, __STACKTRACE__)}
  end

  defp report_error(%{warned?: true} = state, _event, _kind, _reason, _stacktrace), do: state

  defp report_error(state, event, kind, reason, stacktrace) do
    event_name = if is_tuple(event), do: elem(event, 0), else: event

    IO.warn(
      "ExUnitOtel: failed to handle #{inspect(event_name)}, the trace may be incomplete:\n" <>
        Exception.format(kind, reason, stacktrace),
      []
    )

    %{state | warned?: true}
  end

  defp handle_event({:suite_started, _opts}, state) do
    case traceparent_ctx() do
      nil ->
        session =
          Tracer.start_span(:otel_ctx.new(), "ExUnit", %{
            kind: :internal,
            attributes: %{
              @ui_boundary => true,
              "test.suite.name": suite_name(),
              "test.suite.run.status": "in_progress"
            }
          })

        {:noreply,
         %{
           state
           | parent_ctx: Tracer.set_current_span(:otel_ctx.new(), session),
             session: session
         }}

      ctx ->
        {:noreply, %{state | parent_ctx: ctx}}
    end
  end

  defp handle_event({:module_started, test_module}, state) do
    key = module_key(test_module)
    {:noreply, put_in(state.module_starts[key], {:opentelemetry.timestamp(), test_module.file})}
  end

  defp handle_event({:test_started, %ExUnit.Test{state: {:excluded, _}}}, state) do
    {:noreply, state}
  end

  defp handle_event({:test_started, %ExUnit.Test{} = test}, state) do
    {module_span, state} = ensure_module_span(state, test.module, parameters(test))

    attributes =
      %{
        @ui_boundary => true,
        "test.case.name": "#{module_name(test.module, parameters(test))} #{test.name}",
        "test.suite.name": module_name(test.module, parameters(test)),
        "code.filepath": relative_path(test.tags[:file]),
        "code.lineno": test.tags[:line] || 0
      }
      |> put_parameters(parameters(test))

    span =
      Tracer.start_span(
        Tracer.set_current_span(state.parent_ctx || :otel_ctx.new(), module_span),
        to_string(test.name),
        %{kind: :internal, attributes: attributes}
      )

    {:noreply, put_in(state.tests[test_key(test)], span)}
  end

  defp handle_event({:test_finished, %ExUnit.Test{} = test}, state) do
    case Map.pop(state.tests, test_key(test)) do
      {nil, _tests} ->
        {:noreply, state}

      {span, tests} ->
        state = add_test_logs(state, span, test)
        failed? = finish_test_span(span, test)
        failures = if failed?, do: state.failures + 1, else: state.failures
        {:noreply, %{state | tests: tests, failures: failures}}
    end
  end

  defp handle_event({:module_finished, test_module}, state) do
    key = module_key(test_module)

    state =
      case test_module.state do
        {:failed, _} ->
          elem(ensure_module_span(state, test_module.name, parameters(test_module)), 1)

        _ ->
          state
      end

    state = update_in(state.module_starts, &Map.delete(&1, key))

    case Map.pop(state.modules, key) do
      {nil, _} ->
        {:noreply, state}

      {span, modules} ->
        state = add_module_logs(state, span, test_module)
        finish_module_span(span, test_module)
        {:noreply, %{state | modules: modules}}
    end
  end

  defp handle_event(:max_failures_reached, state) do
    {:noreply, %{state | aborted?: true}}
  end

  defp handle_event({:sigquit, _current}, state) do
    state = %{state | aborted?: true}
    end_open_spans(state)
    {:noreply, finish_suite(state)}
  end

  defp handle_event({:suite_finished, _times_us}, state) do
    end_open_spans(state)
    {:noreply, finish_suite(state)}
  end

  defp handle_event(_event, state), do: {:noreply, state}

  ## Spans

  defp ensure_module_span(state, module, parameters) do
    key = {module, parameters}

    case state.modules do
      %{^key => span} ->
        {span, state}

      _ ->
        {start_time, file} =
          Map.get(state.module_starts, key, {:opentelemetry.timestamp(), nil})

        attributes =
          %{
            @ui_boundary => true,
            "test.suite.name": module_name(module, parameters),
            "test.suite.run.status": "in_progress",
            "code.filepath": relative_path(file)
          }
          |> put_parameters(parameters)

        span =
          Tracer.start_span(
            state.parent_ctx || :otel_ctx.new(),
            module_name(module, parameters),
            %{
              kind: :internal,
              start_time: start_time,
              attributes: attributes
            }
          )

        {span, put_in(state.modules[key], span)}
    end
  end

  defp finish_test_span(span, %ExUnit.Test{state: test_state}) do
    failed? =
      case test_state do
        nil ->
          Span.set_attribute(span, :"test.case.result.status", "pass")
          Span.set_status(span, OpenTelemetry.status(:ok))
          false

        {:skipped, reason} ->
          Span.set_attribute(span, :"test.case.result.status", "skipped")
          Span.set_attribute(span, :"test.case.skip_reason", to_string(reason))
          false

        {:failed, failures} ->
          Span.set_attribute(span, :"test.case.result.status", "fail")
          Enum.each(failures, &record_failure(span, &1))
          Span.set_status(span, OpenTelemetry.status(:error, "test failed"))
          true

        {:invalid, module} ->
          Span.set_attribute(span, :"test.case.result.status", "fail")

          Span.set_status(
            span,
            OpenTelemetry.status(:error, "setup_all failed for #{inspect(module.name)}")
          )

          true

        _other ->
          false
      end

    Span.end_span(span)
    failed?
  end

  defp finish_module_span(span, test_module) do
    case test_module.state do
      {:failed, failures} ->
        Enum.each(failures, &record_failure(span, &1))
        Span.set_attribute(span, :"test.suite.run.status", "failure")
        Span.set_status(span, OpenTelemetry.status(:error, "setup_all failed"))

      _ ->
        if module_failed?(test_module) do
          Span.set_attribute(span, :"test.suite.run.status", "failure")
          Span.set_status(span, OpenTelemetry.status(:error, "test module failed"))
        else
          Span.set_attribute(span, :"test.suite.run.status", "success")
          Span.set_status(span, OpenTelemetry.status(:ok))
        end
    end

    Span.end_span(span)
  end

  defp module_failed?(test_module) do
    Enum.any?(test_module.tests, fn
      %{state: {:failed, _}} -> true
      %{state: {:invalid, _}} -> true
      _ -> false
    end)
  end

  defp record_failure(span, {kind, reason, stacktrace}) do
    {type, message} =
      case kind do
        :error ->
          exception = Exception.normalize(:error, reason, stacktrace)
          {inspect(exception.__struct__), safe_message(exception)}

        {:EXIT, _pid} ->
          {"exit", inspect(reason)}

        kind ->
          {to_string(kind), inspect(reason)}
      end

    Span.add_event(span, :exception, %{
      "exception.type": type,
      "exception.message": message,
      "exception.stacktrace": Exception.format_stacktrace(stacktrace)
    })
  end

  defp safe_message(exception) do
    Exception.message(exception)
  rescue
    _ -> inspect(exception)
  end

  # Ends spans left open by an aborted run (max failures or SIGQUIT).
  defp end_open_spans(state) do
    for {_key, span} <- state.tests do
      Span.set_attribute(span, :"test.case.result.status", "fail")
      Span.set_status(span, OpenTelemetry.status(:error, "test run aborted"))
      Span.end_span(span)
    end

    for {_key, span} <- state.modules do
      Span.set_attribute(span, :"test.suite.run.status", "aborted")
      Span.set_status(span, OpenTelemetry.status(:error, "test run aborted"))
      Span.end_span(span)
    end
  end

  defp finish_suite(state) do
    if state.session do
      {status, otel_status} =
        cond do
          state.aborted? -> {"aborted", OpenTelemetry.status(:error, "test run aborted")}
          state.failures > 0 -> {"failure", OpenTelemetry.status(:error, "test run failed")}
          true -> {"success", OpenTelemetry.status(:ok)}
        end

      Span.set_attribute(state.session, :"test.suite.run.status", status)
      Span.set_status(state.session, otel_status)
      Span.end_span(state.session)
    end

    # Logs first: building the request needs the SDK's resource detector.
    ExUnitOtel.Logs.export(Enum.reverse(state.logs))
    flush()

    %{
      state
      | session: nil,
        tests: %{},
        modules: %{},
        module_starts: %{},
        logs: [],
        reports: 0,
        enabled?: false
    }
  end

  # The batch span processor does a blocking export of everything still queued
  # when it terminates, so stopping the SDK is the reliable way to flush before
  # the VM halts. `ExUnit` waits for formatters to finish before it exits.
  #
  # With `config :ex_unit_otel, stop_sdk: false` the SDK is left running, for
  # suites that still need it after the formatter is done; flushing is then up
  # to you.
  defp flush do
    if Application.get_env(:ex_unit_otel, :stop_sdk, true) do
      # Silence the "Application opentelemetry exited: :stopped" notice.
      :logger.set_module_level(:application_controller, :error)
      _ = Application.stop(:opentelemetry)
      :logger.unset_module_level(:application_controller)
    end

    :ok
  end

  ## Logs

  @max_log_chars 8_192
  @max_failure_chars 16_384

  # Captured logs (`@tag :capture_log` / `capture_log: true`) go to stdout and
  # the failure report, as printed by the CLI formatter, goes to stderr.
  defp add_test_logs(%{logs?: false} = state, _span, _test), do: state

  defp add_test_logs(state, span, test) do
    state = add_log(state, span, test.logs, :stdout, @max_log_chars)

    case test do
      %ExUnit.Test{state: {:failed, failures}} ->
        counter = state.reports + 1

        report =
          ExUnit.Formatter.format_test_failure(
            test,
            failures,
            counter,
            :infinity,
            &plain_formatter/2
          )

        %{add_log(state, span, report, :stderr, @max_failure_chars) | reports: counter}

      _ ->
        state
    end
  end

  defp add_module_logs(%{logs?: false} = state, _span, _test_module), do: state

  defp add_module_logs(state, span, %ExUnit.TestModule{state: {:failed, failures}} = module) do
    counter = state.reports + 1

    report =
      ExUnit.Formatter.format_test_all_failure(
        module,
        failures,
        counter,
        :infinity,
        &plain_formatter/2
      )

    %{add_log(state, span, report, :stderr, @max_failure_chars) | reports: counter}
  end

  defp add_module_logs(state, _span, _test_module), do: state

  defp plain_formatter(:diff_enabled?, _), do: false
  defp plain_formatter(_key, msg), do: msg

  defp add_log(state, _span, body, _stream, _limit) when body in [nil, ""], do: state

  defp add_log(state, span, body, stream, limit) do
    body =
      if String.length(body) > limit,
        do: String.slice(body, 0, limit) <> "\n... (truncated)\n",
        else: body

    %{state | logs: [ExUnitOtel.Logs.record(span, body, stream) | state.logs]}
  end

  ## Helpers

  # The SDK is already running when the project depends on it. When the
  # formatter is injected from outside the project (e.g. via ERL_LIBS, as the
  # Dagger module does), nothing has started it yet.
  defp start_sdk do
    with {:ok, _} <- Application.ensure_all_started(:opentelemetry_exporter),
         {:ok, _} <- Application.ensure_all_started(:opentelemetry) do
      true
    else
      {:error, reason} ->
        IO.warn(
          "ExUnitOtel: could not start OpenTelemetry, tracing is disabled: #{inspect(reason)}"
        )

        false
    end
  end

  defp enabled? do
    case Application.fetch_env(:ex_unit_otel, :enabled) do
      {:ok, enabled} ->
        enabled

      :error ->
        Enum.any?(
          ["OTEL_EXPORTER_OTLP_ENDPOINT", "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"],
          &(System.get_env(&1, "") != "")
        )
    end
  end

  @doc false
  def traceparent_ctx(traceparent \\ System.get_env("TRACEPARENT")) do
    case traceparent do
      tp when tp in [nil, ""] ->
        nil

      tp ->
        ctx =
          :otel_propagator_text_map.extract_to(
            :otel_ctx.new(),
            :otel_propagator_trace_context,
            [{"traceparent", tp}]
          )

        if Span.is_valid(Tracer.current_span_ctx(ctx)), do: ctx
    end
  end

  defp suite_name do
    if Code.ensure_loaded?(Mix.Project) and Mix.Project.get() do
      to_string(Mix.Project.config()[:app])
    else
      Path.basename(File.cwd!())
    end
  end

  defp relative_path(nil), do: ""
  defp relative_path(path), do: Path.relative_to_cwd(path)

  defp put_parameters(attributes, parameters) when parameters == %{}, do: attributes

  defp put_parameters(attributes, parameters),
    do: Map.put(attributes, :"test.case.parameters", inspect(parameters))

  # A parameterized module runs once per parameter set, so the parameters are
  # part of its name (as the CLI formatter shows them), keeping the module
  # spans and test case names of each run distinct.
  defp module_name(module, parameters) when parameters == %{}, do: inspect(module)
  defp module_name(module, parameters), do: "#{inspect(module)} #{inspect(parameters)}"

  # `:parameters` exists on ExUnit structs since Elixir 1.18.
  defp parameters(struct), do: Map.get(struct, :parameters, %{})

  defp module_key(test_module), do: {test_module.name, parameters(test_module)}

  defp test_key(test), do: {test.module, test.name, parameters(test)}
end
