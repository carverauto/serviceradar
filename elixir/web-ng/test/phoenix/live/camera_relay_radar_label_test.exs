defmodule ServiceRadarWebNGWeb.CameraRelayRadarLabelTest do
  use ExUnit.Case, async: false

  alias Phoenix.HTML.Safe
  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.CameraRelayLive.Index

  @moduletag :db_free
  @user_id "00000000-0000-4000-8000-0000000008b1"

  test "a radar's live and ended relay sessions are labelled Radar, a camera's are not" do
    unloaded = Map.put(session("unloaded", nil), :camera_source, %Ash.NotLoaded{field: :camera_source})
    sessions = [session("radar", :radar), session("camera", :camera), session("gone", nil), unloaded]

    for list <- [:active_sessions, :terminal_sessions] do
      labels =
        list
        |> render_page(sessions)
        |> LazyHTML.query("[data-role='camera-radar-badge']")

      assert Enum.count(labels) == 1, "#{list}"
    end
  end

  defp render_page(list, sessions) do
    socket = %Socket{
      endpoint: ServiceRadarWebNGWeb.Endpoint,
      router: ServiceRadarWebNGWeb.Router,
      assigns: %{__changed__: %{}, flash: %{}, live_action: :index, current_scope: scope()}
    }

    {:ok, mounted} = Index.mount(%{}, %{}, socket)

    mounted.assigns
    |> Map.put(list, sessions)
    |> Index.render()
    |> Safe.to_iodata()
    |> IO.iodata_to_binary()
    |> LazyHTML.from_fragment()
  end

  # The cached authorization context keeps the page's permission checks off the database.
  defp scope do
    permissions = MapSet.new(["devices.cameras.view"])
    if !Process.whereis(Cache), do: start_supervised!(Cache)
    Cache.put(@user_id, %AuthorizationContext{permissions: permissions})
    on_exit(fn -> if Process.whereis(Cache), do: Cache.invalidate(@user_id) end)

    %Scope{
      user: %{id: @user_id, email: "relays@example.test", role: :viewer, timezone: "Etc/UTC"},
      permissions: permissions
    }
  end

  defp session(id, kind) do
    %{
      id: "session-#{id}",
      camera_source_id: "camera-#{id}",
      stream_profile_id: "profile-#{id}",
      camera_source: kind && %{display_name: "Yard", sensor_kind: kind},
      agent_id: "agent-invented",
      gateway_id: "gateway-invented",
      status: :active,
      closed_at: nil,
      updated_at: ~U[2026-03-02 09:00:00Z]
    }
  end
end
