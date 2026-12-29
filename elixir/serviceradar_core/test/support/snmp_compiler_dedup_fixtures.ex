defmodule ServiceRadar.TestSupport.SNMPCompilerDedupFixtures do
  @moduledoc false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.SNMPProfiles.SNMPOIDTemplate
  alias ServiceRadar.SNMPProfiles.SNMPProfile

  def setup_dedup do
    ServiceRadar.TestSupport.start_core!()
    actor = SystemActor.system(:snmp_dedup_test)
    unique = System.unique_integer([:positive])
    partition = "snmp-dedup-#{unique}"
    Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

    {:ok, template} =
      SNMPOIDTemplate
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Dedup Template #{unique}",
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
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, actor: actor, unique: unique, partition: partition, template: template}
  end

  def create_dedup_device(actor, attrs) do
    now = DateTime.utc_now()

    Device
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{created_time: now, modified_time: now}, attrs),
      actor: actor
    )
    |> Ash.create(actor: actor)
  end

  def create_dedup_profile(actor, attrs) do
    SNMPProfile
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          poll_interval: 60,
          timeout: 5,
          retries: 3,
          enabled: true,
          version: :v2c,
          community: "public"
        },
        attrs
      ),
      actor: actor
    )
    |> Ash.create(actor: actor)
  end

  def create_agent_snmp_rule!(actor, name, agent_id, vendor, secret, attrs \\ %{}) do
    NetworkCredentialRule
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          name: name,
          provider: "snmp",
          auth_method: :community,
          purpose: "snmp_monitoring",
          target_query: ~s(in:devices vendor_name:"#{vendor}"),
          scope_type: :agent,
          scope_value: agent_id,
          secret_id: secret.id
        },
        attrs
      ),
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  def hash_ordered_agents(prefix, key) do
    pool = Enum.sort(["#{prefix}-x", "#{prefix}-y"])
    winner = SNMPCompiler.target_owner_agent(key, nil, pool)
    {winner, hd(pool -- [winner])}
  end
end
