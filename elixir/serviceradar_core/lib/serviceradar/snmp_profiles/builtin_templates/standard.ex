defmodule ServiceRadar.SNMPProfiles.BuiltinTemplates.Standard do
  @moduledoc false

  @system_uptime_id "d0c37992-79a2-4432-81ba-3619a57a2671"
  @interface_counters_id "8d2b2e79-952f-4208-9816-aa1c600e1be1"
  @system_information_id "387a23a7-c135-4081-b7fa-1019e3d99d0e"
  @interface_statistics_id "9bb55ab7-63d7-4d9b-a571-3c9b15ab949d"
  @hc_interface_statistics_id "b07fa167-3809-427c-9c96-776e161a433c"
  @ip_statistics_id "696daa16-e014-483d-b4cd-9ea97fcc8f12"
  @tcp_statistics_id "89112d56-c24f-4134-bbe4-09cd1f049c1d"
  @snmp_statistics_id "c8b96506-24a0-4427-8396-8a48a7011a92"
  @host_resources_id "f4d62e7b-3f10-4a8e-9b2a-7c51e0f23b11"
  @entity_inventory_id "a8c3f120-7b64-4e52-8d91-3e20b7a4c612"
  @entity_sensors_id "b9d40231-8c75-4f63-9ea2-4f31c8b5d723"

  def default_profile_template_ids, do: [@system_uptime_id, @interface_counters_id]

  defp walk(oid), do: Map.put(oid, :mode, "walk")

  # Standard MIB-II / IF-MIB templates. These are seeded, so every OID must be
  # pollable through a profile: scalars end in `.0` and are read with a GET;
  # table columns are walked.
  def all do
    [
      %{
        id: @system_uptime_id,
        name: "System Uptime",
        description:
          "Time since the SNMP agent last restarted, in seconds (MIB-II sysUpTime). " <>
            "Polled by the default SNMP profile.",
        vendor: "Standard",
        category: "System",
        oids: [
          %{
            oid: ".1.3.6.1.2.1.1.3.0",
            name: "sysUpTime",
            data_type: "gauge",
            scale: 0.01,
            delta: false
          }
        ]
      },
      %{
        id: @interface_counters_id,
        name: "Interface Counters",
        description:
          "Per-interface 64-bit traffic and unicast packet counters, errors, discards and " <>
            "operational status, walked from IF-MIB. Polled by the default SNMP profile. " <>
            "SNMPv1-only devices have no 64-bit counters; attach Interface Statistics for them.",
        vendor: "Standard",
        category: "Network",
        oids:
          Enum.map(
            [
              %{
                oid: ".1.3.6.1.2.1.31.1.1.1.6",
                name: "ifHCInOctets",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.31.1.1.1.10",
                name: "ifHCOutOctets",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.31.1.1.1.7",
                name: "ifHCInUcastPkts",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.31.1.1.1.11",
                name: "ifHCOutUcastPkts",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.2.2.1.14",
                name: "ifInErrors",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.2.2.1.20",
                name: "ifOutErrors",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.2.2.1.13",
                name: "ifInDiscards",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.2.2.1.19",
                name: "ifOutDiscards",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.2.2.1.8",
                name: "ifOperStatus",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              }
            ],
            &walk/1
          )
      },
      %{
        id: @system_information_id,
        name: "System Information",
        description: "Basic system identification and uptime (MIB-II system group)",
        vendor: "Standard",
        category: "System",
        oids: [
          %{
            oid: ".1.3.6.1.2.1.1.1.0",
            name: "sysDescr",
            data_type: "string",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.1.3.0",
            name: "sysUpTime",
            data_type: "gauge",
            scale: 0.01,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.1.5.0",
            name: "sysName",
            data_type: "string",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.1.6.0",
            name: "sysLocation",
            data_type: "string",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.1.4.0",
            name: "sysContact",
            data_type: "string",
            scale: 1.0,
            delta: false
          }
        ]
      },
      %{
        id: @interface_statistics_id,
        name: "Interface Statistics",
        description:
          "32-bit interface traffic and status counters, walked from the MIB-II interfaces " <>
            "table. For devices without IF-MIB 64-bit counters.",
        vendor: "Standard",
        category: "Network",
        oids:
          Enum.map(
            [
              %{
                oid: ".1.3.6.1.2.1.2.2.1.10",
                name: "ifInOctets",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.2.2.1.16",
                name: "ifOutOctets",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.2.2.1.8",
                name: "ifOperStatus",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.2.2.1.5",
                name: "ifSpeed",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.2.2.1.7",
                name: "ifAdminStatus",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.2.2.1.14",
                name: "ifInErrors",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.2.2.1.20",
                name: "ifOutErrors",
                data_type: "counter",
                scale: 1.0,
                delta: true
              }
            ],
            &walk/1
          )
      },
      %{
        id: @hc_interface_statistics_id,
        name: "High-Capacity Interface Statistics",
        description: "64-bit interface counters and speed for high-speed interfaces (IF-MIB)",
        vendor: "Standard",
        category: "Network",
        oids:
          Enum.map(
            [
              %{
                oid: ".1.3.6.1.2.1.31.1.1.1.6",
                name: "ifHCInOctets",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.31.1.1.1.10",
                name: "ifHCOutOctets",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.31.1.1.1.7",
                name: "ifHCInUcastPkts",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.31.1.1.1.11",
                name: "ifHCOutUcastPkts",
                data_type: "counter",
                scale: 1.0,
                delta: true
              },
              %{
                oid: ".1.3.6.1.2.1.31.1.1.1.15",
                name: "ifHighSpeed",
                data_type: "gauge",
                scale: 1_000_000.0,
                delta: false
              }
            ],
            &walk/1
          )
      },
      %{
        id: @ip_statistics_id,
        name: "IP Statistics",
        description: "IP layer traffic and forwarding statistics (IP-MIB)",
        vendor: "Standard",
        category: "Network",
        oids: [
          %{
            oid: ".1.3.6.1.2.1.4.3.0",
            name: "ipInReceives",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.2.1.4.10.0",
            name: "ipOutRequests",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.2.1.4.8.0",
            name: "ipInDiscards",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.2.1.4.6.0",
            name: "ipForwDatagrams",
            data_type: "counter",
            scale: 1.0,
            delta: true
          }
        ]
      },
      %{
        id: @tcp_statistics_id,
        name: "TCP Statistics",
        description: "TCP connection and segment counters (TCP-MIB)",
        vendor: "Standard",
        category: "Network",
        oids: [
          %{
            oid: ".1.3.6.1.2.1.6.9.0",
            name: "tcpCurrEstab",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.6.10.0",
            name: "tcpInSegs",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.2.1.6.11.0",
            name: "tcpOutSegs",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.2.1.6.12.0",
            name: "tcpRetransSegs",
            data_type: "counter",
            scale: 1.0,
            delta: true
          }
        ]
      },
      %{
        id: @snmp_statistics_id,
        name: "SNMP Statistics",
        description: "SNMP agent statistics and error counters (SNMPv2-MIB)",
        vendor: "Standard",
        category: "System",
        oids: [
          %{
            oid: ".1.3.6.1.2.1.11.1.0",
            name: "snmpInPkts",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.2.1.11.2.0",
            name: "snmpOutPkts",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.2.1.11.8.0",
            name: "snmpInBadVersions",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.2.1.11.4.0",
            name: "snmpInBadCommunityNames",
            data_type: "counter",
            scale: 1.0,
            delta: true
          }
        ]
      },
      %{
        id: @host_resources_id,
        name: "Host Resources (CPU & Storage)",
        description:
          "Per-core processor load and storage allocation tables from HOST-RESOURCES-MIB.",
        vendor: "Standard",
        category: "System",
        oids:
          Enum.map(
            [
              %{
                oid: ".1.3.6.1.2.1.25.3.3.1.2",
                name: "hrProcessorLoad",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.25.2.3.1.3",
                name: "hrStorageDescr",
                data_type: "string",
                scale: 1.0,
                delta: false,
                max_rows: 128,
                walk_timeout_seconds: 10
              },
              %{
                oid: ".1.3.6.1.2.1.25.2.3.1.4",
                name: "hrStorageAllocationUnits",
                data_type: "gauge",
                scale: 1.0,
                delta: false,
                max_rows: 128,
                walk_timeout_seconds: 10
              },
              %{
                oid: ".1.3.6.1.2.1.25.2.3.1.5",
                name: "hrStorageSize",
                data_type: "gauge",
                scale: 1.0,
                delta: false,
                max_rows: 128,
                walk_timeout_seconds: 10
              },
              %{
                oid: ".1.3.6.1.2.1.25.2.3.1.6",
                name: "hrStorageUsed",
                data_type: "gauge",
                scale: 1.0,
                delta: false,
                max_rows: 128,
                walk_timeout_seconds: 10
              }
            ],
            &walk/1
          )
      },
      %{
        id: @entity_inventory_id,
        name: "Hardware Entity Inventory",
        description:
          "Chassis, linecard, module, fan, PSU, and FRU inventory walked from ENTITY-MIB.",
        vendor: "Standard",
        category: "Platform",
        oids:
          Enum.map(
            [
              %{
                oid: ".1.3.6.1.2.1.47.1.1.1.1.2",
                name: "entPhysicalDescr",
                data_type: "string",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.47.1.1.1.1.4",
                name: "entPhysicalContainedIn",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.47.1.1.1.1.5",
                name: "entPhysicalClass",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.47.1.1.1.1.7",
                name: "entPhysicalName",
                data_type: "string",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.47.1.1.1.1.8",
                name: "entPhysicalHardwareRev",
                data_type: "string",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.47.1.1.1.1.9",
                name: "entPhysicalFirmwareRev",
                data_type: "string",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.47.1.1.1.1.10",
                name: "entPhysicalSoftwareRev",
                data_type: "string",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.47.1.1.1.1.11",
                name: "entPhysicalSerialNum",
                data_type: "string",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.47.1.1.1.1.12",
                name: "entPhysicalMfgName",
                data_type: "string",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.47.1.1.1.1.13",
                name: "entPhysicalModelName",
                data_type: "string",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.47.1.1.1.1.16",
                name: "entPhysicalIsFRU",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              }
            ],
            &walk/1
          )
      },
      %{
        id: @entity_sensors_id,
        name: "Environmental & Optical Sensors",
        description:
          "Temperature, fan, PSU, voltage, current, and optical power sensors from ENTITY-SENSOR-MIB.",
        vendor: "Standard",
        category: "Environment",
        oids:
          Enum.map(
            [
              %{
                oid: ".1.3.6.1.2.1.99.1.1.1.1",
                name: "entPhySensorType",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.99.1.1.1.2",
                name: "entPhySensorScale",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.99.1.1.1.3",
                name: "entPhySensorPrecision",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.99.1.1.1.4",
                name: "entPhySensorValue",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.99.1.1.1.5",
                name: "entPhySensorOperStatus",
                data_type: "gauge",
                scale: 1.0,
                delta: false
              },
              %{
                oid: ".1.3.6.1.2.1.99.1.1.1.6",
                name: "entPhySensorUnitsDisplay",
                data_type: "string",
                scale: 1.0,
                delta: false
              }
            ],
            &walk/1
          )
      }
    ]
  end
end
