defmodule ServiceRadar.Test.CameraLifecycleFixtures do
  @moduledoc false
  # Invented camera inventory for camera lifecycle database tests. Every row is
  # written inside the caller's DataCase sandbox.

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Camera.SourceLifecycleEvent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo

  def system_actor, do: SystemActor.system(:camera_lifecycle_test)

  def unique, do: System.unique_integer([:positive])

  def create_device!(uid) do
    Device
    |> Ash.Changeset.for_create(
      :create,
      %{uid: uid, hostname: "cam-#{unique()}.example.com", type: "camera", type_id: 7},
      actor: system_actor()
    )
    |> Ash.create!()
  end

  def create_source!(device_uid, attrs \\ %{}) do
    %{
      device_uid: device_uid,
      vendor: "synthetic-nvr",
      vendor_camera_id: "cam-#{unique()}",
      display_name: "Gate camera",
      assigned_agent_id: "agent-invented"
    }
    |> Map.merge(attrs)
    |> Source.create_source!(actor: system_actor())
  end

  def soft_delete!(device_uid, reason, deleted_by \\ "user-invented") do
    {:ok, device} = Device.get_by_uid(device_uid, true, actor: system_actor())
    Device.soft_delete!(device, reason, deleted_by, actor: system_actor())
  end

  def reload!(%Source{id: id}), do: reload!(id)

  def reload!(id) when is_binary(id) do
    Ash.get!(Source, id, actor: system_actor(), load: [:lifecycle_state])
  end

  def device!(uid) do
    {:ok, device} = Device.get_by_uid(uid, true, actor: system_actor())
    device
  end

  def transition!(source, action, args) do
    source
    |> Ash.Changeset.for_update(action, args, actor: system_actor())
    |> Ash.update!()
  end

  def events(%Source{id: id}) do
    {:ok, events} = SourceLifecycleEvent.list_for_source(id, actor: system_actor())
    Enum.map(events, &{&1.from_state, &1.to_state, &1.reason, &1.actor})
  end

  # A plugin assignment row, so a source can carry a real discovery_assignment_id.
  def insert_plugin_assignment!(suffix) do
    plugin_id = "invented-camera-plugin-#{suffix}"
    package_name = "invented-camera-inventory-#{suffix}"

    Repo.query!("INSERT INTO platform.plugins (plugin_id, name) VALUES ($1, $1)", [plugin_id])

    %{rows: [[package_id]]} =
      Repo.query!(
        """
        INSERT INTO platform.plugin_packages (plugin_id, name, version, entrypoint, outputs)
        VALUES ($1, $2, '1.0.0', 'run_check', 'serviceradar.plugin_result.v1')
        RETURNING id
        """,
        [plugin_id, package_name]
      )

    %{rows: [[assignment_id]]} =
      Repo.query!(
        """
        INSERT INTO platform.plugin_assignments (agent_uid, plugin_package_id, plugin_id, partition_id)
        VALUES ($1, $2, $3, 'default')
        RETURNING id::text
        """,
        ["invented-agent-#{suffix}", package_id, plugin_id]
      )

    assignment_id
  end
end
