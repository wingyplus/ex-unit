defmodule ExUnitOtel.Logs do
  @moduledoc false

  # Builds OTLP log records and exports them with the transport of the stable
  # `opentelemetry_exporter` package (which ships the OTLP logs protobuf).
  #
  # We do not use `otel_log_handler` from `opentelemetry_experimental`: its
  # encoder collapses every multi-line string body onto a single line, which
  # would mangle test failure reports and captured logs.

  require Record

  alias OpenTelemetry.Span

  Record.defrecordp(
    :span_ctx,
    Record.extract(:span_ctx, from_lib: "opentelemetry_api/include/opentelemetry.hrl")
  )

  @stdout 1
  @stderr 2

  @doc "Builds a log record attached to `span`, tagged with its stdio stream."
  def record(span, body, stream) when stream in [:stdout, :stderr] do
    now = :opentelemetry.timestamp_to_nano(:opentelemetry.timestamp())

    {severity, severity_text, stream_number} =
      case stream do
        :stdout -> {:SEVERITY_NUMBER_INFO, "INFO", @stdout}
        :stderr -> {:SEVERITY_NUMBER_ERROR, "ERROR", @stderr}
      end

    %{
      time_unix_nano: now,
      observed_time_unix_nano: now,
      severity_number: severity,
      severity_text: severity_text,
      body: %{value: {:string_value, body}},
      attributes: [%{key: "stdio.stream", value: %{value: {:int_value, stream_number}}}],
      dropped_attributes_count: 0,
      flags: span_ctx(span, :trace_flags),
      trace_id: <<Span.trace_id(span)::128>>,
      span_id: <<Span.span_id(span)::64>>
    }
  end

  @doc "Exports `records` (oldest first) in one request. Blocks until done."
  def export([]), do: :ok

  def export(records) do
    {:ok, exporter} = :otel_exporter_otlp.init(exporter_opts())

    try do
      send_request(exporter, request(records))
    after
      shutdown(exporter)
    end
  end

  defp request(records) do
    resource = :otel_resource_detector.get_resource()
    scope = :opentelemetry.get_application_scope(__MODULE__)

    %{
      resource_logs: [
        %{
          resource: %{
            attributes: :otel_otlp_common.to_attributes(:otel_resource.attributes(resource)),
            dropped_attributes_count: 0
          },
          scope_logs: [
            %{
              scope: :otel_otlp_common.to_instrumentation_scope_proto(scope),
              log_records: records
            }
          ]
        }
      ]
    }
  end

  defp send_request(%{protocol: :http_protobuf, endpoints: [endpoint | _]} = exporter, request) do
    address =
      :uri_string.normalize(%{
        scheme: endpoint.scheme,
        host: endpoint.host,
        port: endpoint.port,
        path: endpoint.path
      })

    body =
      :opentelemetry_exporter_logs_service_pb.encode_msg(request, :export_logs_service_request)

    :otel_exporter_otlp.export_http(
      address,
      exporter.headers,
      body,
      exporter.compression,
      Map.get(endpoint, :ssl_options, []),
      exporter.httpc_profile
    )
  end

  defp send_request(%{protocol: :grpc} = exporter, request) do
    :otel_exporter_otlp.export_grpc(
      :ctx.new(),
      :opentelemetry_logs_service,
      exporter.grpc_metadata,
      request,
      exporter.channel
    )
  end

  defp send_request(_exporter, _request), do: :error

  defp shutdown(%{channel_pid: pid}) when is_pid(pid), do: :grpcbox_channel.stop(pid)

  defp shutdown(%{httpc_profile: profile}) when is_atom(profile) and profile != nil,
    do: :inets.stop(:httpc, profile)

  defp shutdown(_exporter), do: :ok

  # Same resolution as the traces exporter, with the logs-specific variables.
  # Like pytest-otel, when only the traces endpoint/protocol is set, the logs
  # endpoint/protocol is derived from it.
  defp exporter_opts do
    :otel_exporter_otlp.merge_with_environment(
      [
        {~c"OTEL_EXPORTER_OTLP_ENDPOINT", :otlp_endpoint, :url},
        {~c"OTEL_EXPORTER_OTLP_LOGS_ENDPOINT", :otlp_logs_endpoint, :url},
        {~c"OTEL_EXPORTER_OTLP_HEADERS", :otlp_headers, :key_value_list},
        {~c"OTEL_EXPORTER_OTLP_LOGS_HEADERS", :otlp_logs_headers, :key_value_list},
        {~c"OTEL_EXPORTER_OTLP_PROTOCOL", :otlp_protocol, :otlp_protocol},
        {~c"OTEL_EXPORTER_OTLP_LOGS_PROTOCOL", :otlp_logs_protocol, :otlp_protocol},
        {~c"OTEL_EXPORTER_OTLP_COMPRESSION", :otlp_compression, :existing_atom},
        {~c"OTEL_EXPORTER_OTLP_LOGS_COMPRESSION", :otlp_logs_compression, :existing_atom},
        {~c"OTEL_EXPORTER_SSL_OPTIONS", :ssl_options, :key_value_list}
      ],
      app_env(),
      %{},
      :otlp_logs_endpoint,
      :otlp_logs_headers,
      :otlp_logs_protocol,
      :otlp_logs_compression,
      ~c"v1/logs"
    )
  end

  defp app_env do
    Application.get_all_env(:opentelemetry_exporter)
    |> put_derived(:otlp_logs_endpoint, derived_endpoint())
    |> put_derived(:otlp_logs_protocol, derived_protocol())
  end

  defp put_derived(env, _key, nil), do: env
  defp put_derived(env, key, value), do: Keyword.put_new(env, key, value)

  defp derived_endpoint do
    with nil <- env("OTEL_EXPORTER_OTLP_ENDPOINT"),
         nil <- env("OTEL_EXPORTER_OTLP_LOGS_ENDPOINT"),
         traces when is_binary(traces) <- env("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT") do
      String.replace_suffix(traces, "/v1/traces", "/v1/logs")
    else
      _ -> nil
    end
  end

  defp derived_protocol do
    with nil <- env("OTEL_EXPORTER_OTLP_LOGS_PROTOCOL"),
         nil <- env("OTEL_EXPORTER_OTLP_PROTOCOL") do
      case env("OTEL_EXPORTER_OTLP_TRACES_PROTOCOL") do
        "grpc" -> :grpc
        "http/protobuf" -> :http_protobuf
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  defp env(name) do
    case System.get_env(name) do
      "" -> nil
      value -> value
    end
  end
end
