defmodule ServiceRadarWebNGWeb.RequestTraceRedactionTest do
  @moduledoc "Recorded video is requested with a secret in the query string, so traces must not record it."
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 3]

  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadar.Telemetry.OtelSetup
  alias ServiceRadar.TestSupport.OtelSpanCapture
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free
  @moduletag :capture_log

  setup do
    start_supervised!(RateLimiter)
    handlers = handler_ids()
    on_exit(fn -> Enum.each(handler_ids() -- handlers, &:telemetry.detach/1) end)
    OtelSpanCapture.start!()
  end

  test "the span of a request names its route and not its query string" do
    OtelSetup.attach_instrumentations(instrumentations: [:phoenix])

    path = "/api/mobile/v1/media/cameras/00000000-0000-4000-8000-0000000000c1/playlist.m3u8"
    conn = build_conn(:get, path <> "?media_token=example-ticket", nil)

    server = %{conn: conn, telemetry_span_context: make_ref()}

    # Bandit reports each request itself, which a request through the router does not do.
    :telemetry.execute([:bandit, :request, :start], %{monotonic_time: 0}, server)

    answered =
      :serviceradar_web_ng
      |> :opentelemetry.get_tracer()
      |> :otel_tracer.with_span("request", %{}, fn _span -> Router.call(conn, Router.init([])) end)

    :telemetry.execute([:bandit, :request, :stop], %{duration: 1, resp_body_bytes: 1}, %{server | conn: answered})

    recorded = inspect(spans(), limit: :infinity, printable_limit: :infinity)
    assert recorded =~ "/api/mobile/v1/media/cameras/:camera_source_id/playlist.m3u8"
    refute recorded =~ "example-ticket"
  end

  # The exporter is synchronous, so every ended span is already here.
  defp spans do
    receive do
      {:span, span} -> [span | spans()]
    after
      0 -> []
    end
  end

  defp handler_ids, do: Enum.map(:telemetry.list_handlers([]), & &1.id)
end
