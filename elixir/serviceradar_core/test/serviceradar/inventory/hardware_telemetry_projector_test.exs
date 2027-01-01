defmodule ServiceRadar.Inventory.HardwareTelemetryProjectorTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DeviceSensor
  alias ServiceRadar.Inventory.HardwareEntity
  alias ServiceRadar.Inventory.HardwareResource
  alias ServiceRadar.Inventory.HardwareTelemetryProjector
  alias ServiceRadar.Inventory.Transceiver

  @ts ~U[2026-12-31 12:00:00Z]

  test "projects sysUpTime, ENTITY-MIB, ENTITY-SENSOR-MIB, Juniper DOM, and Arista TCAM rows" do
    rows = [
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{
          "oid" => ".1.3.6.1.2.1.1.3.0",
          "data_type" => "timeticks",
          "raw_value" => "360000"
        }
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.7.1", "raw_value" => "Chassis"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.5.1", "raw_value" => "3"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.16.1", "raw_value" => "1"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.99.1.1.1.1.102", "raw_value" => "8"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.99.1.1.1.2.102", "raw_value" => "9"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.99.1.1.1.3.102", "raw_value" => "1"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.99.1.1.1.4.102", "raw_value" => "315"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.99.1.1.1.5.102", "raw_value" => "1"}
      },
      # Juniper DOM: col 5 RX, col 6 bias (0.001 mA), col 9 RX high alarm, col 25 voltage (0.001 V)
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.2636.3.60.1.1.1.1.5.512", "raw_value" => "-650"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.2636.3.60.1.1.1.1.6.512", "raw_value" => "15000"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.2636.3.60.1.1.1.1.9.512", "raw_value" => "200"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.2636.3.60.1.1.1.1.25.512", "raw_value" => "3310"}
      },
      # Arista TCAM: cols 1..7 (col 6 committed must NOT be mistaken for percent)
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.30065.3.22.1.1.1.1.1", "raw_value" => "TCAM"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.30065.3.22.1.1.1.2.1", "raw_value" => "IPv6 LPM"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.30065.3.22.1.1.1.3.1", "raw_value" => "Jericho0"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.30065.3.22.1.1.1.4.1", "raw_value" => "100"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.30065.3.22.1.1.1.6.1", "raw_value" => "500"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.30065.3.22.1.1.1.7.1", "raw_value" => "10000"}
      }
    ]

    proj = HardwareTelemetryProjector.build_projections(rows)

    assert [
             %{
               device_uid: "sr:leaf-lon1-01",
               uptime_seconds: 3600,
               last_reboot_at: ~U[2026-12-31 11:00:00Z]
             }
           ] =
             proj.uptimes

    assert [%{name: "Chassis", entity_class: "chassis", is_fru: true}] = proj.entities

    assert [%{sensor_index: "102", sensor_class: "temperature", value: 31.5, status: "ok"}] =
             proj.sensors

    assert [tx] = proj.transceivers
    assert_in_delta tx.rx_power_dbm, -6.5, 0.001
    assert_in_delta tx.bias_ma, 15.0, 0.001
    assert_in_delta tx.rx_high_alarm_dbm, 2.0, 0.001
    assert_in_delta tx.voltage_v, 3.31, 0.001

    assert [res] = proj.resources
    assert res.name == "TCAM / IPv6 LPM / Jericho0"
    assert res.used == 100.0
    assert res.limit_value == 10_000.0
  end

  test "projects gNMI transceiver per-lane channel readings and severity thresholds without polluting SNMP facts" do
    rows = [
      %{
        device_id: "sr:leaf-par1-01",
        timestamp: @ts,
        metadata: %{
          "oid" => "gnmi.transceiver.rx_power",
          "data_type" => "gnmi_transceiver",
          "component" => "Ethernet1/1",
          "channel" => "1",
          "raw_value" => "-10.0"
        }
      },
      %{
        device_id: "sr:leaf-par1-01",
        timestamp: @ts,
        metadata: %{
          "oid" => "gnmi.transceiver.rx_power",
          "data_type" => "gnmi_transceiver",
          "component" => "Ethernet1/1",
          "channel" => "2",
          "raw_value" => "3.0"
        }
      },
      %{
        device_id: "sr:leaf-par1-01",
        timestamp: @ts,
        metadata: %{
          "oid" => "gnmi.transceiver.rx_power_threshold_high",
          "data_type" => "gnmi_transceiver",
          "component" => "Ethernet1/1",
          "severity" => "CRITICAL",
          "raw_value" => "2.0"
        }
      },
      %{
        device_id: "sr:leaf-par1-01",
        timestamp: @ts,
        metadata: %{
          "oid" => "gnmi.transceiver.rx_power_threshold_low",
          "data_type" => "gnmi_transceiver",
          "component" => "Ethernet1/1",
          "severity" => "WARNING",
          "raw_value" => "-18.0"
        }
      }
    ]

    assert Enum.all?(rows, &HardwareTelemetryProjector.synthetic_telemetry_row?/1)

    proj = HardwareTelemetryProjector.build_projections(rows)
    assert [tx] = proj.transceivers
    assert tx.if_name == "Ethernet1/1"
    assert tx.source == "gnmi"
    assert tx.rx_high_alarm_dbm == 2.0
    assert tx.rx_low_warn_dbm == -18.0
    assert tx.lane_updates[1]["rx_power_dbm"] == -10.0
    assert tx.lane_updates[2]["rx_power_dbm"] == 3.0
  end

  test "preserves counter unit and unknown status for incomplete Arista resources and enforces read-only policies" do
    rows = [
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        value: 0.0,
        metadata: %{
          "oid" => "metrics.hardware.resources:hardware.resource.utilization_pct",
          "non_numeric" => "true",
          "raw_value" => "unknown",
          "meta" => %{
            "resource_key" => "arista_hw_1",
            "name" => "TCAM / Missing InUse",
            "category" => "tcam",
            "limit_value" => "10000",
            "unit" => "entries",
            "utilization_known" => "false"
          }
        }
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        value: 1.0,
        metadata: %{
          "oid" => "metrics.hardware.resources:hardware.resource.utilization_pct",
          "raw_value" => "1",
          "meta" => %{
            "resource_key" => "arista_hw_2",
            "name" => "TCAM / IPv6 LPM",
            "category" => "tcam",
            "used" => "100",
            "limit_value" => "10000",
            "unit" => "entries"
          }
        }
      },
      # Direct Arista OID row with zero max capacity
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.30065.3.22.1.1.1.1.3", "raw_value" => "LOU"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.30065.3.22.1.1.1.4.3", "raw_value" => "10"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.30065.3.22.1.1.1.7.3", "raw_value" => "0"}
      }
    ]

    proj = HardwareTelemetryProjector.build_projections(rows)
    by_key = Map.new(proj.resources, &{&1.resource_key, &1})

    assert by_key["arista_hw_1"].used == nil
    assert by_key["arista_hw_1"].limit_value == 10_000.0
    assert by_key["arista_hw_1"].utilization_pct == nil
    assert by_key["arista_hw_1"].unit == "entries"

    assert by_key["arista_hw_2"].used == 100.0
    assert by_key["arista_hw_2"].limit_value == 10_000.0
    assert by_key["arista_hw_2"].utilization_pct == 1.0
    assert by_key["arista_hw_2"].unit == "entries"

    assert by_key["arista_hw_3"].used == 10.0
    assert by_key["arista_hw_3"].limit_value == nil
    assert by_key["arista_hw_3"].utilization_pct == nil

    # HardwareResource :upsert changeset keeps utilization_pct nil and status "unknown"
    # when usage or positive capacity is absent, even if 0.0 is supplied.
    cs =
      Ash.Changeset.for_create(
        HardwareResource,
        :upsert,
        %{
          device_uid: "sr:leaf-lon1-01",
          resource_key: "arista_hw_1",
          name: "TCAM / Missing InUse",
          used: nil,
          limit_value: 10_000.0,
          utilization_pct: 0.0,
          unit: "entries"
        }
      )

    assert Ash.Changeset.get_attribute(cs, :utilization_pct) == nil
    assert Ash.Changeset.get_attribute(cs, :status) == "unknown"

    # The 4 projection-owned resources have no destroy action and disallow non-system creates.
    for resource <- [DeviceSensor, HardwareEntity, HardwareResource, Transceiver] do
      assert Ash.Resource.Info.action(resource, :destroy) == nil
      assert Ash.can?({resource, :upsert}, %{role: :operator}) == false
      assert Ash.can?({resource, :upsert}, %{role: :admin}) == false
    end
  end

  test "projects Cisco entity sensor thresholds and escalates status on both OID and envelope paths" do
    cisco_template =
      Enum.find(
        ServiceRadar.SNMPProfiles.BuiltinTemplates.NetworkVendors.seeded(),
        &(&1.vendor == "Cisco")
      )

    cisco_oids = Enum.map(cisco_template.oids, & &1.oid)
    assert ".1.3.6.1.4.1.9.9.91.1.2.1.1.2" in cisco_oids
    assert ".1.3.6.1.4.1.9.9.91.1.2.1.1.3" in cisco_oids
    assert ".1.3.6.1.4.1.9.9.91.1.2.1.1.4" in cisco_oids
    assert ".1.3.6.1.4.1.9.9.91.1.2.1.1.5" in cisco_oids

    rows = [
      # Direct Cisco SNMP OID walk: 78.5 C with operStatus=1 (ok), high_warn=65.0 C, high_alarm=75.0 C
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.1.1.1.1.201", "raw_value" => "8"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.1.1.1.2.201", "raw_value" => "9"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.1.1.1.3.201", "raw_value" => "1"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.1.1.1.4.201", "raw_value" => "785"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.1.1.1.5.201", "raw_value" => "1"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.2.1.1.2.201.1", "raw_value" => "10"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.2.1.1.3.201.1", "raw_value" => "4"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.2.1.1.4.201.1", "raw_value" => "650"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.2.1.1.2.201.2", "raw_value" => "30"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.2.1.1.3.201.2", "raw_value" => "4"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.2.1.1.4.201.2", "raw_value" => "750"}
      },
      # Mapper envelope path: 68.0 C with oper status "ok" and high_warn=65.0, high_alarm=75.0
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        value: 68.0,
        metadata: %{
          "oid" => "metrics.hardware.sensors:hardware.sensor.temperature",
          "raw_value" => "68",
          "meta" => %{
            "sensor_index" => "202",
            "name" => "Outlet Temp",
            "sensor_class" => "temperature",
            "unit" => "Cel",
            "status" => "ok",
            "high_warn" => "65",
            "high_alarm" => "75"
          }
        }
      }
    ]

    proj = HardwareTelemetryProjector.build_projections(rows)
    by_idx = Map.new(proj.sensors, &{&1.sensor_index, &1})

    assert_in_delta by_idx["201"].value, 78.5, 0.001
    assert_in_delta by_idx["201"].high_warn, 65.0, 0.001
    assert_in_delta by_idx["201"].high_alarm, 75.0, 0.001
    assert by_idx["201"].status == "alert"

    assert_in_delta by_idx["202"].value, 68.0, 0.001
    assert_in_delta by_idx["202"].high_warn, 65.0, 0.001
    assert_in_delta by_idx["202"].high_alarm, 75.0, 0.001
    assert by_idx["202"].status == "warning"
  end

  test "does not double-scale normalized periodic Juniper DOM gauges and resolves canonical if_name" do
    rows = [
      %{
        device_id: "sr:jnx-leaf-01",
        metric_name: "transceiver.rx_power_dbm",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.2636.3.60.1.1.1.1.5.512", "raw_value" => "-6.5"}
      },
      %{
        device_id: "sr:jnx-leaf-01",
        metric_name: "transceiver.bias_ma",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.2636.3.60.1.1.1.1.6.512", "raw_value" => "15"}
      },
      %{
        device_id: "sr:jnx-leaf-01",
        metric_name: "transceiver.tx_power_dbm",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.2636.3.60.1.1.1.1.7.512", "raw_value" => "-2.1"}
      },
      %{
        device_id: "sr:jnx-leaf-01",
        metric_name: "transceiver.voltage_v",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.2636.3.60.1.1.1.1.25.512", "raw_value" => "3.31"}
      }
    ]

    proj =
      HardwareTelemetryProjector.build_projections(rows,
        if_names: %{{"sr:jnx-leaf-01", 512} => "xe-0/0/1"}
      )

    assert [tx] = proj.transceivers
    assert tx.if_name == "xe-0/0/1"
    assert tx.if_index == 512
    assert_in_delta tx.rx_power_dbm, -6.5, 0.001
    assert_in_delta tx.bias_ma, 15.0, 0.001
    assert_in_delta tx.tx_power_dbm, -2.1, 0.001
    assert_in_delta tx.voltage_v, 3.31, 0.001
  end

  test "reconstructs partial periodic SNMP sensor, entity, and Arista updates from persisted facts" do
    persisted = [
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: ~U[2026-12-31 11:55:00Z],
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.7.1", "raw_value" => "Chassis"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: ~U[2026-12-31 11:55:00Z],
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.5.1", "raw_value" => "3"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: ~U[2026-12-31 11:55:00Z],
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.16.1", "raw_value" => "1"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: ~U[2026-12-31 11:55:00Z],
        metadata: %{"oid" => "1.3.6.1.2.1.99.1.1.1.1.102", "raw_value" => "8"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: ~U[2026-12-31 11:55:00Z],
        metadata: %{"oid" => "1.3.6.1.2.1.99.1.1.1.2.102", "raw_value" => "9"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: ~U[2026-12-31 11:55:00Z],
        metadata: %{"oid" => "1.3.6.1.2.1.99.1.1.1.3.102", "raw_value" => "1"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: ~U[2026-12-31 11:55:00Z],
        metadata: %{"oid" => "1.3.6.1.2.1.99.1.1.1.4.102", "raw_value" => "315"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: ~U[2026-12-31 11:55:00Z],
        metadata: %{"oid" => "1.3.6.1.2.1.99.1.1.1.5.102", "raw_value" => "1"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: ~U[2026-12-31 11:55:00Z],
        metadata: %{"oid" => "1.3.6.1.4.1.30065.3.22.1.1.1.1.1", "raw_value" => "TCAM"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: ~U[2026-12-31 11:55:00Z],
        metadata: %{"oid" => "1.3.6.1.4.1.30065.3.22.1.1.1.7.1", "raw_value" => "10000"}
      }
    ]

    # Only changed OIDs arrive in the partial poll
    incoming = [
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.99.1.1.1.4.102", "raw_value" => "320"}
      },
      %{
        device_id: "sr:leaf-lon1-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.30065.3.22.1.1.1.4.1", "raw_value" => "250"}
      }
    ]

    proj = HardwareTelemetryProjector.build_projections(incoming, persisted_facts: persisted)
    assert proj.entities == []

    assert [%{sensor_index: "102", sensor_class: "temperature", value: 32.0, status: "ok"}] =
             proj.sensors

    assert [%{resource_key: "arista_hw_1", name: "TCAM", used: 250.0, limit_value: 10_000.0}] =
             proj.resources
  end

  test "projects gNMI transceiver metadata, OpenConfig platform telemetry, and Cisco periodic optical DOM" do
    rows = [
      %{
        device_id: "sr:gnmi-leaf-01",
        timestamp: @ts,
        metadata: %{
          "oid" => "gnmi.transceiver.form_factor",
          "data_type" => "gnmi_transceiver",
          "component" => "Ethernet1/1",
          "raw_value" => "QSFP28"
        }
      },
      %{
        device_id: "sr:gnmi-leaf-01",
        timestamp: @ts,
        metadata: %{
          "oid" => "gnmi.transceiver.vendor",
          "data_type" => "gnmi_transceiver",
          "component" => "Ethernet1/1",
          "raw_value" => "SyntheticOptics"
        }
      },
      %{
        device_id: "sr:gnmi-leaf-01",
        timestamp: @ts,
        metadata: %{
          "oid" => "gnmi.transceiver.part_number",
          "data_type" => "gnmi_transceiver",
          "component" => "Ethernet1/1",
          "raw_value" => "QSFP-100G-LR4"
        }
      },
      %{
        device_id: "sr:gnmi-leaf-01",
        timestamp: @ts,
        metadata: %{
          "oid" => "gnmi.transceiver.serial_number",
          "data_type" => "gnmi_transceiver",
          "component" => "Ethernet1/1",
          "raw_value" => "SYN-GNMI-001"
        }
      },
      %{
        device_id: "sr:gnmi-leaf-01",
        timestamp: @ts,
        metadata: %{
          "oid" => "gnmi.platform.component.type",
          "data_type" => "gnmi_platform",
          "component" => "FanTray1",
          "raw_value" => "OPENCONFIG_HARDWARE_COMPONENT:FAN"
        }
      },
      %{
        device_id: "sr:gnmi-leaf-01",
        timestamp: @ts,
        metadata: %{
          "oid" => "gnmi.platform.fan.speed",
          "data_type" => "gnmi_platform",
          "component" => "FanTray1",
          "raw_value" => "6200"
        }
      },
      %{
        device_id: "sr:gnmi-leaf-01",
        timestamp: @ts,
        metadata: %{
          "oid" => "gnmi.platform.cpu.utilization",
          "data_type" => "gnmi_platform",
          "component" => "Supervisor0",
          "raw_value" => "31.5"
        }
      },
      # Periodic Cisco optical sensor correlated via ENTITY-MIB
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{
          "oid" => "1.3.6.1.2.1.47.1.1.1.1.7.100",
          "raw_value" => "TenGigabitEthernet1/0/1"
        }
      },
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.5.100", "raw_value" => "10"}
      },
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.7.101", "raw_value" => "SFP+-10G-LR"}
      },
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.4.101", "raw_value" => "100"}
      },
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.5.101", "raw_value" => "9"}
      },
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.11.101", "raw_value" => "SYN-CISCO-99"}
      },
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.7.102", "raw_value" => "Te1/0/1 RX Power"}
      },
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.2.1.47.1.1.1.1.4.102", "raw_value" => "101"}
      },
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.1.1.1.1.102", "raw_value" => "14"}
      },
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.1.1.1.2.102", "raw_value" => "9"}
      },
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.1.1.1.3.102", "raw_value" => "1"}
      },
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.1.1.1.4.102", "raw_value" => "-74"}
      },
      %{
        device_id: "sr:cisco-01",
        timestamp: @ts,
        metadata: %{"oid" => "1.3.6.1.4.1.9.9.91.1.1.1.1.5.102", "raw_value" => "1"}
      }
    ]

    proj = HardwareTelemetryProjector.build_projections(rows)
    tx_by_dev = Map.new(proj.transceivers, &{&1.device_uid, &1})

    assert tx_by_dev["sr:gnmi-leaf-01"].form_factor == "QSFP28"
    assert tx_by_dev["sr:gnmi-leaf-01"].vendor == "SyntheticOptics"
    assert tx_by_dev["sr:gnmi-leaf-01"].part_number == "QSFP-100G-LR4"
    assert tx_by_dev["sr:gnmi-leaf-01"].serial_number == "SYN-GNMI-001"

    assert tx_by_dev["sr:cisco-01"].if_name == "TenGigabitEthernet1/0/1"
    assert tx_by_dev["sr:cisco-01"].form_factor == "SFP+"
    assert tx_by_dev["sr:cisco-01"].serial_number == "SYN-CISCO-99"
    assert_in_delta tx_by_dev["sr:cisco-01"].rx_power_dbm, -7.4, 0.001

    assert Enum.any?(
             proj.entities,
             &(&1.device_uid == "sr:gnmi-leaf-01" and &1.entity_class == "fan")
           )

    assert Enum.any?(
             proj.sensors,
             &(&1.device_uid == "sr:gnmi-leaf-01" and &1.sensor_class == "fan" and
                 &1.value == 6200.0)
           )

    assert Enum.any?(
             proj.resources,
             &(&1.device_uid == "sr:gnmi-leaf-01" and &1.category == "cpu" and
                 &1.utilization_pct == 31.5)
           )
  end
end
