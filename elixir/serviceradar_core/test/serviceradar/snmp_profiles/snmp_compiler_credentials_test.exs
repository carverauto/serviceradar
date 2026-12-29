defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerCredentialsTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  describe "compile/3" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      :ok
    end

    @tag :integration
    test "returns SNMPv3 target with decrypted credentials" do
      # Schema determined by DB connection
      actor = SystemActor.system(:test)

      # Create a profile
      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Secure Monitoring #{System.unique_integer([:positive])}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            is_default: false,
            enabled: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      # Create a SNMPv3 target
      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "Secure Router",
            host: "10.0.0.1",
            port: 161,
            version: :v3,
            username: "snmpuser",
            security_level: :auth_priv,
            auth_protocol: :sha256,
            auth_password: "authpass123",
            priv_protocol: :aes256,
            priv_password: "privpass456"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            oid: ".1.3.6.1.2.1.1.5.0",
            name: "sysName",
            data_type: :string,
            snmp_target_id: target.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, config} = SNMPCompiler.compile("default", nil, actor: actor)

      assert config["enabled"] == true
      assert length(config["targets"]) == 1

      [compiled_target] = config["targets"]
      # "Secure Router" sanitized - a space is not a valid target-name character.
      assert compiled_target["name"] == "Secure_Router"
      assert compiled_target["version"] == "v3"

      v3_auth = compiled_target["v3_auth"]
      assert v3_auth["username"] == "snmpuser"
      assert v3_auth["security_level"] == "authPriv"
      assert v3_auth["auth_protocol"] == "SHA-256"
      # Passwords are decrypted for agent consumption
      assert v3_auth["auth_password"] == "authpass123"
      assert v3_auth["priv_protocol"] == "AES-256"
      assert v3_auth["priv_password"] == "privpass456"
    end

    @tag :integration
    test "refuses to compile an SNMPv3 target whose broker level is unrecognised" do
      actor = SystemActor.system(:test)

      {:ok, secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "SNMP Level #{System.unique_integer([:positive])}",
            provider: "snmp",
            credential_kind: :snmp,
            secret_payload:
              Jason.encode!(%{
                "username" => "snmpuser",
                "security_level" => "super-safe",
                "auth_protocol" => "sha",
                "auth_password" => "authpass123",
                "priv_protocol" => "aes",
                "priv_password" => "privpass456"
              })
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Refused Levels #{System.unique_integer([:positive])}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            is_default: false,
            enabled: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "Downgraded Router",
            host: "10.0.0.9",
            port: 161,
            version: :v3,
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
            oid: ".1.3.6.1.2.1.1.5.0",
            name: "sysName",
            data_type: :string,
            snmp_target_id: target.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      assert {:ok, config} = SNMPCompiler.compile("default", nil, actor: actor)
      assert config["targets"] == []
    end

    @tag :integration
    test "returns target credentials from network credential broker secret" do
      actor = SystemActor.system(:test)

      {:ok, secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "SNMP Community #{System.unique_integer([:positive])}",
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
            name: "Brokered SNMP #{System.unique_integer([:positive])}",
            poll_interval: 30,
            timeout: 10,
            retries: 2,
            is_default: false,
            enabled: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "Brokered Router",
            host: "192.168.1.50",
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

      {:ok, config} = SNMPCompiler.compile("default", nil, actor: actor)

      assert config["enabled"] == true
      assert [%{"name" => "Brokered_Router", "community" => "broker-public"}] = config["targets"]
    end

    @tag :integration
    test "does not compile external secret references into plaintext SNMP target config" do
      actor = SystemActor.system(:test)
      unique_id = System.unique_integer([:positive])

      {:ok, secret} =
        NetworkCredentialSecret
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "External SNMP Community #{unique_id}",
            provider: "snmp",
            credential_kind: :opaque,
            source_type: :external_reference,
            external_secret_ref: "secret/data/snmp/#{unique_id}",
            metadata: %{"stub_secret_value" => "external-public-#{unique_id}"},
            resolution_location: :agent
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "External Brokered SNMP #{unique_id}",
            poll_interval: 30,
            timeout: 10,
            retries: 2,
            is_default: false,
            enabled: true
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, profile} =
        profile
        |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
        |> Ash.update(actor: actor)

      {:ok, target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            snmp_profile_id: profile.id,
            name: "External Brokered Router #{unique_id}",
            host: "192.0.2.50",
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

      {:ok, config} = SNMPCompiler.compile("default", nil, actor: actor)

      refute inspect(config) =~ "external-public-#{unique_id}"
      assert config["targets"] == []

      refute Enum.any?(
               config["targets"],
               &(&1["name"] == "External Brokered Router #{unique_id}")
             )
    end
  end
end
