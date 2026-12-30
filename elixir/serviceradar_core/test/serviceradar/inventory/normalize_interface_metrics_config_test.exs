defmodule ServiceRadar.Inventory.NormalizeInterfaceMetricsConfigTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Changes.NormalizeInterfaceMetricsConfig
  alias ServiceRadar.Inventory.Changes.SyncMetricEventRules
  alias ServiceRadar.Inventory.Changes.SyncSnmpInterfaceConfig
  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig

  test "only indexed host inventory without a discovered catalog uses agent chart selections" do
    for source <- ["host_inventory", "sysmon"] do
      host = %{if_index: 31, metadata: %{"source" => source}, available_metrics: nil}
      assert InterfaceMetrics.sysmon?(host)
      assert InterfaceMetrics.sysmon?(%{host | available_metrics: []})

      refute InterfaceMetrics.sysmon?(%{host | if_index: 0})
      refute InterfaceMetrics.sysmon?(%{host | metadata: %{}})
      refute InterfaceMetrics.sysmon?(%{host | available_metrics: [%{"name" => "ifInOctets"}]})
    end
  end

  test "a catalog of JSON strings counts as discovered and one without any metric does not" do
    metric = %{"name" => "ifInErrors", "oid" => "1.3.6.1.2.1.2.2.1.14"}
    stored = [Jason.encode!(metric), metric, "not json", "[]", nil]
    assert InterfaceMetrics.catalog(stored) == [metric, metric]

    for {metrics, sysmon?} <- [{[Jason.encode!(metric)], false}, {["not json", "[]"], true}] do
      ash = %{if_index: 31, metadata: %{"source" => "sysmon"}, available_metrics: metrics}
      row = Map.new(ash, fn {key, value} -> {to_string(key), value} end)
      assert InterfaceMetrics.sysmon?(ash) == sysmon?
      assert InterfaceMetrics.sysmon?(row) == sysmon?
    end
  end

  test "numeric OIDs take the leading-dot spelling the agent accepts and other values are kept" do
    for {given, canonical} <- [
          {"1.3.6.1.2.1.2.2.1.10.7", ".1.3.6.1.2.1.2.2.1.10.7"},
          {".1.3.6.1.2.1.31.1.1.1.6.7", ".1.3.6.1.2.1.31.1.1.1.6.7"},
          {" 1.3.6.1.2.1.1.3.0 ", ".1.3.6.1.2.1.1.3.0"},
          {"1.3..6", "1.3..6"},
          {"ifInOctets.7", "ifInOctets.7"},
          {"", ""},
          {nil, nil}
        ] do
      assert SNMPOIDConfig.canonical_oid(given) == canonical
    end
  end

  test "only the four host byte and packet counters are agent selections" do
    for name <-
          ~w(network.bytes_recv network.bytes_sent network.packets_recv network.packets_sent) do
      assert InterfaceMetrics.agent_counter?(name)
    end

    refute InterfaceMetrics.agent_counter?("network.errors_recv")
    refute InterfaceMetrics.agent_counter?("ifInOctets")
  end

  test "a threshold's event severity is its numeric override, then its names, then a warning" do
    for {config, id, name} <- [
          {%{}, 3, "warning"},
          {%{"event" => %{"message" => "Synthetic"}}, 3, "warning"},
          {%{"severity" => "critical"}, 5, "critical"},
          {%{severity: :emergency}, 6, "emergency"},
          {%{"severity" => "critical", "event" => %{"severity" => "INFO"}}, 1, "info"},
          {%{"event" => %{"severity" => "high"}}, 4, "high"},
          {%{event: %{severity: :low}}, 2, "low"},
          {%{"severity" => "info", "event" => %{"severity" => "info", "severity_id" => 5}}, 5,
           "critical"},
          {%{"event" => %{"severity" => "info", "severity_id" => "5"}}, 1, "info"},
          {%{"event" => %{"severity" => "synthetic"}}, 0, "unknown"},
          {%{"event" => %{"severity_id" => 99}}, 99, "unknown"}
        ] do
      assert {config, InterfaceMetrics.event_severity_id(config)} == {config, id}
      assert {config, InterfaceMetrics.event_severity(config)} == {config, name}
    end
  end

  test "disabling one source keeps only the chart groups of the other" do
    host = %{"id" => "host", "metrics" => ["network.packets_recv"]}
    snmp = %{"id" => "snmp", "metrics" => ["ifInErrors"]}
    octets = %{"id" => "octets", "metrics" => ["ifInOctets", "ifHCOutOctets"]}
    empty = %{"id" => "empty", "metrics" => []}
    groups = [host, snmp, octets, empty]

    assert NormalizeInterfaceMetricsConfig.other_source_groups(groups, :snmp) == [host]

    assert NormalizeInterfaceMetricsConfig.other_source_groups(groups, :sysmon) == [
             snmp,
             octets,
             empty
           ]
  end

  test "a chart selection accepts only the host counters and leaves the SNMP selection unset" do
    build = fn names ->
      Ash.Changeset.for_create(
        InterfaceSettings,
        :upsert,
        %{device_id: "node-a", interface_uid: "ifindex:38", sysmon_metrics_selected: names},
        actor: SystemActor.system(:interface_settings_test)
      )
    end

    for names <- [
          [],
          ~w(network.bytes_recv network.bytes_sent network.packets_recv network.packets_sent)
        ] do
      changeset = build.(names)
      assert changeset.valid?
      assert changeset.attributes.sysmon_metrics_selected == names
      refute InterfaceMetrics.selection_supplied?(changeset)
    end

    for name <- ~w(ifInOctets network.errors_recv network.bytes_recv.total networkxbytes_recv) do
      refute build.([name]).valid?
    end
  end

  test "a chart selection stores a repeated counter once, in the submitted order" do
    stored = %InterfaceSettings{device_id: "node-a", interface_uid: "ifindex:38"}
    actor = SystemActor.system(:interface_settings_test)

    attrs = %{
      sysmon_metrics_selected: ~w(network.packets_sent network.bytes_recv network.packets_sent)
    }

    keys = %{device_id: "node-a", interface_uid: "ifindex:38"}

    for changeset <- [
          Ash.Changeset.for_create(InterfaceSettings, :upsert, Map.merge(keys, attrs),
            actor: actor
          ),
          Ash.Changeset.for_create(InterfaceSettings, :create, Map.merge(keys, attrs),
            actor: actor
          ),
          Ash.Changeset.for_update(stored, :update, attrs, actor: actor)
        ] do
      assert changeset.valid?

      assert changeset.attributes.sysmon_metrics_selected ==
               ~w(network.packets_sent network.bytes_recv)
    end
  end

  test "an update that submits the stored SNMP selection again still counts as submitting it" do
    stored = %InterfaceSettings{
      device_id: "node-a",
      interface_uid: "ifindex:38",
      metrics_enabled: true,
      metrics_selected: ["ifInErrors"],
      sysmon_metrics_selected: ["network.packets_recv"],
      metric_thresholds: %{},
      tags: ["edge"]
    }

    for {action, attrs, submitted?} <- [
          {:update, %{metrics_selected: ["ifInErrors"]}, true},
          {:update, %{metrics_enabled: true}, true},
          {:set_metrics_enabled, %{enabled: true}, true},
          {:update, %{sysmon_metrics_selected: ["network.packets_recv"]}, false},
          {:update, %{sysmon_metrics_selected: []}, false},
          {:update, %{metric_thresholds: %{}}, false},
          {:update, %{tags: ["edge"]}, false}
        ] do
      changeset =
        Ash.Changeset.for_update(stored, action, attrs,
          actor: SystemActor.system(:interface_settings_test)
        )

      assert changeset.valid?
      assert InterfaceMetrics.selection_supplied?(changeset) == submitted?
    end
  end

  test "an update cannot add an agent counter to the SNMP selection, and keeps a stored one" do
    update = fn enabled, stored, attrs ->
      Ash.Changeset.for_update(
        %InterfaceSettings{
          device_id: "node-a",
          interface_uid: "ifindex:38",
          metrics_enabled: enabled,
          metrics_selected: stored
        },
        :update,
        attrs,
        actor: SystemActor.system(:interface_settings_test)
      )
    end

    for names <- [["network.packets_recv"], ["ifInErrors", "network.packets_recv"]],
        {enabled, stored} <- [{true, ["ifInErrors"]}, {false, []}],
        attrs <- [%{}, %{metrics_enabled: true}, %{metrics_enabled: false}] do
      changeset = update.(enabled, stored, Map.put(attrs, :metrics_selected, names))
      assert [%{field: :metrics_selected, message: message}] = changeset.errors
      assert message =~ "sysmon_metrics_selected: network.packets_recv"

      assert update.(true, names, Map.put(attrs, :metrics_selected, names)).valid?
    end
  end

  test "gNMI chart selection edits bypass SNMP OID resolution and polling sync without clearing SNMP groups" do
    actor = SystemActor.system(:interface_settings_test)
    snmp_group = %{"id" => "snmp-1", "name" => "Errors", "metrics" => ["ifInErrors"]}

    stored = %InterfaceSettings{
      device_id: "node-a",
      interface_uid: "ifindex:38",
      metrics_enabled: false,
      metrics_selected: [],
      metric_groups: [snmp_group]
    }

    for attrs <- [
          %{
            metrics_enabled: true,
            metrics_selected: ["gnmi.interface.in_octets", "gnmi.interface.out_octets"]
          },
          %{metrics_enabled: false, metrics_selected: []}
        ] do
      changeset =
        Ash.Changeset.for_update(
          stored,
          :update,
          attrs,
          actor: actor,
          context: %{metric_source: :gnmi}
        )

      assert changeset.valid?
      assert changeset.before_action == []
      assert Ash.Changeset.get_attribute(changeset, :metrics_enabled) == attrs.metrics_enabled
      assert Ash.Changeset.get_attribute(changeset, :metrics_selected) == attrs.metrics_selected
      assert Ash.Changeset.get_attribute(changeset, :metric_groups) == [snmp_group]
      refute Map.has_key?(changeset.context, :stored_snmp_settings)

      saved = struct(InterfaceSettings, changeset.attributes)

      %{after_action: [snmp_hook]} =
        SyncSnmpInterfaceConfig.change(%{changeset | after_action: []}, [], %{})

      assert snmp_hook.(changeset, saved) == {:ok, saved}

      %{after_action: [rule_hook]} =
        SyncMetricEventRules.change(%{changeset | after_action: []}, [], %{})

      assert rule_hook.(changeset, saved) == {:ok, saved}
    end
  end

  test "a save without SNMP settings passes the rule and polling syncs untouched" do
    group = %{"id" => "host", "name" => "Packets", "metrics" => ["network.packets_recv"]}

    for attrs <- [
          %{sysmon_metrics_selected: ["network.packets_recv"]},
          %{metric_groups: [group]},
          %{tags: ["edge"]},
          %{internet_egress: true},
          %{favorited: true}
        ],
        sync <- [SyncMetricEventRules, SyncSnmpInterfaceConfig] do
      changeset =
        Ash.Changeset.for_create(
          InterfaceSettings,
          :upsert,
          Map.merge(%{device_id: "node-a", interface_uid: "ifindex:38"}, attrs),
          actor: SystemActor.system(:interface_settings_test)
        )

      assert changeset.valid?
      saved = struct(InterfaceSettings, changeset.attributes)
      %{after_action: [hook]} = sync.change(%{changeset | after_action: []}, [], %{})
      assert hook.(changeset, saved) == {:ok, saved}
    end
  end

  test "SNMP selections compare by what is collected, not by order or a disabled remainder" do
    on = &%{metrics_enabled: true, metrics_selected: &1}
    off = &%{metrics_enabled: &1, metrics_selected: &2}
    both = on.(["ifInErrors", "ifInOctets"])

    assert InterfaceMetrics.same_selection?(both, on.(["ifInOctets", "ifInErrors", "ifInOctets"]))
    assert InterfaceMetrics.same_selection?(off.(false, ["ifInErrors"]), off.(nil, nil))

    refute InterfaceMetrics.same_selection?(both, on.(["ifInErrors"]))
    refute InterfaceMetrics.same_selection?(both, off.(false, both.metrics_selected))
    refute InterfaceMetrics.same_selection?(on.([]), off.(false, []))
  end

  test "thresholds compare by stored value, whatever their key types" do
    stored = &%{metric_thresholds: &1}
    saved = stored.(%{"ifInErrors" => %{"comparison" => "gt", "value" => 5}})

    assert InterfaceMetrics.same_thresholds?(
             saved,
             stored.(%{ifInErrors: %{value: 5, comparison: :gt}})
           )

    assert InterfaceMetrics.same_thresholds?(stored.(nil), stored.(%{}))
    refute InterfaceMetrics.same_thresholds?(saved, stored.(%{}))

    refute InterfaceMetrics.same_thresholds?(
             saved,
             stored.(%{"ifInErrors" => %{"comparison" => "gt", "value" => 9}})
           )
  end

  test "only a threshold on a collected counter that can be compared is evaluated" do
    limit = %{"comparison" => "gt", "value" => 5}
    percentage = Map.put(limit, "threshold_type", "percentage")
    octets = ["ifInOctets"]

    for {selected, name, config, evaluated?} <- [
          {octets, "ifInOctets", limit, true},
          {[:ifInOctets], "ifInOctets", %{comparison: :gt, value: "5", enabled: "true"}, true},
          {octets, "ifInOctets", %{limit | "comparison" => "GTE"}, true},
          {octets, "ifInOctets", percentage, true},
          {["ifInErrors"], "ifInErrors", limit, true},
          {["ifInErrors"], "ifInErrors", percentage, false},
          {octets, "ifHCInOctets", limit, false},
          {["ifHCInOctets"], "ifInOctets", limit, false},
          {[], "ifInOctets", limit, false},
          {nil, "ifInOctets", limit, false},
          {["network.bytes_recv"], "network.bytes_recv", limit, false},
          {octets, "ifInOctets", Map.put(limit, "enabled", false), false},
          {octets, "ifInOctets", Map.put(limit, "enabled", "false"), false},
          {octets, "ifInOctets", Map.put(limit, "enabled", "Yes"), true},
          {octets, "ifInOctets", Map.put(limit, "enabled", 0), false},
          {octets, "ifInOctets", Map.put(limit, "enabled", []), false},
          {octets, "ifInOctets", Map.put(limit, "enabled", %{}), false},
          {octets, "ifInOctets", %{limit | "value" => "500oops"}, false},
          {octets, "ifInOctets", %{limit | "value" => " 500.5 "}, true},
          {octets, "ifInOctets", %{limit | "comparison" => ""}, false},
          {octets, "ifInOctets", %{limit | "comparison" => "above"}, false},
          {octets, "ifInOctets", %{limit | "comparison" => nil}, false},
          {octets, "ifInOctets", %{limit | "comparison" => %{"op" => "gt"}}, false},
          {octets, "ifInOctets", %{limit | "comparison" => ["gt"]}, false},
          {octets, "ifInOctets", %{limit | "comparison" => 1}, false},
          {octets, "ifInOctets", %{limit | "value" => nil}, false},
          {octets, "ifInOctets", %{limit | "value" => "many"}, false},
          {octets, "ifInOctets", "gt 5", false},
          {octets, "ifInOctets", nil, false}
        ] do
      assert {selected, name, config,
              InterfaceMetrics.evaluated_threshold?(selected, name, config)} ==
               {selected, name, config, evaluated?}
    end
  end

  test "a stored duration counts its leading whole seconds and is never negative" do
    for {stored, seconds} <- [
          {120, 120},
          {"120", 120},
          {"+120", 120},
          {"120s", 120},
          {"soon", 0},
          {-5, 0},
          {"-5", 0},
          {nil, 0},
          {[120], 0}
        ] do
      assert {stored, InterfaceMetrics.duration_seconds(stored)} == {stored, seconds}
    end
  end

  test "a link speed is the first positive one reported" do
    for {interface, speed} <- [
          {%{"speed_bps" => 8_000, "if_speed" => 4_000}, 8_000},
          {%{"speed_bps" => 0, "if_speed" => 4_000}, 4_000},
          {%{speed_bps: 0, if_speed: 4_000}, 4_000},
          {%{speed_bps: -1, if_speed: 0}, nil},
          {%{"speed_bps" => nil}, nil},
          {nil, nil}
        ] do
      assert {interface, InterfaceMetrics.link_speed_bps(interface)} == {interface, speed}
    end
  end

  test "an update cannot add a percentage to a counter that is not octets, and keeps a stored one" do
    percentage = &%{"threshold_type" => "percentage", "comparison" => "gt", "value" => &1}
    absolute = %{"threshold_type" => "absolute", "comparison" => "gt", "value" => 5}
    stored = %{"ifInErrors" => percentage.(80), "ifOutDiscards" => absolute}

    update = fn thresholds ->
      %InterfaceSettings{device_id: "node-a", interface_uid: "ifindex:38"}
      |> Map.put(:metric_thresholds, stored)
      |> Ash.Changeset.for_update(:update, %{metric_thresholds: thresholds},
        actor: SystemActor.system(:interface_settings_test)
      )
    end

    for {name, config} <- [
          {"ifHCInOctets", percentage.(80)},
          {"ifInErrors", percentage.(70)},
          {"ifInErrors", absolute}
        ] do
      changeset = update.(Map.put(stored, name, config))
      assert changeset.valid?
      assert changeset.attributes.metric_thresholds[name] == config
    end

    for name <- ~w(ifOutDiscards ifHCInUcastPkts ifOutErrors) do
      changeset = update.(Map.put(stored, name, percentage.(80)))
      assert [%{field: :metric_thresholds, message: message}] = changeset.errors
      assert message =~ name
      refute message =~ "ifInErrors"
    end
  end

  test "selections and thresholds are never written by an update that cannot see the stored ones" do
    build = &Ash.Changeset.fully_atomic_changeset(InterfaceSettings, &1, &2, [])
    threshold = %{"threshold_type" => "percentage", "comparison" => "gt", "value" => 80}

    for {action, attrs} <- [
          {:update, %{metric_thresholds: %{"ifInErrors" => threshold}}},
          {:update, %{metrics_enabled: false}},
          {:update, %{metrics_selected: []}},
          {:update, %{sysmon_metrics_selected: []}},
          {:set_metrics_enabled, %{enabled: false}}
        ] do
      assert {:not_atomic, _} = build.(action, attrs)
    end

    assert %Ash.Changeset{valid?: true} = build.(:update, %{tags: ["edge"]})
  end

  test "an update that disables one source clears only that source's chart groups" do
    host = %{"id" => "host", "metrics" => ["network.packets_recv"]}
    port = %{"id" => "port", "metrics" => ["ifInErrors"]}

    stored = %InterfaceSettings{
      device_id: "node-a",
      interface_uid: "ifindex:38",
      metrics_enabled: true,
      metrics_selected: ["ifInErrors"],
      sysmon_metrics_selected: ["network.packets_recv"],
      metric_groups: [host, port]
    }

    for {action, attrs, kept} <- [
          {:update, %{metrics_enabled: false}, [host]},
          {:set_metrics_enabled, %{enabled: false}, [host]},
          {:update, %{sysmon_metrics_selected: []}, [port]},
          {:set_metrics_enabled, %{enabled: true}, [host, port]},
          {:update, %{sysmon_metrics_selected: ["network.bytes_recv"]}, [host, port]}
        ] do
      changeset =
        Ash.Changeset.for_update(stored, action, attrs,
          actor: SystemActor.system(:interface_settings_test)
        )

      assert changeset.valid?
      assert Ash.Changeset.get_attribute(changeset, :metric_groups) == kept
    end
  end

  test "a first selection uses the octet counters on offer, or every counter without them" do
    for {offered, selected} <- [
          {~w(ifInErrors ifOutOctets ifInOctets), ~w(ifInOctets ifOutOctets)},
          {~w(ifInErrors ifHCOutOctets ifHCInOctets), ~w(ifHCInOctets ifHCOutOctets)},
          {~w(ifHCInOctets ifInOctets), ~w(ifInOctets)},
          {~w(ifInErrors ifOutErrors), ~w(ifInErrors ifOutErrors)},
          {[], []}
        ] do
      assert InterfaceMetrics.default_selected(offered) == selected
    end
  end

  test "a counter is on offer only when discovery named the OID it is polled at" do
    low = %{"oid" => "1.3.6.1.2.1.2.2.1.10"}
    high = %{"oid_64bit" => "1.3.6.1.2.1.31.1.1.1.6", "supports_64bit" => true}

    catalog = [
      Map.put(low, "name", "low"),
      Jason.encode!(Map.put(high, "name", "high")),
      Map.merge(high, %{"name" => "unsupported", "supports_64bit" => false}),
      %{"name" => "blank", "oid" => ""},
      %{"name" => "missing"},
      low
    ]

    assert InterfaceMetrics.pollable_names(catalog) == ["low", "high"]
    assert InterfaceMetrics.pollable_names(nil) == []
  end

  test "enabling with no selected metrics applies the default counters" do
    assert NormalizeInterfaceMetricsConfig.normalize([], true) ==
             {InterfaceMetrics.default_selected(), true}

    assert NormalizeInterfaceMetricsConfig.normalize(nil, true) ==
             {InterfaceMetrics.default_selected(), true}
  end

  test "keeps an explicit selection when collection is enabled" do
    assert NormalizeInterfaceMetricsConfig.normalize(["ifHCInOctets"], true) ==
             {["ifHCInOctets"], true}
  end

  test "disabling clears the selection" do
    assert NormalizeInterfaceMetricsConfig.normalize(["ifInOctets"], false) == {[], false}
  end

  test "nil enabled follows whether any metrics are selected" do
    assert NormalizeInterfaceMetricsConfig.normalize(["ifOutOctets"], nil) ==
             {["ifOutOctets"], true}

    assert NormalizeInterfaceMetricsConfig.normalize([], nil) == {[], false}
  end
end
