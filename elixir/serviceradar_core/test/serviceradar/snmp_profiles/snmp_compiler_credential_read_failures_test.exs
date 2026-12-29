defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerCredentialReadFailuresTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.AgentConfig.ConfigServer
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceSNMPCredential
  alias ServiceRadar.Repo
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  describe "a read that fails during compile" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      ConfigServer.invalidate(:snmp)
      actor = SystemActor.system(:test)
      {:ok, actor: actor}
    end

    @tag :integration
    test "a failed broker secret read is not cached, so the previous config survives", %{
      actor: actor
    } do
      agent_id = "agent-#{System.unique_integer([:positive])}"
      unique = System.unique_integer([:positive])
      host = "192.0.2.#{rem(unique, 250) + 1}"

      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      {:ok, secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Broker outage #{unique}",
            provider: "snmp",
            credential_kind: :opaque,
            secret_payload: "broker-public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Broker outage profile #{unique}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            enabled: true,
            target_query: ~s(in:devices hostname:"missing-#{unique}"),
            version: :v2c
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} = set_profile_as_default(profile, actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "BrokeredRouter#{unique}",
            host: host,
            port: 161,
            version: :v2c,
            credential_secret_id: secret.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_target_id: target.id,
            oid: ".1.3.6.1.2.1.1.5.0",
            name: "sysName",
            data_type: :string
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      get_opts = [actor: actor, agent_id: agent_id]

      {:ok, good_entry} = ConfigServer.get_config(:snmp, "default", agent_id, get_opts)
      assert [%{"host" => ^host, "community" => "broker-public"}] = good_entry.config["targets"]

      ConfigServer.invalidate(:snmp)

      Repo.query!(
        "ALTER TABLE platform.network_credential_secrets RENAME TO _network_credential_secrets_hidden"
      )

      try do
        assert {:error, _} = ConfigServer.get_config(:snmp, "default", agent_id, get_opts)
      after
        Repo.query!(
          "ALTER TABLE platform._network_credential_secrets_hidden RENAME TO network_credential_secrets"
        )
      end

      {:ok, recovered} = ConfigServer.get_config(:snmp, "default", agent_id, get_opts)
      assert [%{"host" => ^host, "community" => "broker-public"}] = recovered.config["targets"]
    end

    @tag :integration
    test "a failed device override read does not fall through to the target's own community",
         %{actor: actor} do
      unique = System.unique_integer([:positive])
      host = "198.51.100.#{rem(unique, 200) + 1}"
      device_uid = "sr:" <> Ecto.UUID.generate()

      Repo.query!("TRUNCATE TABLE platform.snmp_profiles CASCADE")

      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: device_uid,
            hostname: "broker-host-#{unique}",
            ip: host,
            type_id: 10,
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Host override #{unique}",
            provider: "snmp",
            credential_kind: :opaque,
            secret_payload: "override-secret"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _override} =
        DeviceSNMPCredential
        |> Ash.Changeset.for_create(
          :create,
          %{
            device_id: device_uid,
            version: :v2c,
            credential_secret_id: secret.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Host override profile #{unique}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            enabled: true,
            target_query: ~s(in:devices hostname:"missing-host-#{unique}"),
            version: :v2c
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} = set_profile_as_default(profile, actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "LocalRouter#{unique}",
            host: host,
            port: 161,
            version: :v2c,
            community: "target-local"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_target_id: target.id,
            oid: ".1.3.6.1.2.1.1.5.0",
            name: "sysName",
            data_type: :string
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      assert {:ok, %{"targets" => [%{"community" => "override-secret"}]}} =
               SNMPCompiler.compile("default", nil, actor: actor)

      Repo.query!(
        "ALTER TABLE platform.network_credential_secrets RENAME TO _network_credential_secrets_hidden"
      )

      try do
        assert {:error, {:credential_resolution_failed, _}} =
                 SNMPCompiler.compile("default", nil, actor: actor)
      after
        Repo.query!(
          "ALTER TABLE platform._network_credential_secrets_hidden RENAME TO network_credential_secrets"
        )
      end

      assert {:ok, %{"targets" => [%{"community" => "override-secret"}]}} =
               SNMPCompiler.compile("default", nil, actor: actor)
    end
  end
end
