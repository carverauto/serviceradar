defmodule ServiceRadarWebNGWeb.EventLive.AnomalySummaryTimezoneTest do
  @moduledoc """
  The anomaly summary only receives its declared attributes. Render a loaded
  panel to catch a missing timezone or an accidental reference to current_scope.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.AsyncResult
  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.EventLive.Show

  @moduletag :db_free

  defmodule Panel do
    @moduledoc false
    use Phoenix.LiveComponent

    def render(assigns) do
      ~H"""
      <span id={@id}>{@panel_assigns.timezone}</span>
      """
    end
  end

  test "loaded anomaly panels render the viewer's time zone through the event summary" do
    user = %{
      id: "00000000-0000-4000-8000-000000000018",
      email: "viewer@example.test",
      role: :viewer,
      timezone: "America/Denver"
    }

    socket = %Socket{assigns: %{__changed__: %{}, flash: %{}, current_scope: %Scope{user: user}}}
    assert {:ok, mounted} = Show.mount(%{}, %{}, socket)
    ctx = %{metric_name: "temperature", series_key: "temperature", event_time: ~U[2026-01-01 12:00:00Z], severity: "high"}

    assigns =
      Map.merge(mounted.assigns, %{
        event_id: "sample-anomaly",
        event: %{"log_provider" => "anomaly_detection", "message" => "Temperature changed"},
        anomaly_context: ctx,
        measurement: AsyncResult.ok([%{plugin: Panel, title: "Temperature", assigns: %{}}])
      })

    html = render_component(&Show.render/1, assigns)

    assert html |> LazyHTML.from_fragment() |> LazyHTML.query("#event-anomaly-metric-0") |> LazyHTML.text() ==
             user.timezone
  end
end
