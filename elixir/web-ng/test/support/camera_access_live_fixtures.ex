defmodule ServiceRadarWebNG.TestSupport.CameraAccessLiveFixtures do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Phoenix.LiveViewTest, only: [render: 1, render_async: 2]
  import ServiceRadarWebNG.TestSupport.WebTestEnv, only: [put_env!: 2]

  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.TestSupport.CameraRelaySessionManagerStub

  def create_relay_session!(camera, actor) do
    RelaySession.create_session!(
      %{
        camera_source_id: camera.id,
        stream_profile_id: camera.profile.id,
        agent_id: "agent-example",
        gateway_id: "gateway-example"
      },
      actor: actor
    )
  end

  def pause_relay_open do
    parent = self()

    put_env!(:camera_relay_session_manager_open_result, fn source_id, _profile_id, _opts ->
      send(parent, {:open_requested, source_id, self()})

      receive do
        {:answer, result} -> result
      end
    end)
  end

  def answer_relay_opens(openers) do
    for opener <- openers,
        do: send(opener, {:answer, {:ok, %RelaySession{id: Ecto.UUID.generate(), status: :opening}}})
  end

  # All dashboard panels share a sandbox connection. Use the dashboard
  # preview tests' bounded wait so the other panels can finish too.
  def render_dashboard(view), do: render_async(view, 10_000)

  def rows(query, scope) do
    assert {:ok, %{"results" => rows}} = SRQL.query(query, %{scope: scope})
    rows
  end

  def ids(query, scope), do: query |> rows(scope) |> Enum.map(& &1["id"]) |> Enum.sort()

  def total_cameras(html) do
    [_, total] = Regex.run(~r/Total Cameras\s*<\/span>\s*<strong>([^<]*)<\/strong>/s, html)
    total
  end

  def enable_topology! do
    put_env!(:god_view_enabled, true)
    put_env!(:camera_relay_poll_interval_ms, 600_000)
    previous_gate = System.get_env("SERVICERADAR_MIGRATIONS_GATE")
    System.put_env("SERVICERADAR_MIGRATIONS_GATE", "false")

    on_exit(fn ->
      if previous_gate,
        do: System.put_env("SERVICERADAR_MIGRATIONS_GATE", previous_gate),
        else: System.delete_env("SERVICERADAR_MIGRATIONS_GATE")
    end)
  end

  def slot_camera_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-testid='camera-multiview'] > article")
    |> Enum.map(fn slot ->
      case slot |> LazyHTML.query("a[id^='camera-multiview-tile-link-']") |> LazyHTML.attribute("id") do
        ["camera-multiview-tile-link-" <> id] -> id
        [] -> nil
      end
    end)
  end

  def camera_params(camera, label) do
    %{
      "camera_source_id" => camera.id,
      "stream_profile_id" => camera.profile.id,
      "device_uid" => camera.device_uid,
      "camera_label" => label
    }
  end

  # Records every relay the page asks for and answers with an opening session.
  def route_relays_to_stub do
    put_env!(:camera_relay_session_manager, CameraRelaySessionManagerStub)
    put_env!(:camera_relay_session_manager_test_pid, self())

    put_env!(:camera_relay_session_manager_open_result, fn _source_id, _profile_id, _opts ->
      {:ok, %RelaySession{id: Ecto.UUID.generate(), status: :opening}}
    end)
  end
end
