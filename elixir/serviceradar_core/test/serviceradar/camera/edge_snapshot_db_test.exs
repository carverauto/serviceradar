defmodule ServiceRadar.Camera.EdgeSnapshotDbTest do
  @moduledoc """
  The edge still request: one per camera whatever the number of viewers, and
  what its result leaves behind (OpenSpec `add-camera-walls-and-dashboard-catalog`,
  camera-walls "Cameras provide snapshot posters").
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.Test.CameraLifecycleFixtures

  alias ServiceRadar.AgentCommands.PersistenceWorker
  alias ServiceRadar.Camera.EdgeSnapshot
  alias ServiceRadar.Camera.Poster
  alias ServiceRadar.Camera.SnapshotPruneWorker
  alias ServiceRadar.Edge.AgentCommand
  alias ServiceRadar.TestSupport

  @moduletag :integration

  @now ~U[2026-12-01 12:00:00.000000Z]
  @jpeg <<0xFF, 0xD8, 0xFF, 0xE0, "synthetic-edge-still", 0xFF, 0xD9>>

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    uid = "sr:camera-edge-snapshot-#{unique()}"
    create_device!(uid)

    source =
      create_source!(uid, %{
        discovery_assignment_id: insert_plugin_assignment!("edge-snapshot-#{unique()}")
      })

    %{source: source}
  end

  test "many viewers cause one command, which names the camera and no secret", %{source: source} do
    assert {:none, "pending"} = poster(source, @now)
    assert_received {:dispatched, agent_id, "camera.capture_snapshot", payload, opts}
    assert agent_id == source.assigned_agent_id
    assert opts[:required_capability] == "camera_snapshot"

    assert payload == %{
             plugin_assignment_id: source.discovery_assignment_id,
             vendor_camera_id: source.vendor_camera_id
           }

    for second <- [0, 30, 59], do: poster(source, DateTime.shift(@now, second: second))
    refute_received {:dispatched, _, _, _, _}

    poster(source, DateTime.shift(@now, minute: 1))
    assert_received {:dispatched, _, _, _, _}
  end

  test "a still is cached, and the command row and its broadcast hold no image", %{source: source} do
    command = request!(source)
    broadcast = deliver!(command, true, %{"image_base64" => Base.encode64(@jpeg)})

    assert broadcast.payload == %{"image_bytes" => byte_size(@jpeg)}
    assert {:ok, row} = AgentCommand.get_by_id(command.id, actor: system_actor())
    assert row.status == :completed
    refute inspect(row.result_payload, limit: :infinity) =~ Base.encode64(@jpeg)

    assert {:ok, %{image: @jpeg, source: :cache}} = poster(source, DateTime.utc_now())
    refute_received {:dispatched, _, _, _, _}

    # Older than the freshness window: still shown while a newer one is fetched.
    assert {:ok, %{image: @jpeg}} = poster(source, DateTime.shift(DateTime.utc_now(), minute: 6))
    assert_received {:dispatched, _, _, _, _}
  end

  test "a failure keeps its class, never the agent's text, and is not retried at once", %{
    source: source
  } do
    command = request!(source)
    deliver!(command, false, %{"failure_class" => "authentication_failed"})

    assert {:none, "authentication_failed"} =
             poster(source, DateTime.shift(DateTime.utc_now(), minute: 4))

    refute_received {:dispatched, _, _, _, _}

    assert {%{success: false, payload: %{"failure_class" => "unknown"}}, nil} =
             EdgeSnapshot.split_result(%{
               command_type: "camera.capture_snapshot",
               success: false,
               payload: %{"failure_class" => "GET https://viewer:invented@192.0.2.10/"}
             })

    assert {%{success: false, payload: %{"failure_class" => "image_invalid"}}, nil} =
             EdgeSnapshot.split_result(%{
               command_type: "camera.capture_snapshot",
               success: true,
               payload: %{"image_base64" => Base.encode64("<html></html>")}
             })
  end

  test "the answer to a superseded request is dropped", %{source: source} do
    stale = request!(source)
    poster(source, DateTime.shift(@now, minute: 1))

    deliver!(stale, true, %{"image_base64" => Base.encode64(@jpeg)})
    assert {:none, "pending"} = poster(source, DateTime.shift(@now, second: 61))
  end

  test "an offline agent is reported and asked again after a minute", %{source: source} do
    offline = fn agent_id, _type, _payload, _opts -> {:error, {:agent_offline, agent_id}} end
    assert {:none, "agent_offline"} = Poster.fetch(source, now: @now, dispatch: offline)

    assert {:none, "agent_offline"} = poster(source, DateTime.shift(@now, second: 59))
    refute_received {:dispatched, _, _, _, _}
    poster(source, DateTime.shift(@now, minute: 1))
    assert_received {:dispatched, _, _, _, _}
  end

  test "a camera that is missing, or that no plugin can reach, is never asked", %{source: source} do
    missing = transition!(source, :mark_missing, %{changed_by: "sync-invented", at: @now})
    assert {:none, "camera_missing"} = poster(missing, @now)

    assert {:none, "snapshot_unsupported"} =
             poster(%{source | discovery_assignment_id: nil}, @now)

    refute_received {:dispatched, _, _, _, _}
  end

  test "pruning removes a still once it is too old to show", %{source: source} do
    source |> request!() |> deliver!(true, %{"image_base64" => Base.encode64(@jpeg)})
    now = DateTime.utc_now()

    assert :ok = SnapshotPruneWorker.prune(DateTime.shift(now, hour: 23))
    assert {:ok, %{image: @jpeg}} = poster(source, now)

    assert :ok = SnapshotPruneWorker.prune(DateTime.shift(now, hour: 25))
    assert {:none, "pending"} = poster(source, now)
  end

  defp poster(source, now), do: Poster.fetch(source, now: now, dispatch: dispatch_to(self()))

  defp dispatch_to(test_pid) do
    fn agent_id, type, payload, opts ->
      send(test_pid, {:dispatched, agent_id, type, payload, opts})
      {:ok, Ecto.UUID.generate()}
    end
  end

  # Requests a still and writes the command row the command bus would have.
  defp request!(source) do
    assert {:none, "pending"} = poster(source, @now)
    assert_received {:dispatched, agent_id, type, payload, opts}

    AgentCommand
    |> Ash.Changeset.for_create(
      :create,
      %{
        command_type: type,
        agent_id: agent_id,
        partition_id: "default",
        payload: payload,
        context: opts[:context],
        ttl_seconds: opts[:ttl_seconds]
      },
      actor: system_actor()
    )
    |> Ash.create!()
  end

  defp deliver!(command, success?, payload) do
    test_pid = self()

    state = %{
      actor: system_actor(),
      persisted_result_broadcaster: &send(test_pid, {:broadcast, &1}),
      cleanup_reconciler: fn _data -> :ok end,
      callback_result_coordinator: fn _data -> :ok end,
      secure_execution_result_coordinator: fn _data -> :ok end,
      result_coordination_dispatcher: fn _work -> :ok end,
      result_consumers: [],
      camera_snapshot_consumer: &EdgeSnapshot.handle_command_result/2
    }

    result = %{
      command_id: command.id,
      command_type: command.command_type,
      agent_id: command.agent_id,
      partition_id: command.partition_id,
      success: success?,
      message: "camera snapshot",
      payload: payload
    }

    assert {:noreply, ^state} = PersistenceWorker.handle_info({:command_result, result}, state)
    assert_received {:broadcast, broadcast}
    broadcast
  end
end
