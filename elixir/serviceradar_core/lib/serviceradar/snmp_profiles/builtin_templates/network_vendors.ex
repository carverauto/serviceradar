defmodule ServiceRadar.SNMPProfiles.BuiltinTemplates.NetworkVendors do
  @moduledoc false

  # Cisco Enterprise Templates
  def cisco do
    [
      %{
        name: "CPU and Memory",
        description: "Cisco CPU utilization and memory pool statistics",
        vendor: "Cisco",
        category: "Performance",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.9.9.109.1.1.1.1.3.1",
            name: "cpmCPUTotal5sec",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.9.9.109.1.1.1.1.4.1",
            name: "cpmCPUTotal1min",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.9.9.109.1.1.1.1.5.1",
            name: "cpmCPUTotal5min",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.9.9.48.1.1.1.5.1",
            name: "ciscoMemoryPoolUsed",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.9.9.48.1.1.1.6.1",
            name: "ciscoMemoryPoolFree",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }
        ]
      },
      %{
        name: "Environment Sensors",
        description: "Cisco environmental monitoring (temperature, fans, power)",
        vendor: "Cisco",
        category: "Environment",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.9.9.13.1.3.1.3",
            name: "ciscoEnvMonTemperatureValue",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.9.9.13.1.3.1.6",
            name: "ciscoEnvMonTemperatureState",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.9.9.13.1.4.1.3",
            name: "ciscoEnvMonFanState",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.9.9.13.1.5.1.3",
            name: "ciscoEnvMonSupplyState",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }
        ]
      },
      %{
        name: "BGP Neighbors",
        description: "Cisco BGP peer state and prefix counters",
        vendor: "Cisco",
        category: "Routing",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.9.9.187.1.2.5.1.3",
            name: "cbgpPeerState",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.9.9.187.1.2.5.1.6",
            name: "cbgpPeerPrefixAccepted",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.9.9.187.1.2.5.1.7",
            name: "cbgpPeerPrefixDenied",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.4.1.9.9.187.1.2.5.1.11",
            name: "cbgpPeerPrefixAdvertised",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }
        ]
      },
      %{
        name: "Stack Status",
        description: "Cisco StackWise/VSS stack member status",
        vendor: "Cisco",
        category: "Platform",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.9.9.500.1.2.1.1.1",
            name: "cswSwitchNumCurrent",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.9.9.500.1.2.1.1.6",
            name: "cswSwitchState",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.9.9.500.1.2.1.1.7",
            name: "cswSwitchMacAddress",
            data_type: "string",
            scale: 1.0,
            delta: false
          }
        ]
      }
    ]
  end

  # Juniper Enterprise Templates
  def juniper do
    [
      %{
        name: "CPU and Memory",
        description: "Juniper routing engine CPU and memory utilization",
        vendor: "Juniper",
        category: "Performance",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.2636.3.1.13.1.8",
            name: "jnxOperatingCPU",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.2636.3.1.13.1.11",
            name: "jnxOperatingBuffer",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.2636.3.1.13.1.15",
            name: "jnxOperatingMemory",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.2636.3.1.13.1.5",
            name: "jnxOperatingDRAMSize",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }
        ]
      },
      %{
        name: "Environment Sensors",
        description: "Juniper environmental monitoring",
        vendor: "Juniper",
        category: "Environment",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.2636.3.1.13.1.7",
            name: "jnxOperatingTemp",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.2636.3.1.13.1.6",
            name: "jnxOperatingState",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.2636.3.4.1.1.1",
            name: "jnxFanOperatingState",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.2636.3.4.2.1.1",
            name: "jnxPowerSupplyOperatingState",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }
        ]
      },
      %{
        name: "BGP Neighbors",
        description: "Juniper BGP peer statistics",
        vendor: "Juniper",
        category: "Routing",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.2636.5.1.1.2.1.1.1.2",
            name: "jnxBgpM2PeerState",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.2636.5.1.1.2.6.2.1.7",
            name: "jnxBgpM2PrefixInPrefixes",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.2636.5.1.1.2.6.2.1.8",
            name: "jnxBgpM2PrefixInPrefixesAccepted",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.2636.5.1.1.2.6.2.1.10",
            name: "jnxBgpM2PrefixOutPrefixes",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }
        ]
      },
      %{
        name: "Firewall Counters",
        description: "Juniper firewall filter statistics",
        vendor: "Juniper",
        category: "Security",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.2636.3.5.2.1.4",
            name: "jnxFWCounterPacketCount",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.4.1.2636.3.5.2.1.5",
            name: "jnxFWCounterByteCount",
            data_type: "counter",
            scale: 1.0,
            delta: true
          }
        ]
      }
    ]
  end

  # Arista Enterprise Templates
  def arista do
    [
      %{
        name: "Environment Sensors",
        description: "Arista environmental monitoring (temperature, fans, power)",
        vendor: "Arista",
        category: "Environment",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.30065.3.12.1.1.1.3",
            name: "aristaEnvMonTempSensorValue",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.30065.3.12.1.1.1.5",
            name: "aristaEnvMonTempSensorState",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.30065.3.12.1.2.1.3",
            name: "aristaEnvMonFanState",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.30065.3.12.1.3.1.3",
            name: "aristaEnvMonPowerSupplyState",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }
        ]
      },
      %{
        name: "Queue Statistics",
        description: "Arista interface queue counters",
        vendor: "Arista",
        category: "Network",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.30065.3.15.1.2.1.5",
            name: "aristaQosQueueStatDropPackets",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.4.1.30065.3.15.1.2.1.6",
            name: "aristaQosQueueStatDropBytes",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.4.1.30065.3.15.1.2.1.7",
            name: "aristaQosQueueStatSentPackets",
            data_type: "counter",
            scale: 1.0,
            delta: true
          },
          %{
            oid: ".1.3.6.1.4.1.30065.3.15.1.2.1.8",
            name: "aristaQosQueueStatSentBytes",
            data_type: "counter",
            scale: 1.0,
            delta: true
          }
        ]
      },
      %{
        name: "MLAG Status",
        description: "Arista Multi-Chassis Link Aggregation status",
        vendor: "Arista",
        category: "Platform",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.30065.3.16.1.1.0",
            name: "aristaMlagDomainId",
            data_type: "string",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.30065.3.16.1.2.0",
            name: "aristaMlagLocalStatus",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.30065.3.16.1.3.0",
            name: "aristaMlagPeerLinkStatus",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }
        ]
      }
    ]
  end
end
