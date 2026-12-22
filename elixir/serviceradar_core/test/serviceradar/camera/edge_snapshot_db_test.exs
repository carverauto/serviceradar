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
  alias ServiceRadar.Camera.Snapshot
  alias ServiceRadar.Camera.SnapshotPruneWorker
  alias ServiceRadar.Edge.AgentCommand
  alias ServiceRadar.TestSupport

  require Ash.Query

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
    assert_receive {:dispatched, agent_id, "camera.capture_snapshot", payload, opts}
    assert agent_id == source.assigned_agent_id
    assert opts[:required_capability] == "camera_snapshot"

    assert payload == %{
             plugin_assignment_id: source.discovery_assignment_id,
             vendor_camera_id: source.vendor_camera_id
           }

    for second <- [0, 30, 59], do: poster(source, DateTime.shift(@now, second: second))
    refute_received {:dispatched, _, _, _, _}

    poster(source, DateTime.shift(@now, minute: 1))
    assert_receive {:dispatched, _, _, _, _}
  end

  test "the still is returned while the agent has not yet taken the command", %{source: source} do
    source |> request!() |> deliver!(true, %{"image_base64" => Base.encode64(@jpeg)})
    test_pid = self()

    blocked = fn _agent_id, _type, _payload, _opts ->
      send(test_pid, {:dispatching, self()})

      receive do
        :release -> {:ok, Ecto.UUID.generate()}
      end
    end

    later = DateTime.shift(DateTime.utc_now(), minute: 6)
    assert {:ok, %{image: @jpeg}} = Poster.fetch(source, now: later, dispatch: blocked)

    assert_receive {:dispatching, task}
    ref = Process.monitor(task)
    send(task, :release)
    assert_receive {:DOWN, ^ref, :process, ^task, :normal}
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
    assert_receive {:dispatched, _, _, _, _}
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

  test "the answer to a superseded request changes nothing", %{source: source} do
    assert {:none, "pending"} = poster(source, @now)
    assert_receive {:dispatched, _, _, _, stale_opts}
    poster(source, DateTime.shift(@now, minute: 1))
    assert_receive {:dispatched, _, _, _, current_opts}

    current = snapshot!(source)
    assert current.request_id == current_opts[:context].request_id
    assert %{image: nil, captured_at: nil, failure_class: nil} = current

    source
    |> command_for(stale_opts)
    |> deliver!(true, %{"image_base64" => Base.encode64(@jpeg)})

    assert snapshot!(source) == current
    assert {:none, "pending"} = poster(source, DateTime.shift(@now, second: 61))

    source
    |> command_for(stale_opts)
    |> deliver!(false, %{"failure_class" => "authentication_failed"})

    assert snapshot!(source) == current
    assert {:none, "pending"} = poster(source, DateTime.shift(@now, second: 62))
    refute_received {:dispatched, _, _, _, _}
  end

  test "an offline agent is reported until it is asked again a minute later", %{
    source: source
  } do
    test_pid = self()

    offline = fn agent_id, _type, _payload, _opts ->
      send(test_pid, {:dispatching, self()})
      {:error, {:agent_offline, agent_id}}
    end

    assert {:none, "pending"} = Poster.fetch(source, now: @now, dispatch: offline)
    assert_receive {:dispatching, task}
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, _reason}

    assert {:none, "agent_offline"} = poster(source, DateTime.shift(@now, second: 59))
    refute_received {:dispatched, _, _, _, _}
    assert {:none, "pending"} = poster(source, DateTime.shift(@now, minute: 1))
    assert_receive {:dispatched, _, _, _, _}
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
    assert %{image: @jpeg} = snapshot!(source)
    assert {:ok, %{image: @jpeg}} = poster(source, now)

    assert :ok = SnapshotPruneWorker.prune(DateTime.shift(now, hour: 25))
    assert snapshot!(source) == nil
    assert {:none, "pending"} = poster(source, now)
  end

  test "pruning an old still keeps a running claim", %{source: source} do
    source |> request!() |> deliver!(true, %{"image_base64" => Base.encode64(@jpeg)})
    claimed_at = DateTime.shift(DateTime.utc_now(), hour: 25)

    assert {:none, "pending"} = poster(source, claimed_at)
    assert_receive {:dispatched, _, _, _, opts}
    claim = snapshot!(source)
    assert claim.request_id == opts[:context].request_id
    assert %{image: @jpeg} = claim

    assert :ok = SnapshotPruneWorker.prune(DateTime.shift(claimed_at, second: 1))

    assert snapshot!(source) == %{claim | image: nil, captured_at: nil}

    assert {:none, "pending"} = poster(source, DateTime.shift(claimed_at, second: 2))
    refute_received {:dispatched, _, _, _, _}

    deliver!(command_for(source, opts), true, %{"image_base64" => Base.encode64(@jpeg)})
    assert {:ok, %{image: @jpeg}} = poster(source, DateTime.utc_now())
  end

  defp snapshot!(source) do
    Snapshot
    |> Ash.Query.filter(camera_source_id == ^source.id)
    |> Ash.Query.select([:image, :captured_at, :request_id, :next_request_at, :failure_class])
    |> Ash.read_one!(actor: system_actor())
    |> case do
      nil -> nil
      row -> Map.take(row, [:image, :captured_at, :request_id, :next_request_at, :failure_class])
    end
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
    assert_receive {:dispatched, _agent_id, _type, _payload, opts}
    command_for(source, opts)
  end

  defp command_for(source, opts) do
    AgentCommand
    |> Ash.Changeset.for_create(
      :create,
      %{
        command_type: "camera.capture_snapshot",
        agent_id: source.assigned_agent_id,
        partition_id: "default",
        payload: %{
          plugin_assignment_id: source.discovery_assignment_id,
          vendor_camera_id: source.vendor_camera_id
        },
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
      camera_snapshot_consumer: &EdgeSnapshot.handle_command_result/3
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
