defmodule ServiceRadar.TestSupport.SNMPCompilerFixtures do
  @moduledoc false

  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPOIDTemplate
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  def scope_profile(actor, name, agents, query) do
    SNMPProfile
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Synthetic #{name}",
        enabled: true,
        agent_ids: agents,
        target_query: query
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  def create_read_failure_template(name, actor) do
    SNMPOIDTemplate
    |> Ash.Changeset.for_create(:create, %{
      name: name,
      vendor: "custom",
      category: "interface",
      oids: [
        %{
          oid: ".1.3.6.1.2.1.2.2.1.10.1",
          name: "ifInOctets",
          data_type: "counter",
          scale: 1.0,
          delta: true
        }
      ]
    })
    |> Ash.create(actor: actor)
  end

  def set_profile_as_default(profile, actor) do
    profile
    |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
    |> Ash.update(actor: actor)
  end

  def create_default_profile(actor, opts) do
    agent_ids = Keyword.get(opts, :agent_ids, [])

    {:ok, profile} =
      SNMPProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Agent Gating Profile #{System.unique_integer([:positive])}",
          is_default: false,
          enabled: true,
          agent_ids: agent_ids
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, profile} =
      profile
      |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
      |> Ash.update(actor: actor)

    profile
  end

  def discovered_port(host, hostname, metrics, actor) do
    device = explicit_device(host, hostname, actor)

    Interface
    |> Ash.Changeset.for_create(:create, %{
      timestamp: DateTime.truncate(DateTime.utc_now(), :second),
      device_id: device.uid,
      interface_uid: "ifindex:7",
      if_index: 7,
      device_ip: host,
      available_metrics: metrics
    })
    |> Ash.create!(actor: actor)

    device
  end

  # Targeted above every other profile, so which one is the default does not matter.
  def interface_selection_profile(devices, agent_id, unique, actor) do
    uids = Enum.map_join(devices, ",", &inspect(&1.uid))

    SNMPProfile
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Synthetic interface selections #{unique}",
        agent_ids: [agent_id],
        priority: 1_000_000,
        target_query: "in:devices uid:(#{uids})"
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  def explicit_device(host, hostname, actor) do
    Device
    |> Ash.Changeset.for_create(:create, %{
      uid: "sr:" <> Ecto.UUID.generate(),
      hostname: hostname,
      ip: host
    })
    |> Ash.create!(actor: actor)
  end

  def explicit_target(profile, name, host, attrs, actor) do
    target =
      SNMPTarget
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{snmp_profile_id: profile.id, name: name, host: host, port: 161, version: :v2c},
          attrs
        ),
        actor: actor
      )
      |> Ash.create!(actor: actor)

    poll_uptime(target, actor)
    target
  end

  def poll_uptime(target, actor) do
    SNMPOIDConfig
    |> Ash.Changeset.for_create(
      :create,
      %{snmp_target_id: target.id, oid: ".1.3.6.1.2.1.1.3.0", name: "sysUpTime"},
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  def create_gateway_profile(gateway_id, actor, attrs \\ %{}) do
    gateway_id |> gateway_profile_changeset(actor, attrs) |> Ash.create!(actor: actor)
  end

  def gateway_profile_changeset(gateway_id, actor, attrs) do
    unique = System.unique_integer([:positive])
    {:ok, template} = create_read_failure_template("Template #{gateway_id} #{unique}", actor)

    Ash.Changeset.for_create(
      SNMPProfile,
      :create,
      Map.merge(
        %{
          name: "Profile #{gateway_id}",
          poll_interval: 60,
          timeout: 5,
          retries: 3,
          enabled: true,
          target_query: ~s(in:devices gateway_id:"#{gateway_id}"),
          oid_template_ids: [template.id],
          version: :v2c,
          community: "public"
        },
        attrs
      )
    )
  end

  def create_snmp_secret(name, payload, actor) do
    NetworkCredentialSecret
    |> Ash.Changeset.for_create(
      :create,
      %{name: name, provider: "snmp", credential_kind: :opaque, secret_payload: payload},
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  def create_gateway_device(actor, gateway_id, attrs \\ %{}) do
    Device
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          uid: "sr:" <> Ecto.UUID.generate(),
          hostname: "host-#{System.unique_integer([:positive])}.example.com",
          ip: ServiceRadar.TestSupport.unique_device_ip(),
          gateway_id: gateway_id,
          partition: "default"
        },
        attrs
      )
    )
    |> Ash.create!(actor: actor)
  end

  # Counts the queries the calling process issues while `fun` runs.
  def counting_queries(fun) do
    handler = "snmp-compiler-queries-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:service_radar, :repo, :query],
        fn _event, _measurements, _metadata, _config ->
          if self() == test_pid, do: send(test_pid, :repo_query)
        end,
        nil
      )

    try do
      result = fun.()
      {drain_queries(0), result}
    after
      :telemetry.detach(handler)
    end
  end

  defp drain_queries(count) do
    receive do
      :repo_query -> drain_queries(count + 1)
    after
      0 -> count
    end
  end
end
