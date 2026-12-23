defmodule ServiceRadar.Test.CameraPtzFixtures do
  @moduledoc false
  # A camera control session without a database or an agent: an invented camera
  # and operators, and a stand-in for the agent's control stream that reports each
  # frame to the test as `{:frame, request}`. Audit rows arrive as `{:audit, row}`.

  import ExUnit.Assertions

  alias Monitoring.CameraPtzEvent
  alias Monitoring.CameraPtzOpened
  alias ServiceRadar.Camera.Access
  alias ServiceRadar.Camera.PtzPubSub
  alias ServiceRadar.Camera.PtzSession
  alias ServiceRadar.Camera.PtzTarget
  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache

  defmodule ControlStream do
    @moduledoc false
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    @impl true
    def init(test_pid), do: {:ok, %{test_pid: test_pid, session_id: nil}}

    @impl true
    def handle_call({:send_camera_ptz_request, request}, _from, state) do
      send(state.test_pid, {:frame, request})
      {:reply, :ok, %{state | session_id: request.session_id}}
    end

    def handle_call(:session_id, _from, state), do: {:reply, state.session_id, state}
  end

  def view, do: Access.view_permission()
  def ptz, do: Access.ptz_permission()

  def target do
    n = System.unique_integer([:positive])

    %PtzTarget{
      camera_source_id: Ecto.UUID.generate(),
      agent_id: "agent-example",
      plugin_assignment_id: "assignment-#{n}",
      vendor_camera_id: "camera-#{n}",
      ptz_capabilities: %{"pan_tilt" => true, "zoom" => true, "presets" => true},
      device_group_ids: ["group-#{n}"]
    }
  end

  # `permissions` are held fleet-wide, `grants` through device groups.
  def operator!(id, name, permissions \\ [view(), ptz()], grants \\ %{}) do
    if !Process.whereis(Cache), do: ExUnit.Callbacks.start_supervised!(Cache)

    Cache.put(id, %AuthorizationContext{
      permissions: MapSet.new(permissions),
      device_group_ids: grants
    })

    ExUnit.Callbacks.on_exit(fn -> Cache.invalidate(id) end)
    %{id: id, role: :viewer, display_name: name, permissions: permissions}
  end

  def control_stream! do
    ExUnit.Callbacks.start_supervised!({ControlStream, self()},
      id: make_ref(),
      restart: :temporary
    )
  end

  def open(ctx, opts \\ [], test_pid \\ self()) do
    defaults = [
      load_target: fn _id -> {:ok, ctx.target} end,
      find_control_session: fn _agent_id -> {:ok, ctx.stream} end,
      record_audit: fn row ->
        send(test_pid, {:audit, row})
        {:ok, row}
      end
    ]

    PtzSession.open(
      %{actor: ctx.operator},
      ctx.target.camera_source_id,
      Keyword.merge(defaults, opts)
    )
  end

  def open!(ctx, opts \\ []) do
    assert {:ok, session} = open(ctx, opts)
    session
  end

  # A session the agent has opened, with that exchange already received.
  def opened!(ctx, opts \\ []) do
    session = open!(ctx, opts)
    next_action(:open)
    agent_event(ctx, 1, {:opened, %CameraPtzOpened{}})
    assert_receive {:camera_ptz, _id, {:opened, _opened}}
    session
  end

  def move(hold_id, speeds),
    do: Map.merge(%{hold_id: hold_id, pan: 0, tilt: 0, zoom: 0}, Map.new(speeds))

  def next_action do
    assert_receive {:frame, %{action: action}}
    action
  end

  def next_action(kind) do
    assert {^kind, action} = next_action()
    action
  end

  def agent_event(ctx, seq, event) do
    session_id = GenServer.call(ctx.stream, :session_id)
    :ok = PtzPubSub.broadcast_event(event(session_id, seq, event), ctx.stream)
  end

  def event(session_id, seq, event),
    do: %CameraPtzEvent{session_id: session_id, seq: seq, event: event}
end
