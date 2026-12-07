defmodule ExUnitOtelTest do
  # Not async: the tests share the global tracer provider and app env.
  use ExUnit.Case, async: false

  require Record

  @span_fields Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl")
  Record.defrecordp(:span, @span_fields)

  @traceparent "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"

  setup do
    {:ok, _} = Application.ensure_all_started(:opentelemetry)
    :otel_simple_processor.set_exporter(:otel_exporter_pid, self())
    Application.put_env(:ex_unit_otel, :enabled, true)
    # Only the logs test talks to an OTLP receiver.
    Application.put_env(:ex_unit_otel, :logs, false)
    # Keep the shared SDK running: this suite may itself run under ExUnitOtel.
    Application.put_env(:ex_unit_otel, :stop_sdk, false)
    set_env("TRACEPARENT", nil)

    on_exit(fn ->
      Application.delete_env(:ex_unit_otel, :enabled)
      Application.delete_env(:ex_unit_otel, :logs)
      Application.delete_env(:ex_unit_otel, :stop_sdk)
    end)
  end

  defmodule SampleTest do
  end

  test "exports session, module and test spans with results" do
    module = %ExUnit.TestModule{
      name: SampleTest,
      file: Path.expand("test/sample_test.exs"),
      tests: []
    }

    passed = test_struct(:"test passes", nil)
    failed = test_struct(:"test fails", {:failed, [failure()]})
    skipped = test_struct(:"test skipped", {:skipped, "not today"})
    excluded = test_struct(:"test excluded", {:excluded, "filtered"})

    run([
      {:suite_started, []},
      {:module_started, module},
      {:test_started, passed},
      {:test_finished, passed},
      {:test_started, failed},
      {:test_finished, failed},
      {:test_started, skipped},
      {:test_finished, skipped},
      {:test_started, excluded},
      {:test_finished, excluded},
      {:module_finished, %{module | tests: [passed, failed, skipped, excluded]}},
      {:suite_finished, %{run: 1, async: 0, load: nil}}
    ])

    spans = collect_spans()

    assert Enum.map(spans, &span(&1, :name)) |> Enum.sort() ==
             Enum.sort([
               "ExUnit",
               "ExUnitOtelTest.SampleTest",
               "test passes",
               "test fails",
               "test skipped"
             ])

    session = find(spans, "ExUnit")
    mod = find(spans, "ExUnitOtelTest.SampleTest")
    assert span(session, :parent_span_id) == :undefined
    assert span(mod, :parent_span_id) == span(session, :span_id)
    assert attrs(session)[:"test.suite.run.status"] == "failure"
    assert attrs(session)[:"dagger.io/ui.boundary"] == true
    assert attrs(mod)[:"test.suite.run.status"] == "failure"
    assert attrs(mod)[:"code.filepath"] == "test/sample_test.exs"

    for name <- ["test passes", "test fails", "test skipped"] do
      s = find(spans, name)
      assert span(s, :parent_span_id) == span(mod, :span_id)
      assert span(s, :trace_id) == span(session, :trace_id)
    end

    pass = find(spans, "test passes")
    assert attrs(pass)[:"test.case.result.status"] == "pass"
    assert attrs(pass)[:"test.case.name"] == "ExUnitOtelTest.SampleTest test passes"
    assert attrs(pass)[:"test.suite.name"] == "ExUnitOtelTest.SampleTest"
    assert attrs(pass)[:"code.lineno"] == 42
    assert {:status, :ok, _} = span(pass, :status)

    fail = find(spans, "test fails")
    assert attrs(fail)[:"test.case.result.status"] == "fail"
    assert {:status, :error, "test failed"} = span(fail, :status)
    [event] = :otel_events.list(span(fail, :events))
    assert {:event, _, :exception, event_attrs} = event
    event_attrs = :otel_attributes.map(event_attrs)
    assert event_attrs[:"exception.type"] == "ExUnit.AssertionError"
    assert event_attrs[:"exception.message"] =~ "boom"

    skip = find(spans, "test skipped")
    assert attrs(skip)[:"test.case.result.status"] == "skipped"
    assert attrs(skip)[:"test.case.skip_reason"] == "not today"
  end

  test "uses TRACEPARENT as the parent and skips the session span" do
    set_env("TRACEPARENT", @traceparent)

    module = %ExUnit.TestModule{
      name: SampleTest,
      file: Path.expand("test/sample_test.exs"),
      tests: []
    }

    passed = test_struct(:"test passes", nil)

    run([
      {:suite_started, []},
      {:module_started, module},
      {:test_started, passed},
      {:test_finished, passed},
      {:module_finished, %{module | tests: [passed]}},
      {:suite_finished, %{run: 1, async: 0, load: nil}}
    ])

    spans = collect_spans()
    assert length(spans) == 2
    mod = find(spans, "ExUnitOtelTest.SampleTest")
    assert span(mod, :trace_id) == 0x0AF7651916CD43DD8448EB211C80319C
    assert span(mod, :parent_span_id) == 0xB7AD6B7169203331
    assert attrs(mod)[:"test.suite.run.status"] == "success"
  end

  test "exports failure reports and captured logs as OTLP logs" do
    Application.put_env(:ex_unit_otel, :logs, true)
    port = start_receiver()
    set_env("OTEL_EXPORTER_OTLP_ENDPOINT", "http://127.0.0.1:#{port}")
    # A signal-specific endpoint wins over the generic one (Dagger sets both).
    set_env("OTEL_EXPORTER_OTLP_LOGS_ENDPOINT", "http://127.0.0.1:#{port}/v1/logs")

    module = %ExUnit.TestModule{name: SampleTest, file: Path.expand("test/sample_test.exs")}
    failed = test_struct(:"test fails", {:failed, [failure()]})
    failed = %{failed | logs: "[info] line one\n[info] line two\n"}
    passed = test_struct(:"test passes", nil)

    run([
      {:suite_started, []},
      {:module_started, module},
      {:test_started, failed},
      {:test_finished, failed},
      {:test_started, passed},
      {:test_finished, passed},
      {:module_finished, %{module | tests: [failed, passed]}},
      {:suite_finished, %{run: 1, async: 0, load: nil}}
    ])

    assert_receive {:otlp, "/v1/logs", body}, 5_000
    spans = collect_spans()
    fail_span = find(spans, "test fails")

    %{resource_logs: [%{scope_logs: [%{log_records: records}]}]} =
      :opentelemetry_exporter_logs_service_pb.decode_msg(body, :export_logs_service_request)

    assert [captured, report] = records

    for record <- records do
      assert record.trace_id == <<span(fail_span, :trace_id)::128>>
      assert record.span_id == <<span(fail_span, :span_id)::64>>
    end

    assert %{value: {:string_value, "[info] line one\n[info] line two\n"}} = captured.body
    assert [%{key: "stdio.stream", value: %{value: {:int_value, 1}}}] = captured.attributes

    # The report keeps its line breaks, unlike otel_log_handler's encoding.
    assert %{value: {:string_value, text}} = report.body
    assert text =~ "1) test fails (ExUnitOtelTest.SampleTest)\n"
    assert text =~ "\n"
    assert text =~ "boom"
    assert [%{key: "stdio.stream", value: %{value: {:int_value, 2}}}] = report.attributes
  end

  test "gives each parameter set of a parameterized module its own spans" do
    runs =
      for params <- [%{base: 2}, %{base: 10}] do
        module = %ExUnit.TestModule{
          name: SampleTest,
          file: Path.expand("test/sample_test.exs"),
          parameters: params
        }

        state = if params.base == 10, do: {:failed, [failure()]}, else: nil
        test = %{test_struct(:"test parses", state) | parameters: params}
        {module, test}
      end

    # Parameter sets may run concurrently, so interleave their events.
    run(
      [{:suite_started, []}] ++
        Enum.map(runs, fn {module, _} -> {:module_started, module} end) ++
        Enum.map(runs, fn {_, test} -> {:test_started, test} end) ++
        Enum.map(runs, fn {_, test} -> {:test_finished, test} end) ++
        Enum.map(runs, fn {module, test} -> {:module_finished, %{module | tests: [test]}} end) ++
        [{:suite_finished, %{run: 1, async: 0, load: nil}}]
    )

    spans = collect_spans()
    base2 = find(spans, "ExUnitOtelTest.SampleTest %{base: 2}")
    base10 = find(spans, "ExUnitOtelTest.SampleTest %{base: 10}")
    assert attrs(base2)[:"test.suite.run.status"] == "success"
    assert attrs(base10)[:"test.suite.run.status"] == "failure"
    assert attrs(base10)[:"test.case.parameters"] == "%{base: 10}"

    tests = Enum.filter(spans, &(span(&1, :name) == "test parses"))
    assert length(tests) == 2

    by_parent = Map.new(tests, &{span(&1, :parent_span_id), &1})
    passed = Map.fetch!(by_parent, span(base2, :span_id))
    failed = Map.fetch!(by_parent, span(base10, :span_id))

    assert attrs(passed)[:"test.case.result.status"] == "pass"
    assert attrs(failed)[:"test.case.result.status"] == "fail"

    assert attrs(failed)[:"test.case.name"] ==
             "ExUnitOtelTest.SampleTest %{base: 10} test parses"

    assert attrs(failed)[:"test.suite.name"] == "ExUnitOtelTest.SampleTest %{base: 10}"
    assert attrs(failed)[:"test.case.parameters"] == "%{base: 10}"
  end

  test "survives the SDK being stopped mid-run and warns once" do
    import ExUnit.CaptureIO

    first = test_struct(:"test first", nil)
    second = test_struct(:"test second", nil)
    {:ok, pid} = GenServer.start(ExUnitOtel, [])

    stderr =
      capture_io(:stderr, fn ->
        Enum.each(
          [{:suite_started, []}, {:test_started, first}, {:test_started, second}],
          &GenServer.cast(pid, &1)
        )

        :sys.get_state(pid)
        # A test stopping the SDK deletes the span table the open spans live in.
        Application.stop(:opentelemetry)
        GenServer.cast(pid, {:test_finished, first})
        GenServer.cast(pid, {:test_finished, second})
        :sys.get_state(pid)
      end)

    assert Process.alive?(pid)
    assert stderr =~ "ExUnitOtel: failed to handle :test_finished"
    assert length(String.split(stderr, "ExUnitOtel: failed")) == 2
    GenServer.stop(pid)
  end

  test "does nothing when disabled" do
    Application.put_env(:ex_unit_otel, :enabled, false)
    passed = test_struct(:"test passes", nil)

    run([
      {:suite_started, []},
      {:test_started, passed},
      {:test_finished, passed},
      {:suite_finished, %{run: 1, async: 0, load: nil}}
    ])

    assert collect_spans() == []
  end

  # Sets (or with nil, unsets) an env var for the current test only, restoring
  # the previous value afterwards: the suite may run under an outer ExUnitOtel
  # that reads the same OTEL_* variables.
  defp set_env(name, value) do
    previous = System.get_env(name)
    if value, do: System.put_env(name, value), else: System.delete_env(name)

    on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end

  defp run(events) do
    {:ok, pid} = GenServer.start_link(ExUnitOtel, [])
    Enum.each(events, &GenServer.cast(pid, &1))
    GenServer.stop(pid)
  end

  # A one-shot HTTP server that forwards the request path and body to the test.
  defp start_receiver do
    test = self()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listen)
      {path, body} = read_request(socket, "")
      :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n")
      send(test, {:otlp, path, body})
      :gen_tcp.close(socket)
    end)

    port
  end

  defp read_request(socket, acc) do
    with [head, body] <- :binary.split(acc, "\r\n\r\n"),
         [_, length] <- Regex.run(~r/content-length:\s*(\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      [_, path | _] = String.split(head, " ", parts: 3)
      {path, body}
    else
      _ ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
        read_request(socket, acc <> data)
    end
  end

  # This suite may itself run under ExUnitOtel (as in the Dagger module), and
  # that formatter's spans reach the pid exporter too. Keep only the traces
  # produced by the fake runs, which all contain the SampleTest module span.
  defp collect_spans do
    spans = receive_spans([])

    ours =
      for s <- spans,
          String.starts_with?(to_string(span(s, :name)), "ExUnitOtelTest.SampleTest"),
          into: MapSet.new(),
          do: span(s, :trace_id)

    Enum.filter(spans, &MapSet.member?(ours, span(&1, :trace_id)))
  end

  defp receive_spans(acc) do
    receive do
      {:span, s} -> receive_spans([s | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  defp find(spans, name), do: Enum.find(spans, &(span(&1, :name) == name))

  defp attrs(s), do: :otel_attributes.map(span(s, :attributes))

  defp test_struct(name, state) do
    %ExUnit.Test{
      name: name,
      description: to_string(name),
      module: SampleTest,
      state: state,
      tags: %{file: Path.expand("test/sample_test.exs"), line: 42}
    }
  end

  defp failure do
    {:error, %ExUnit.AssertionError{message: "boom"}, []}
  end
end
