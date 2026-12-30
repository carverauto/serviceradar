defmodule ServiceRadar.Gnmi.GnmiDeviceCollectionUnitTest do
  use ExUnit.Case, async: true

  alias Ash.Policy.Info
  alias ServiceRadar.Gnmi
  alias ServiceRadar.Gnmi.CapabilitySuggestions
  alias ServiceRadar.Gnmi.DesiredStateBucket
  alias ServiceRadar.Gnmi.DesiredStateCompiler
  alias ServiceRadar.Gnmi.GnmiDeviceOverride
  alias ServiceRadar.Gnmi.GnmiTargetAssignment
  alias ServiceRadar.Gnmi.Presets

  @manage_actor %{
    id: "gnmi-mgr-01",
    role: :admin,
    permissions: ["settings.networks.manage", "devices.view"]
  }

  @viewer_actor %{
    id: "gnmi-viewer-01",
    role: :viewer,
    permissions: ["devices.view"]
  }

  @device_uid "sr:switch-core-01"
  @profile_id "01900000-0000-7000-8000-000000000101"
  @override_id "01900000-0000-7000-8000-000000000201"
  @secret_id "01900000-0000-7000-8000-000000000301"
  @rule_id "01900000-0000-7000-8000-000000000401"
  @grant_id "01900000-0000-7000-8000-000000000501"
  @now ~U[2026-12-30 09:00:00.000000Z]

  defp base_profile(attrs \\ %{}) do
    Map.merge(
      %{
        id: @profile_id,
        name: "core-switches",
        enabled: true,
        priority: 100,
        preset: :standard_interface,
        pool_id: "pool-core-01",
        partition_id: "default",
        port: 6030,
        connection_mode: :dial_in,
        tls_mode: :verified_tls,
        require_alpn_h2: true,
        ca_pem_ref: "platform-trust-roots",
        server_name_override: nil,
        sample_interval_seconds: 10,
        heartbeat_interval_seconds: 60,
        max_in_flight: 4,
        revision: 3,
        subscriptions: Presets.for_preset(:standard_interface).subscriptions,
        metric_mappings: Presets.for_preset(:standard_interface).metric_mappings,
        credential_secret_id: nil,
        credential_rule_id: nil
      },
      attrs
    )
  end

  defp base_override(attrs) do
    Map.merge(
      %{
        id: @override_id,
        device_uid: @device_uid,
        mode: :override,
        enabled: true,
        preset: nil,
        pool_id: nil,
        partition_id: nil,
        port: nil,
        connection_mode: nil,
        tls_mode: nil,
        require_alpn_h2: nil,
        ca_pem_ref: nil,
        server_name_override: nil,
        sample_interval_seconds: nil,
        heartbeat_interval_seconds: nil,
        max_in_flight: nil,
        extra_subscriptions: [],
        extra_metric_mappings: [],
        interface_scope_mode: :all,
        credential_secret_id: nil,
        credential_rule_id: nil,
        revision: 1
      },
      attrs
    )
  end

  defp base_device(attrs \\ %{}) do
    Map.merge(
      %{
        uid: @device_uid,
        ip: "192.0.2.10",
        hostname: "switch-core-01.example.com",
        partition_id: "default"
      },
      attrs
    )
  end

  defp fake_grant(attrs, _actor, _now, _opts) do
    {:ok,
     %{
       id: @grant_id,
       secret_ref: "cred:#{attrs.secret_id}",
       purpose: attrs.purpose,
       expires_at: ~U[2026-12-30 10:00:00Z]
     }}
  end

  describe "CapabilitySuggestions.from_capabilities/1" do
    test "maps probed OpenConfig models to curated quick-picks" do
      caps = %{
        "supported_models" => [
          %{"name" => "openconfig-interfaces", "version" => "3.0.0"},
          %{"name" => "openconfig:openconfig-platform-transceiver", "version" => "1.0.0"},
          %{"name" => "openconfig-bgp", "version" => "2.0.0"},
          %{"name" => "openconfig-qos", "version" => "1.5.0"},
          %{"name" => "openconfig-system", "version" => "1.2.0"}
        ]
      }

      suggestions = CapabilitySuggestions.from_capabilities(caps)
      ids = Enum.map(suggestions, & &1.id)
      assert ids == ["optics_dom", "bgp", "qos", "system"]

      optics = Enum.find(suggestions, &(&1.id == "optics_dom"))
      assert hd(optics.subscriptions)["path"] == "/components/component[name=*]/transceiver/state"

      assert Enum.any?(
               optics.metric_mappings,
               &(&1["metric_name"] == "gnmi.transceiver.rx_power")
             )

      bgp = Enum.find(suggestions, &(&1.id == "bgp"))
      assert hd(bgp.subscriptions)["mode"] == "ON_CHANGE"
      assert hd(bgp.metric_mappings)["event_kind"] == "bgp_session_state"

      qos = Enum.find(suggestions, &(&1.id == "qos"))
      assert hd(qos.subscriptions)["path"] == "/qos/interfaces/interface[interface-id=*]/state"
      assert Enum.any?(qos.metric_mappings, &(&1["metric_name"] == "gnmi.qos.pfc_rx"))

      system = Enum.find(suggestions, &(&1.id == "system"))
      system_paths = Enum.map(system.subscriptions, & &1["path"])
      assert "/system/cpus/cpu[index=*]/state" in system_paths
      assert "/system/memory/state" in system_paths
      assert system.metric_mappings == []
    end

    test "returns empty list for missing or unrelated models" do
      assert CapabilitySuggestions.from_capabilities(nil) == []
      assert CapabilitySuggestions.from_capabilities(%{}) == []

      assert CapabilitySuggestions.from_capabilities(%{
               "supported_models" => [%{"name" => "iana-if-type"}]
             }) == []
    end
  end

  describe "DesiredStateCompiler.interface_name_from_uid/1" do
    test "strips at most one leading gnmi: prefix and preserves slashes and whitespace verbatim" do
      assert DesiredStateCompiler.interface_name_from_uid("gnmi:Ethernet1/1") == "Ethernet1/1"
      assert DesiredStateCompiler.interface_name_from_uid("gnmi:gnmi:eth0") == "gnmi:eth0"
      assert DesiredStateCompiler.interface_name_from_uid("Ethernet1/2") == "Ethernet1/2"
      assert DesiredStateCompiler.interface_name_from_uid("gnmi: port 1/0") == " port 1/0"
    end
  end

  describe "DesiredStateCompiler.merge_effective_config/4" do
    test "returns :none when neither profile nor override exists" do
      assert :none = DesiredStateCompiler.merge_effective_config(nil, nil, [])
    end

    test "builds standalone override config and requires pool_id" do
      assert {:error, :missing_pool_id} =
               DesiredStateCompiler.merge_effective_config(
                 nil,
                 base_override(%{mode: :standalone, pool_id: nil}),
                 [],
                 device_uid: @device_uid
               )

      assert {:ok, effective} =
               DesiredStateCompiler.merge_effective_config(
                 nil,
                 base_override(%{
                   mode: :standalone,
                   pool_id: "pool-core-01",
                   port: 6030,
                   preset: :standard_interface,
                   credential_secret_id: @secret_id
                 }),
                 [],
                 device_uid: @device_uid
               )

      assert effective.id == "override:#{@override_id}"
      assert effective.name == "device-override:#{@device_uid}"
      assert effective.profile_id == nil
      assert effective.override_id == @override_id
      assert effective.pool_id == "pool-core-01"
      assert effective.credential_secret_id == @secret_id

      payload =
        DesiredStateCompiler.build_desired_payload(effective, base_device(), %{
          id: @grant_id,
          secret_ref: "cred:#{@secret_id}",
          purpose: "gnmi_subscribe",
          expires_at: ~U[2026-12-30 10:00:00Z]
        })

      assert payload["schema"] == "serviceradar.gnmi.desired_target.v1"
      assert payload["profile"]["profile_id"] == "override:#{@override_id}"
      assert payload["profile"]["name"] == "device-override:#{@device_uid}"
      assert payload["block_id"] == DesiredStateBucket.block_for_key(@device_uid)
    end

    test "layers interval, transport, and deduplicated extra subscriptions onto fleet profile" do
      bgp_path =
        "/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/state/session-state"

      profile = base_profile()

      override =
        base_override(%{
          sample_interval_seconds: 5,
          heartbeat_interval_seconds: 30,
          port: 9339,
          extra_subscriptions: [
            %{
              "path" => bgp_path,
              "mode" => "ON_CHANGE",
              "sample_interval_ns" => 0,
              "heartbeat_interval_ns" => 45_000_000_000
            },
            %{
              "path" => bgp_path,
              "mode" => "ON_CHANGE",
              "sample_interval_ns" => 0,
              "heartbeat_interval_ns" => 90_000_000_000
            }
          ],
          extra_metric_mappings: [
            %{
              "gnmi_path_pattern" => bgp_path,
              "event_kind" => "bgp_session_state",
              "signal" => "ocsf_event"
            }
          ]
        })

      assert {:ok, effective} =
               DesiredStateCompiler.merge_effective_config(profile, override, [],
                 device_uid: @device_uid
               )

      assert effective.id == @profile_id
      assert effective.name == "core-switches"
      assert effective.port == 9339
      assert effective.pool_id == "pool-core-01"
      assert effective.revision == 4

      counters_sub =
        Enum.find(
          effective.subscriptions,
          &(&1["path"] == "/interfaces/interface[name=*]/state/counters")
        )

      assert counters_sub["sample_interval_ns"] == 5_000_000_000
      assert counters_sub["heartbeat_interval_ns"] == 30_000_000_000

      oper_sub =
        Enum.find(
          effective.subscriptions,
          &(&1["path"] == "/interfaces/interface[name=*]/state/oper-status")
        )

      assert oper_sub["sample_interval_ns"] == 0
      assert oper_sub["heartbeat_interval_ns"] == 30_000_000_000

      bgp_subs = Enum.filter(effective.subscriptions, &(&1["path"] == bgp_path))
      assert length(bgp_subs) == 1
      assert hd(bgp_subs)["heartbeat_interval_ns"] == 90_000_000_000

      assert Enum.any?(effective.metric_mappings, &(&1["event_kind"] == "bgp_session_state"))
    end

    test "returns paused when override.enabled is false" do
      assert {:paused, %{reason: :override_disabled}} =
               DesiredStateCompiler.merge_effective_config(
                 base_profile(),
                 base_override(%{enabled: false}),
                 [],
                 device_uid: @device_uid
               )
    end

    test "selected interface scope emits keyed paths, preserves slashes, keeps non-interface subs, and ignores snmp/sysmon rows" do
      profile =
        base_profile(%{
          preset: :spectrum_x_roce,
          subscriptions: Presets.for_preset(:spectrum_x_roce).subscriptions,
          metric_mappings: Presets.for_preset(:spectrum_x_roce).metric_mappings
        })

      override = base_override(%{interface_scope_mode: :selected})

      interface_settings = [
        %{
          device_id: @device_uid,
          interface_uid: "gnmi:Ethernet1/1",
          metric_source: :gnmi,
          metrics_enabled: true,
          metrics_selected: ["in_octets", "out_octets", "fcs_errors", "oper_status"]
        },
        %{
          device_id: @device_uid,
          interface_uid: "gnmi:Ethernet2",
          metric_source: :gnmi,
          metrics_enabled: false,
          metrics_selected: ["in_octets", "mtu"]
        },
        %{
          device_id: @device_uid,
          interface_uid: "gnmi:gnmi:eth0",
          metric_source: :gnmi,
          metrics_enabled: true,
          metrics_selected: ["mtu"]
        },
        %{
          device_id: @device_uid,
          interface_uid: "snmp:Ethernet9",
          metric_source: :snmp,
          metrics_enabled: true,
          metrics_selected: ["ifInOctets", "in_errors"]
        }
      ]

      assert {:ok, effective} =
               DesiredStateCompiler.merge_effective_config(profile, override, interface_settings,
                 device_uid: @device_uid
               )

      paths = Enum.map(effective.subscriptions, & &1["path"])

      # Wildcard interface paths replaced
      refute "/interfaces/interface[name=*]/state/counters" in paths
      refute "/interfaces/interface[name=*]/state/oper-status" in paths
      refute Enum.any?(paths, &String.contains?(&1, "Ethernet2"))
      refute Enum.any?(paths, &String.contains?(&1, "Ethernet9"))

      # Keyed paths emitted verbatim
      assert "/interfaces/interface[name=Ethernet1/1]/state/counters" in paths
      assert "/interfaces/interface[name=Ethernet1/1]/state/oper-status" in paths
      assert "/interfaces/interface[name=gnmi:eth0]/state/mtu" in paths

      # Non-interface subscriptions preserved intact
      assert "/qos/interfaces/interface[interface-id=*]/state" in paths
      assert "/components/component[name=*]/transceiver/state" in paths
      assert "/system/wjh/events/event" in paths

      # Interface metric mappings filtered to selected counter union
      mapping_names =
        MapSet.new(effective.metric_mappings, &(&1["metric_name"] || &1["event_kind"]))

      assert MapSet.member?(mapping_names, "gnmi.interface.in_octets")
      assert MapSet.member?(mapping_names, "gnmi.interface.out_octets")
      assert MapSet.member?(mapping_names, "gnmi.interface.fcs_errors")
      assert MapSet.member?(mapping_names, "gnmi.interface.mtu")
      assert MapSet.member?(mapping_names, "interface_oper_status")
      refute MapSet.member?(mapping_names, "gnmi.interface.in_errors")
      refute MapSet.member?(mapping_names, "gnmi.interface.out_errors")
      refute MapSet.member?(mapping_names, "gnmi.interface.in_discards")
      refute MapSet.member?(mapping_names, "gnmi.interface.out_discards")
      # Non-interface mappings preserved
      assert MapSet.member?(mapping_names, "gnmi.qos.pfc_rx")
      assert MapSet.member?(mapping_names, "gnmi.transceiver.rx_power")
    end

    test "selected interface scope with zero enabled interfaces and no non-interface subs pauses" do
      override = base_override(%{interface_scope_mode: :selected})

      assert {:paused, %{reason: :no_enabled_interfaces}} =
               DesiredStateCompiler.merge_effective_config(base_profile(), override, [],
                 device_uid: @device_uid
               )
    end
  end

  describe "DesiredStateCompiler.reconcile_device/2" do
    test "publishes standalone override, bumps revision monotonically, moves pools cleanly, pauses, and reverts" do
      parent = self()
      order = start_supervised!({Agent, fn -> [] end}, id: :reconcile_device_order)

      base_opts = [
        now: @now,
        device: base_device(),
        kv_ensure: fn -> :ok end,
        kv_put: fn key, json ->
          Agent.update(order, &(&1 ++ [:kv_put]))
          send(parent, {:kv_put, key, Jason.decode!(json)})
          :ok
        end,
        kv_delete: fn key ->
          send(parent, {:kv_delete, key})
          :ok
        end,
        upsert_assignment: fn entry, _now, _actor ->
          Agent.update(order, &(&1 ++ [:upsert]))
          send(parent, {:upsert, entry})
          {:ok, entry}
        end,
        retire_assignment: fn assignment, _now, _actor ->
          send(parent, {:retire, assignment})
          :ok
        end,
        resolve_credential: fn cred_ctx, _device, _actor, _opts ->
          secret = cred_ctx.credential_secret_id || cred_ctx.profile_credential_secret_id
          rule = cred_ctx.credential_rule_id || cred_ctx.profile_credential_rule_id
          {:ok, %{secret_id: secret || @secret_id, rule_id: rule}}
        end,
        issue_grant: &fake_grant/4,
        pool_active_count: fn _pool_id, _actor -> 1 end
      ]

      # 1. Standalone override publishes before retiring anything, upserting before KV put
      standalone =
        base_override(%{
          mode: :standalone,
          pool_id: "pool-core-01",
          port: 6030,
          credential_secret_id: @secret_id
        })

      assert {:ok,
              %{
                status: :published,
                device_uid: @device_uid,
                pool_id: "pool-core-01",
                revision: 1,
                retired_pools: []
              }} =
               DesiredStateCompiler.reconcile_device(
                 @device_uid,
                 base_opts ++
                   [
                     profiles: [],
                     override: standalone,
                     interface_settings: [],
                     list_device_assignments: fn _, _ -> {:ok, []} end
                   ]
               )

      assert [:upsert, :kv_put | _] = Agent.get(order, & &1)

      expected_key_a = DesiredStateBucket.target_key("pool-core-01", @device_uid)
      assert_received {:kv_put, ^expected_key_a, payload}
      assert payload["profile"]["profile_id"] == "override:#{@override_id}"
      assert payload["revision"] == 1
      assert_received {:kv_put, "pool.pool-core-01.meta", %{"active_targets" => 1}}

      # 2. Moving pool_id + interface-only update bumps revision monotonically and retires stale pool
      existing_a = %{
        pool_id: "pool-core-01",
        device_uid: @device_uid,
        revision: 4,
        enabled: true,
        sync_status: :synced
      }

      moved =
        base_override(%{
          mode: :standalone,
          pool_id: "pool-core-02",
          revision: 1,
          interface_scope_mode: :selected,
          credential_secret_id: @secret_id
        })

      ifaces = [
        %{
          device_id: @device_uid,
          interface_uid: "gnmi:Ethernet1/1",
          metric_source: :gnmi,
          metrics_enabled: true,
          metrics_selected: ["in_octets"]
        }
      ]

      assert {:ok,
              %{
                status: :published,
                pool_id: "pool-core-02",
                revision: 5,
                retired_pools: ["pool-core-01"]
              }} =
               DesiredStateCompiler.reconcile_device(
                 @device_uid,
                 base_opts ++
                   [
                     profiles: [],
                     override: moved,
                     interface_settings: ifaces,
                     list_device_assignments: fn _, _ -> {:ok, [existing_a]} end
                   ]
               )

      expected_key_b = DesiredStateBucket.target_key("pool-core-02", @device_uid)
      assert_received {:kv_put, ^expected_key_b, %{"revision" => 5, "pool_id" => "pool-core-02"}}
      assert_received {:kv_delete, ^expected_key_a}
      assert_received {:retire, %{pool_id: "pool-core-01"}}
      assert_received {:kv_put, "pool.pool-core-01.meta", _}
      assert_received {:kv_put, "pool.pool-core-02.meta", _}

      # 3. Pausing deletes KV key and retires assignment
      assert {:ok, %{status: :paused, pool_id: nil, retired_pools: ["pool-core-01"]}} =
               DesiredStateCompiler.reconcile_device(
                 @device_uid,
                 base_opts ++
                   [
                     profiles: [base_profile()],
                     override: base_override(%{enabled: false}),
                     interface_settings: [],
                     resolve_targets: fn _, _, _ -> {:ok, [base_device()]} end,
                     list_device_assignments: fn _, _ -> {:ok, [existing_a]} end
                   ]
               )

      assert_received {:kv_delete, ^expected_key_a}
      assert_received {:retire, %{pool_id: "pool-core-01"}}

      # 4. Deleting override with no matching profile retires target
      assert {:ok, %{status: :retired, pool_id: nil, retired_pools: ["pool-core-01"]}} =
               DesiredStateCompiler.reconcile_device(
                 @device_uid,
                 base_opts ++
                   [
                     profiles: [],
                     override: nil,
                     interface_settings: [],
                     list_device_assignments: fn _, _ -> {:ok, [existing_a]} end
                   ]
               )

      assert_received {:kv_delete, ^expected_key_a}

      # 5. Oversized payload is rejected before upsert or KV put
      assert {:error, :desired_target_payload_too_large} =
               DesiredStateCompiler.reconcile_device(
                 @device_uid,
                 base_opts ++
                   [
                     profiles: [],
                     override: standalone,
                     interface_settings: [],
                     max_payload_bytes: 100,
                     list_device_assignments: fn _, _ -> {:ok, []} end
                   ]
               )
    end
  end

  describe "GnmiDeviceOverride validation and policies" do
    test "validates extra_subscriptions and extra_metric_mappings" do
      valid_cs =
        Ash.Changeset.for_create(GnmiDeviceOverride, :create, %{
          device_uid: @device_uid,
          mode: :standalone,
          pool_id: "pool-core-01",
          extra_subscriptions: [
            %{"path" => "/qos/interfaces/interface[interface-id=*]/state", "mode" => "SAMPLE"}
          ],
          extra_metric_mappings: [
            %{
              "gnmi_path_pattern" => "/qos/interfaces/interface/state/ecn-marked",
              "signal" => "metric"
            }
          ]
        })

      assert valid_cs.valid?

      bad_sub_cs =
        Ash.Changeset.for_create(GnmiDeviceOverride, :create, %{
          device_uid: @device_uid,
          extra_subscriptions: [%{"path" => "", "mode" => "INVALID"}]
        })

      refute bad_sub_cs.valid?

      bad_map_cs =
        Ash.Changeset.for_create(GnmiDeviceOverride, :create, %{
          device_uid: @device_uid,
          extra_metric_mappings: [%{"gnmi_path_pattern" => "", "signal" => "bad"}]
        })

      refute bad_map_cs.valid?
    end

    test "create, update, and destroy require settings.networks.manage" do
      create_cs =
        Ash.Changeset.for_create(GnmiDeviceOverride, :create, %{
          device_uid: @device_uid,
          pool_id: "pool-core-01"
        })

      override = %GnmiDeviceOverride{
        id: @override_id,
        device_uid: @device_uid,
        pool_id: "pool-core-01",
        mode: :standalone,
        enabled: true,
        revision: 1
      }

      update_cs =
        Ash.Changeset.for_update(override, :update, %{sample_interval_seconds: 5})

      destroy_cs = Ash.Changeset.for_destroy(override, :destroy, %{})

      for cs <- [create_cs, update_cs, destroy_cs] do
        assert Info.strict_check(@manage_actor, cs, Gnmi) == true
        assert Info.strict_check(@viewer_actor, cs, Gnmi) == false
      end
    end
  end

  describe "GnmiTargetAssignment override_id sync status" do
    test "changing override_id resets :synced back to :pending" do
      existing = %GnmiTargetAssignment{
        id: "01900000-0000-7000-8000-000000000777",
        profile_id: @profile_id,
        override_id: nil,
        pool_id: "pool-core-01",
        device_uid: @device_uid,
        partition_id: "default",
        endpoint: "192.0.2.10:6030",
        server_name: "switch-core-01.example.com",
        tunnel_target_id: nil,
        connection_mode: :dial_in,
        block_id: 1,
        revision: 3,
        enabled: true,
        sync_status: :synced,
        last_update_at: ~U[2026-12-30 08:55:00.000000Z]
      }

      cs =
        Ash.Changeset.for_update(existing, :reconcile_compiled, %{
          profile_id: @profile_id,
          override_id: @override_id,
          partition_id: "default",
          endpoint: "192.0.2.10:6030",
          server_name: "switch-core-01.example.com",
          tunnel_target_id: nil,
          connection_mode: :dial_in,
          block_id: 1,
          revision: 3,
          credential_secret_id: nil,
          credential_grant_id: nil,
          grant_expires_at: nil,
          reconciled_at: @now
        })

      assert Ash.Changeset.get_attribute(cs, :sync_status) == :pending
      assert Ash.Changeset.get_attribute(cs, :last_update_at) == @now
    end
  end

  describe "credential fallback precedence" do
    test "prefers override secret/rule over profile secret/rule" do
      profile =
        base_profile(%{
          credential_secret_id: "01900000-0000-7000-8000-000000000901",
          credential_rule_id: "01900000-0000-7000-8000-000000000902"
        })

      override =
        base_override(%{
          credential_secret_id: @secret_id,
          credential_rule_id: @rule_id
        })

      assert {:ok, effective} =
               DesiredStateCompiler.merge_effective_config(profile, override, [],
                 device_uid: @device_uid
               )

      assert effective.credential_secret_id == @secret_id
      assert effective.credential_rule_id == @rule_id
      assert effective.profile_credential_secret_id == profile.credential_secret_id
      assert effective.profile_credential_rule_id == profile.credential_rule_id
    end
  end
end
