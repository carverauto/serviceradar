defmodule ServiceRadar.TestSupport.DeviceCorrelationFixtures do
  @moduledoc false

  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo

  def insert_workload_identity!(partition, attrs) do
    Repo.query!(
      """
      INSERT INTO platform.workload_identity_current (
        observed_at,
        inserted_at,
        updated_at,
        partition,
        agent_id,
        gateway_id,
        container_id,
        pod_uid,
        pod_namespace,
        pod_name,
        container_name,
        image,
        runtime_source,
        confidence,
        identity
      )
      VALUES (
        now(),
        now(),
        now(),
        $1,
        $2,
        'gateway-test',
        $3,
        $4,
        $5,
        $6,
        $7,
        'registry.example/app:latest',
        'Containerd',
        'High',
        '{}'::jsonb
      )
      """,
      [
        partition,
        Keyword.fetch!(attrs, :agent_id),
        Keyword.fetch!(attrs, :container_id),
        Keyword.get(attrs, :pod_uid),
        Keyword.get(attrs, :pod_namespace),
        Keyword.get(attrs, :pod_name),
        Keyword.get(attrs, :container_name, "app")
      ]
    )
  end

  def create_device!(actor, uid, overrides \\ []) do
    now = DateTime.utc_now()

    attrs =
      Map.merge(
        %{
          uid: uid,
          hostname: "#{uid}.local",
          type_id: 0,
          is_available: true,
          first_seen_time: now,
          last_seen_time: now
        },
        Map.new(overrides)
      )

    Device
    |> Ash.Changeset.for_create(:create, attrs, actor: actor)
    |> Ash.create!(actor: actor)
  end

  def create_agent!(actor, agent_id, device_uid) do
    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{
        uid: agent_id,
        name: agent_id,
        type_id: 0,
        device_uid: device_uid,
        capabilities: ["trivy", "falco"]
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end
end
