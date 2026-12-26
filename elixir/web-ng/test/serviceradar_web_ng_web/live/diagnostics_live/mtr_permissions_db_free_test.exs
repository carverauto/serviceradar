defmodule ServiceRadarWebNGWeb.DiagnosticsLive.MtrPermissionsDbFreeTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.DeviceLive.CameraComponents
  alias ServiceRadarWebNGWeb.DiagnosticsLive.Mtr.Bulk
  alias ServiceRadarWebNGWeb.DiagnosticsLive.Mtr.View.TraceTable
  alias ServiceRadarWebNGWeb.NodeLive

  @moduletag :db_free

  test "MTR diagnostics trace table hides run-again without scans.execute and shows it with scans.execute" do
    traces = [
      %{
        "id" => "trace-1",
        "time" => ~U[2026-08-30 12:00:00Z],
        "target" => "192.0.2.10",
        "target_ip" => "192.0.2.10",
        "target_reached" => true,
        "total_hops" => 3,
        "protocol" => "icmp",
        "agent_id" => "agent-01"
      }
    ]

    for can_run <- [true, false] do
      html =
        render_component(&TraceTable.render/1,
          traces: traces,
          pending_jobs: [],
          filter_target: "",
          filter_agent: "",
          can_run_mtr: can_run
        )

      assert html =~ ~s(phx-click="run_again") == can_run
    end
  end

  test "bulk MTR target resolution refuses SRQL entities the caller may not read" do
    operator_scope = %Scope{
      user: %{id: "00000000-0000-4000-8000-000000000010"},
      permissions: MapSet.new(["devices.view", "scans.execute"])
    }

    for query <- ["in:cases", "192.0.2.10 in:cases", "IN:cases", "in:devices in:cases"] do
      assert {:error, :forbidden} =
               Bulk.targets_from_params(%{"target_query" => query}, 10, operator_scope)
    end
  end

  test "cluster node detail mount redirects without settings.view and mounts with settings.view" do
    viewer_socket = %Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        current_scope: %Scope{
          user: %{id: "00000000-0000-4000-8000-000000000011"},
          permissions: MapSet.new(["devices.view"])
        }
      }
    }

    assert {:ok, redirected} = NodeLive.Show.mount(%{}, %{}, viewer_socket)
    assert redirected.redirected == {:live, :redirect, %{kind: :push, to: "/settings/profile"}}
    assert redirected.assigns.flash["error"] == "You do not have access to Settings"

    operator_socket = %Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        current_scope: %Scope{
          user: %{id: "00000000-0000-4000-8000-000000000012"},
          permissions: MapSet.new(["settings.view"])
        }
      }
    }

    assert {:ok, mounted} = NodeLive.Show.mount(%{}, %{}, operator_socket)
    assert mounted.redirected == nil
    assert mounted.assigns.page_title == "Node Details"
  end

  test "device camera streams render Open Relay without a Skip TLS Verify override button for rtsps profiles" do
    source = %{
      id: "11111111-1111-4111-8111-111111111111",
      display_name: "Front Gate Camera",
      vendor: "unifi_protect",
      availability_status: "available",
      assigned_agent_id: "agent-01",
      assigned_gateway_id: "gateway-01",
      stream_profiles: [
        %{
          id: "22222222-2222-4222-8222-222222222222",
          profile_name: "High",
          source_scheme: "rtsps",
          relay_eligible: true,
          rtsp_transport: "tcp",
          codec_hint: "h264",
          container_hint: "annexb"
        }
      ]
    }

    html = render_component(&CameraComponents.camera_streams_section/1, camera_sources: [source])

    assert html =~ "Open Relay"
    refute html =~ "Skip TLS Verify"
    refute html =~ "insecure_skip_verify"
  end
end
