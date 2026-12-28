defmodule ServiceRadar.SNMP.WalkTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.AgentCommandRecordPolicy
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.SNMP.Walk

  defmodule CaptureCommandBus do
    @moduledoc false
    def dispatch(agent_id, command_type, payload, opts) do
      send(self(), {:dispatched, agent_id, command_type, payload, opts})
      {:ok, "11111111-1111-4111-8111-111111111111"}
    end
  end

  defp scope(role), do: %{user: %{id: "00000000-0000-4000-8000-000000000042", role: role}}

  defp device(overrides \\ %{}) do
    Map.merge(
      %{
        uid: "dev-synth-switch-01",
        hostname: "example-switch-01",
        ip: "192.0.2.10",
        partition: "default",
        agent_id: "agent-synth-01"
      },
      overrides
    )
  end

  describe "RBAC catalog and record policy" do
    test "registers snmp.walk.run permission for admin and operator roles only" do
      assert "snmp.walk.run" in Catalog.permission_keys()
      assert MapSet.member?(Catalog.permissions_for_role(:admin), "snmp.walk.run")
      assert MapSet.member?(Catalog.permissions_for_role(:operator), "snmp.walk.run")
      refute MapSet.member?(Catalog.permissions_for_role(:viewer), "snmp.walk.run")
    end

    test "AgentCommandRecordPolicy strips SNMP secrets from persisted snmp.walk payloads" do
      raw = %{
        "device_uid" => "dev-synth-01",
        "target_ip" => "192.0.2.10",
        "root_oid" => "1.3.6.1.2.1.1",
        "community" => String.duplicate("c", 12),
        "auth_password" => String.duplicate("a", 12),
        "priv_password" => String.duplicate("p", 12),
        "v3_auth" => %{"username" => "synth-user", "auth_password" => String.duplicate("a", 12)}
      }

      persisted = AgentCommandRecordPolicy.persisted_payload("snmp.walk", raw)

      assert persisted["device_uid"] == "dev-synth-01"
      assert persisted["community"] == "REDACTED"
      assert persisted["auth_password"] == "REDACTED"
      assert persisted["priv_password"] == "REDACTED"
      assert persisted["v3_auth"] == "REDACTED"
    end
  end

  describe "start_walk/3" do
    test "denies viewers without snmp.walk.run permission" do
      assert {:error, :forbidden} =
               Walk.start_walk(scope(:viewer), %{
                 "device_uid" => "dev-1",
                 "oid" => "1.3.6.1.2.1.1"
               })
    end

    test "rejects raw plaintext credentials and invalid OIDs" do
      assert {:error, :raw_credentials_not_allowed} =
               Walk.start_walk(scope(:operator), %{
                 "device_uid" => "dev-synth-01",
                 "oid" => "1.3.6.1.2.1.1",
                 "community" => String.duplicate("x", 12)
               })

      assert {:error, :raw_credentials_not_allowed} =
               Walk.start_walk(scope(:operator), %{
                 "device_uid" => "dev-synth-01",
                 "oid" => "1.3.6.1.2.1.1",
                 "auth_password" => String.duplicate("y", 12)
               })

      assert {:error, :invalid_oid} =
               Walk.start_walk(scope(:operator), %{
                 "device_uid" => "dev-synth-01",
                 "oid" => "iso.org.dod"
               })
    end

    test "returns :no_snmp_credentials when CredentialResolver resolves none" do
      opts = [
        device_loader: fn _scope, _uid -> {:ok, device()} end,
        credential_resolver: fn _dev, _agent ->
          {:ok, %{credential: nil, profile: nil, source: :none}}
        end,
        command_bus: CaptureCommandBus
      ]

      assert {:error, :no_snmp_credentials} =
               Walk.start_walk(
                 scope(:operator),
                 %{"device_uid" => "dev-synth-switch-01", "oid" => "1.3.6.1.2.1.1"},
                 opts
               )
    end

    test "dispatches v2c walk with secret-free audit payload and clamped limits" do
      opts = [
        device_loader: fn _scope, _uid -> {:ok, device()} end,
        credential_resolver: fn _dev, _agent ->
          {:ok,
           %{
             credential: %{version: :v2c, community: "synth-ro-comm"},
             profile: %{name: "Switch Default", port: 1161},
             source: :profile
           }}
        end,
        command_bus: CaptureCommandBus
      ]

      assert {:ok, started} =
               Walk.start_walk(
                 scope(:operator),
                 %{
                   "device_uid" => "dev-synth-switch-01",
                   "oid" => ".1.3.6.1.2.1.1",
                   "max_varbinds" => 9999,
                   "timeout_seconds" => 99
                 },
                 opts
               )

      assert started.command_id == "11111111-1111-4111-8111-111111111111"
      assert started.root_oid == "1.3.6.1.2.1.1"
      assert started.max_varbinds == 1000
      assert started.timeout_seconds == 30

      assert_receive {:dispatched, "agent-synth-01", "snmp.walk", audit_payload, dispatch_opts}
      refute Map.has_key?(audit_payload, "community")
      assert audit_payload["port"] == 1161
      assert audit_payload["version"] == "v2c"

      transmit = Keyword.fetch!(dispatch_opts, :transmit_payload)
      assert transmit["community"] == "synth-ro-comm"
    end

    test "maps SNMPv3 credentials and refuses missing security level" do
      good_opts = [
        device_loader: fn _scope, _uid -> {:ok, device()} end,
        credential_resolver: fn _dev, _agent ->
          {:ok,
           %{
             credential: %{
               version: :v3,
               username: "synth-v3-user",
               security_level: :auth_priv,
               auth_protocol: :sha256,
               auth_password: String.duplicate("a", 16),
               priv_protocol: :aes,
               priv_password: String.duplicate("p", 16)
             },
             profile: nil,
             source: :device_override
           }}
        end,
        command_bus: CaptureCommandBus
      ]

      assert {:ok, %{version: "v3"}} =
               Walk.start_walk(
                 scope(:admin),
                 %{"device_uid" => "dev-synth-switch-01", "oid" => "1.3.6.1.2.1.1"},
                 good_opts
               )

      assert_receive {:dispatched, "agent-synth-01", "snmp.walk", audit_payload, dispatch_opts}
      refute Map.has_key?(audit_payload, "v3_auth")
      v3_auth = get_in(dispatch_opts[:transmit_payload], ["v3_auth"])
      assert v3_auth["security_level"] == "authPriv"
      assert v3_auth["auth_protocol"] == "SHA256"
      assert v3_auth["priv_protocol"] == "AES"

      incomplete_opts =
        Keyword.put(good_opts, :credential_resolver, fn _dev, _agent ->
          {:ok,
           %{
             credential: %{version: :v3, username: "synth-v3-user", security_level: nil},
             profile: nil,
             source: :device_override
           }}
        end)

      assert {:error, :incomplete_snmpv3_credentials} =
               Walk.start_walk(
                 scope(:admin),
                 %{"device_uid" => "dev-synth-switch-01", "oid" => "1.3.6.1.2.1.1"},
                 incomplete_opts
               )
    end
  end

  describe "get_walk/3" do
    test "translates varbinds with enums/units and redacts community OID values" do
      cmd_id = "22222222-2222-4222-8222-222222222222"

      fake_command = %{
        id: cmd_id,
        command_type: "snmp.walk",
        agent_id: "agent-synth-exec-01",
        status: :completed,
        payload: %{
          "device_uid" => "dev-synth-switch-01",
          "target_ip" => "192.0.2.10",
          "root_oid" => "1.3.6.1.2.1.2.2"
        },
        context: %{},
        failure_reason: nil,
        message: "snmp walk completed",
        result_payload: %{
          "root_oid" => "1.3.6.1.2.1.2.2",
          "target_ip" => "192.0.2.10",
          "version" => "v2c",
          "duration_ms" => 37,
          "truncated" => true,
          "varbind_count" => 2,
          "varbinds" => [
            %{"oid" => "1.3.6.1.2.1.2.2.1.8.7", "type" => "INTEGER", "value" => "2"},
            %{
              "oid" => "1.3.6.1.6.3.18.1.4.0",
              "type" => "OCTET STRING",
              "value" => "leaked-community"
            }
          ]
        }
      }

      lookup = fn
        "1.3.6.1.2.1.2.2.1.8.7" ->
          {:ok,
           %{
             module: "IF-MIB",
             name: "ifOperStatus",
             instance: [7],
             enumerations: [{1, "up"}, {2, "down"}],
             is_bits: false,
             units: nil
           }}

        _ ->
          {:ok, nil}
      end

      assert {:ok, res} =
               Walk.get_walk(scope(:operator), cmd_id,
                 command_loader: fn _scope, ^cmd_id -> {:ok, fake_command} end,
                 lookup: lookup
               )

      assert res.status == "completed"
      assert res.agent_id == "agent-synth-exec-01"
      assert res.truncated == true
      assert res.duration_ms == 37
      assert [status_vb, community_vb] = res.varbinds
      assert status_vb.module == "IF-MIB"
      assert status_vb.name == "ifOperStatus"
      assert status_vb.instance == "7"
      assert status_vb.display_value == "down (2)"
      assert status_vb.resolved == true
      assert community_vb.raw_value == "[REDACTED]"
      assert community_vb.display_value == "[REDACTED]"
    end

    test "returns :not_found for commands of a different type" do
      cmd_id = "33333333-3333-4333-8333-333333333333"

      assert {:error, :not_found} =
               Walk.get_walk(scope(:operator), cmd_id,
                 command_loader: fn _scope, ^cmd_id ->
                   {:ok, %{id: cmd_id, command_type: "mtr.run", status: :completed}}
                 end
               )
    end
  end

  describe "agent resolution and walkable device helpers" do
    defp ok_creds do
      fn _dev, _agent ->
        {:ok,
         %{
           credential: %{version: :v2c, community: "synth-ro-comm"},
           profile: %{name: "Switch Default", port: 161},
           source: :profile
         }}
      end
    end

    test "resolves explicit agent_id override before session discovery" do
      opts = [
        device_loader: fn _scope, _uid -> {:ok, device(%{agent_id: nil})} end,
        session_lister: fn ->
          flunk("session_lister should not be called with explicit agent_id")
        end,
        credential_resolver: ok_creds(),
        command_bus: CaptureCommandBus
      ]

      assert {:ok, %{agent_id: "agent-explicit-01"}} =
               Walk.start_walk(
                 scope(:operator),
                 %{
                   "device_uid" => "dev-synth-switch-01",
                   "oid" => "1.3.6.1.2.1.1",
                   "agent_id" => "  agent-explicit-01  "
                 },
                 opts
               )

      assert_receive {:dispatched, "agent-explicit-01", "snmp.walk", _payload, _opts}
    end

    test "picks online SNMP-capable agent in matching partition for agentless switch" do
      sessions = [
        %{
          agent_id: "agent-other-part",
          partition_id: "branch-a",
          capabilities: ["snmp"],
          canonical_principal?: true
        },
        %{
          agent_id: "agent-no-snmp",
          partition_id: "default",
          capabilities: ["icmp"],
          canonical_principal?: true
        },
        %{
          agent_id: "agent-default-z",
          partition_id: "default",
          capabilities: ["snmp"],
          canonical_principal?: true
        },
        %{
          agent_id: "agent-default-a",
          partition_id: "default",
          capabilities: ["snmp"],
          canonical_principal?: false
        }
      ]

      opts = [
        device_loader: fn _scope, _uid ->
          {:ok, device(%{agent_id: nil, availability_source_agent_id: nil})}
        end,
        session_lister: fn -> sessions end,
        observation_loader: fn _uid -> [] end,
        credential_resolver: ok_creds(),
        command_bus: CaptureCommandBus
      ]

      assert {:ok, %{agent_id: "agent-default-z"}} =
               Walk.start_walk(
                 scope(:operator),
                 %{"device_uid" => "dev-synth-switch-01", "oid" => "1.3.6.1.2.1.1"},
                 opts
               )

      assert_receive {:dispatched, "agent-default-z", "snmp.walk", _payload, _opts}
    end

    test "prefers recent online observed agent when device availability_source_agent_id is offline" do
      sessions = [
        %{
          agent_id: "agent-canon-fallback",
          partition_id: "default",
          capabilities: ["snmp"],
          canonical_principal?: true
        },
        %{
          agent_id: "agent-observed-online",
          partition_id: "default",
          capabilities: ["snmp"],
          canonical_principal?: false
        }
      ]

      opts = [
        device_loader: fn _scope, _uid ->
          {:ok, device(%{agent_id: nil, availability_source_agent_id: "agent-stale-offline"})}
        end,
        session_lister: fn -> sessions end,
        observation_loader: fn "dev-synth-switch-01" ->
          [
            %{agent_id: "agent-older-offline"},
            %{agent_id: "agent-observed-online"}
          ]
        end,
        credential_resolver: ok_creds(),
        command_bus: CaptureCommandBus
      ]

      assert {:ok, %{agent_id: "agent-observed-online"}} =
               Walk.start_walk(
                 scope(:operator),
                 %{"device_uid" => "dev-synth-switch-01", "oid" => "1.3.6.1.2.1.1"},
                 opts
               )

      assert_receive {:dispatched, "agent-observed-online", "snmp.walk", _payload, _opts}
    end

    test "falls back to device agent_id or :no_agent_for_device when no partition sessions are online" do
      no_agent_opts = [
        device_loader: fn _scope, _uid ->
          {:ok, device(%{agent_id: nil, availability_source_agent_id: nil})}
        end,
        session_lister: fn -> [] end,
        credential_resolver: ok_creds(),
        command_bus: CaptureCommandBus
      ]

      assert {:error, :no_agent_for_device} =
               Walk.start_walk(
                 scope(:operator),
                 %{"device_uid" => "dev-synth-switch-01", "oid" => "1.3.6.1.2.1.1"},
                 no_agent_opts
               )

      offline_agent_opts =
        Keyword.put(no_agent_opts, :device_loader, fn _scope, _uid ->
          {:ok, device(%{agent_id: "agent-historical-01"})}
        end)

      assert {:ok, %{agent_id: "agent-historical-01"}} =
               Walk.start_walk(
                 scope(:operator),
                 %{"device_uid" => "dev-synth-switch-01", "oid" => "1.3.6.1.2.1.1"},
                 offline_agent_opts
               )
    end

    test "list_walkable_devices/3 preserves order and get_walkable_device/3 returns annotated device" do
      devices = [
        device(%{uid: "dev-a", hostname: "switch-a", ip: "192.0.2.11"}),
        device(%{uid: "dev-b", hostname: "switch-b", ip: "192.0.2.12"})
      ]

      describer = fn uid ->
        %{
          source: :profile,
          profile: %{name: "Profile #{uid}"},
          version: :v2c,
          credential_configured?: true
        }
      end

      assert {:ok, [a, b]} =
               Walk.list_walkable_devices(scope(:operator), "",
                 device_lister: fn _scope, "", _limit -> {:ok, devices} end,
                 credential_describer: describer
               )

      assert a.uid == "dev-a"
      assert a.profile_name == "Profile dev-a"
      assert b.uid == "dev-b"
      assert b.snmp_version == "v2c"

      assert {:ok, single} =
               Walk.get_walkable_device(scope(:operator), "dev-b",
                 device_loader: fn _scope, "dev-b" -> {:ok, List.last(devices)} end,
                 credential_describer: describer
               )

      assert single.uid == "dev-b"
      assert single.hostname == "switch-b"
      assert single.credential_configured? == true
    end
  end
end
