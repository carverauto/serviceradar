defmodule ServiceRadarWebNGWeb.Components.StreamQueryModalComponentTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.Observability.StreamQueryModalComponent

  @moduletag :db_free

  test "renders top-layer dialog with SRQL query builder and applies edited queries" do
    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, myself: %Phoenix.LiveComponent.CID{cid: 1}}
    }

    {:ok, socket} =
      StreamQueryModalComponent.update(
        %{
          id: "alert-stream-query-modal",
          title: "Alert stream query",
          entity: "alerts",
          query: ~s|in:alerts status:"pending" time:last_7d sort:timestamp:desc|,
          current_scope: nil
        },
        socket
      )

    assert socket.assigns.builder_supported == true
    assert socket.assigns.builder_sync == true
    assert socket.assigns.builder["entity"] == "alerts"
    assert socket.assigns.builder["time"] == "last_7d"

    html =
      render_component(StreamQueryModalComponent,
        id: "alert-stream-query-modal",
        title: "Alert stream query",
        entity: "alerts",
        query: ~s|in:alerts status:"pending" time:last_7d sort:timestamp:desc|,
        current_scope: nil
      )

    assert html =~ ~s|phx-hook="DialogTopLayer"|
    assert html =~ ~s|data-role="stream-query-builder-modal"|
    assert html =~ "Apply to stream"

    {:noreply, socket} =
      StreamQueryModalComponent.handle_event(
        "srql_builder_change",
        %{"builder" => %{"time" => "last_24h", "entity" => "devices"}},
        socket
      )

    # Entity stays locked to alerts even if params attempt to switch it.
    assert socket.assigns.builder["entity"] == "alerts"
    assert socket.assigns.builder["time"] == "last_24h"
    assert socket.assigns.draft =~ "in:alerts"
    assert socket.assigns.draft =~ "time:last_24h"

    {:noreply, socket} = StreamQueryModalComponent.handle_event("srql_builder_run", %{}, socket)
    assert_received {:stream_query_applied, applied}
    assert applied =~ "in:alerts"
    assert applied =~ "time:last_24h"

    {:noreply, _socket} = StreamQueryModalComponent.handle_event("close", %{}, socket)
    assert_received :stream_query_modal_closed
  end
end
