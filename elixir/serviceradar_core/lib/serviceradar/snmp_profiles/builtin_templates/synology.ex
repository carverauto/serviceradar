defmodule ServiceRadar.SNMPProfiles.BuiltinTemplates.Synology do
  @moduledoc """
  Optional DSM templates from the Synology DiskStation MIB Guide, chapters 3 and 4.
  https://global.download.synology.com/download/Document/Software/DeveloperGuide/Firmware/DSM/All/enu/Synology_DiskStation_MIB_Guide.pdf

  Select the groups supported by the NAS. A walk reads one column and preserves
  its row index. Serial numbers, UUIDs and per-client identities are omitted.
  """

  @spec all() :: [map()]
  def all do
    [
      health(),
      memory(),
      disks(),
      raid(),
      volumes(),
      disk_io(),
      volume_io(),
      smart(),
      ports(),
      services(),
      smb(),
      nfs(),
      flash(),
      iscsi(),
      ups(),
      expansion(),
      cluster()
    ]
  end

  defp health do
    %{
      id: "65eb8fc6-2a49-4007-bcca-27a8fa646efc",
      vendor: "Synology",
      name: "NAS Health",
      category: "System",
      description:
        "CPU and memory use, temperature, cooling, power, system state, model and DSM version.",
      oids: [
        scalar(".1.3.6.1.4.1.6574.1.1.0", "synoSystemStatus", "gauge"),
        scalar(".1.3.6.1.4.1.6574.1.2.0", "synoTemperature", "gauge"),
        scalar(".1.3.6.1.4.1.6574.1.3.0", "synoPowerStatus", "gauge"),
        scalar(".1.3.6.1.4.1.6574.1.4.1.0", "synoSystemFanStatus", "gauge"),
        scalar(".1.3.6.1.4.1.6574.1.4.2.0", "synoCpuFanStatus", "gauge"),
        scalar(".1.3.6.1.4.1.6574.1.8.0", "synoThermalStatus", "gauge"),
        scalar(".1.3.6.1.4.1.6574.1.7.1.0", "synoCpuUtilization", "gauge"),
        scalar(".1.3.6.1.4.1.6574.1.7.2.0", "synoMemUtilization", "gauge"),
        scalar(".1.3.6.1.4.1.6574.1.5.1.0", "synoModelName", "string"),
        scalar(".1.3.6.1.4.1.6574.1.5.3.0", "synoVersion", "string"),
        scalar(".1.3.6.1.4.1.6574.1.5.4.0", "synoUpgradeAvailable", "gauge")
      ]
    }
  end

  defp memory do
    %{
      id: "e6b61ac7-a0a4-4745-a08d-55657929f07f",
      vendor: "Synology",
      name: "Memory and Swap",
      category: "System",
      description: "Physical memory, swap, buffers and cache in KiB from UCD-SNMP-MIB.",
      oids: [
        scalar(".1.3.6.1.4.1.2021.4.3.0", "memTotalSwap", "gauge"),
        scalar(".1.3.6.1.4.1.2021.4.4.0", "memAvailSwap", "gauge"),
        scalar(".1.3.6.1.4.1.2021.4.5.0", "memTotalReal", "gauge"),
        scalar(".1.3.6.1.4.1.2021.4.6.0", "memAvailReal", "gauge"),
        scalar(".1.3.6.1.4.1.2021.4.14.0", "memBuffer", "gauge"),
        scalar(".1.3.6.1.4.1.2021.4.15.0", "memCached", "gauge")
      ]
    }
  end

  defp disks do
    %{
      id: "6bfdccf3-0af6-4e6a-bb3a-b5410e581412",
      vendor: "Synology",
      name: "Drive Health",
      category: "Storage",
      description:
        "Drive identity, health, temperature, bad sectors, retries and remaining life where reported.",
      oids: [
        column(".1.3.6.1.4.1.6574.2.1.1.12", "synoDiskName", "string", 128),
        column(".1.3.6.1.4.1.6574.2.1.1.3", "synoDiskModel", "string", 128),
        column(".1.3.6.1.4.1.6574.2.1.1.4", "synoDiskType", "string", 128),
        column(".1.3.6.1.4.1.6574.2.1.1.5", "synoDiskStatus", "gauge", 128),
        column(".1.3.6.1.4.1.6574.2.1.1.13", "synoDiskHealthStatus", "gauge", 128),
        column(".1.3.6.1.4.1.6574.2.1.1.6", "synoDiskTemperature", "gauge", 128),
        column(".1.3.6.1.4.1.6574.2.1.1.7", "synoDiskRole", "string", 128),
        column(".1.3.6.1.4.1.6574.2.1.1.8", "synoDiskRetry", "gauge", 128),
        column(".1.3.6.1.4.1.6574.2.1.1.9", "synoDiskBadSector", "gauge", 128),
        column(".1.3.6.1.4.1.6574.2.1.1.10", "synoDiskIdentifyFail", "gauge", 128),
        column(".1.3.6.1.4.1.6574.2.1.1.11", "synoDiskRemainLife", "gauge", 128)
      ]
    }
  end

  defp raid do
    %{
      id: "8b98de4d-1ed2-4017-84af-6b852ce54132",
      vendor: "Synology",
      name: "RAID and Pools",
      category: "Storage",
      description: "Pool health, RAID activity, spare count, free bytes and total bytes.",
      oids: [
        column(".1.3.6.1.4.1.6574.3.1.1.2", "synoRaidName", "string", 128),
        column(".1.3.6.1.4.1.6574.3.1.1.3", "synoRaidStatus", "gauge", 128),
        column(".1.3.6.1.4.1.6574.3.1.1.7", "synoRaidSummary", "gauge", 128),
        column(".1.3.6.1.4.1.6574.3.1.1.6", "synoRaidHotspareCnt", "gauge", 128),
        # The wire type is Counter64, but both capacities can decrease.
        column(".1.3.6.1.4.1.6574.3.1.1.4", "synoRaidFreeSize", "gauge", 128),
        column(".1.3.6.1.4.1.6574.3.1.1.5", "synoRaidTotalSize", "gauge", 128)
      ]
    }
  end

  defp volumes do
    %{
      id: "818e78f4-d5fc-4aa0-a2c9-122af5ade669",
      vendor: "Synology",
      name: "Volume Capacity",
      category: "Storage",
      description:
        "HOST-RESOURCES-MIB storage rows including volumes. Multiply size or used units by the row allocation unit for bytes.",
      oids: [
        column(".1.3.6.1.2.1.25.2.3.1.3", "hrStorageDescr", "string", 128),
        column(".1.3.6.1.2.1.25.2.3.1.4", "hrStorageAllocationUnits", "gauge", 128),
        column(".1.3.6.1.2.1.25.2.3.1.5", "hrStorageSize", "gauge", 128),
        column(".1.3.6.1.2.1.25.2.3.1.6", "hrStorageUsed", "gauge", 128)
      ]
    }
  end

  defp disk_io do
    %{
      id: "c793b12a-2054-4429-9e81-d61eeeeb3b3d",
      vendor: "Synology",
      name: "Drive I/O",
      category: "Storage",
      description:
        "Per-drive bytes, operations, busy time, load averages and latency in microseconds.",
      oids: [
        column(".1.3.6.1.4.1.6574.101.1.1.2", "synoStorageIODevice", "string", 128),
        column(".1.3.6.1.4.1.6574.101.1.1.12", "synoStorageIONReadX", "counter", 128),
        column(".1.3.6.1.4.1.6574.101.1.1.13", "synoStorageIONWrittenX", "counter", 128),
        column(".1.3.6.1.4.1.6574.101.1.1.15", "synoStorageIOReadsX", "counter", 128),
        column(".1.3.6.1.4.1.6574.101.1.1.16", "synoStorageIOWritesX", "counter", 128),
        column(".1.3.6.1.4.1.6574.101.1.1.17", "synoStorageIOTimeSpendRead", "counter", 128),
        column(".1.3.6.1.4.1.6574.101.1.1.18", "synoStorageIOTimeSpendWrite", "counter", 128),
        column(".1.3.6.1.4.1.6574.101.1.1.8", "synoStorageIOLA", "gauge", 128),
        column(".1.3.6.1.4.1.6574.101.1.1.9", "synoStorageIOLA1", "gauge", 128),
        column(".1.3.6.1.4.1.6574.101.1.1.10", "synoStorageIOLA5", "gauge", 128),
        column(".1.3.6.1.4.1.6574.101.1.1.11", "synoStorageIOLA15", "gauge", 128),
        column(".1.3.6.1.4.1.6574.101.1.1.19", "synoStorageIOReadLatency", "gauge", 128),
        column(".1.3.6.1.4.1.6574.101.1.1.20", "synoStorageIOwriteLatency", "gauge", 128)
      ]
    }
  end

  defp volume_io do
    %{
      id: "f547dbf3-524e-4a8e-8330-40b98326b6a5",
      vendor: "Synology",
      name: "Volume I/O",
      category: "Storage",
      description: "Logical storage I/O counters, load averages and read and write latency.",
      oids: [
        column(".1.3.6.1.4.1.6574.102.1.1.2", "synoSpaceIODevice", "string", 128),
        column(".1.3.6.1.4.1.6574.102.1.1.12", "synoSpaceIONReadX", "counter", 128),
        column(".1.3.6.1.4.1.6574.102.1.1.13", "synoSpaceIONWrittenX", "counter", 128),
        column(".1.3.6.1.4.1.6574.102.1.1.5", "synoSpaceIOReads", "counter", 128),
        column(".1.3.6.1.4.1.6574.102.1.1.6", "synoSpaceIOWrites", "counter", 128),
        column(".1.3.6.1.4.1.6574.102.1.1.8", "synoSpaceIOLA", "gauge", 128),
        column(".1.3.6.1.4.1.6574.102.1.1.9", "synoSpaceIOLA1", "gauge", 128),
        column(".1.3.6.1.4.1.6574.102.1.1.10", "synoSpaceIOLA5", "gauge", 128),
        column(".1.3.6.1.4.1.6574.102.1.1.11", "synoSpaceIOLA15", "gauge", 128),
        column(".1.3.6.1.4.1.6574.102.1.1.15", "synoSpaceIOReadLatency", "gauge", 128),
        column(".1.3.6.1.4.1.6574.102.1.1.16", "synoSpaceIOWriteLatency", "gauge", 128)
      ]
    }
  end

  defp smart do
    %{
      id: "b949e1c5-5a7c-4193-91a8-16b6439c7d87",
      vendor: "Synology",
      name: "Drive SMART Attributes",
      category: "Storage",
      description:
        "Optional high-cardinality drive attributes. Poll interval is profile-wide, so raising it slows all templates in the same profile.",
      oids: [
        column(".1.3.6.1.4.1.6574.5.1.1.2", "synoDiskSMARTInfoDevName", "string", 1024),
        column(".1.3.6.1.4.1.6574.5.1.1.4", "synoDiskSMARTAttrId", "gauge", 1024),
        column(".1.3.6.1.4.1.6574.5.1.1.3", "synoDiskSMARTAttrName", "string", 1024),
        column(".1.3.6.1.4.1.6574.5.1.1.5", "synoDiskSMARTAttrCurrent", "gauge", 1024),
        column(".1.3.6.1.4.1.6574.5.1.1.6", "synoDiskSMARTAttrWorst", "gauge", 1024),
        column(".1.3.6.1.4.1.6574.5.1.1.7", "synoDiskSMARTAttrThreshold", "gauge", 1024),
        # Raw SMART attributes are vendor-defined readings, not monotonic counters.
        column(".1.3.6.1.4.1.6574.5.1.1.10", "synoDiskSMARTAttrRaw64", "gauge", 1024),
        column(".1.3.6.1.4.1.6574.5.1.1.9", "synoDiskSMARTAttrStatus", "string", 1024)
      ]
    }
  end

  defp ports do
    %{
      id: "6fd6098c-e0e6-4c1b-a3a2-f600b5e5cad3",
      vendor: "Synology",
      name: "Physical Ports",
      category: "Network",
      description:
        "Ethernet port status and speed. Pair with Standard Interface Counters for traffic, errors and discards.",
      oids: [
        column(".1.3.6.1.4.1.6574.109.1.1.2", "synoEthPortStatus", "gauge", 128),
        column(".1.3.6.1.4.1.6574.109.1.1.3", "synoEthPortSpeed", "gauge", 128)
      ]
    }
  end

  defp services do
    %{
      id: "963ed453-cdcf-488d-b4e3-38ba8fc9f01e",
      vendor: "Synology",
      name: "Service Usage",
      category: "Services",
      description:
        "Connected user counts by protocol. Zero users is an idle service, not an availability verdict.",
      oids: [
        column(".1.3.6.1.4.1.6574.6.1.1.2", "synoServiceName", "string", 128),
        column(".1.3.6.1.4.1.6574.6.1.1.3", "synoServiceUsers", "gauge", 128)
      ]
    }
  end

  defp smb do
    %{
      id: "d82a5c2c-b84a-48a0-8df1-f09deb0d2c39",
      vendor: "Synology",
      name: "SMB Performance",
      category: "Services",
      description:
        "SMB worker CPU use, command and read/write operations per second and average latencies.",
      oids: [
        column(".1.3.6.1.4.1.6574.111.1.1.2", "synoSMBCpuName", "string", 128),
        column(".1.3.6.1.4.1.6574.111.1.1.3", "synoSMBCpuUser", "gauge", 128),
        column(".1.3.6.1.4.1.6574.111.1.1.4", "synoSMBCpuSystem", "gauge", 128),
        column(".1.3.6.1.4.1.6574.111.2.1.2", "synoSMBCmdName", "string", 128),
        column(".1.3.6.1.4.1.6574.111.2.1.3", "synoSMBCmdCMDPS", "gauge", 128),
        column(".1.3.6.1.4.1.6574.111.2.1.4", "synoSMBCmdAvgLatency", "gauge", 128),
        column(".1.3.6.1.4.1.6574.111.3.1.2", "synoSMBRWPktName", "string", 128),
        column(".1.3.6.1.4.1.6574.111.3.1.3", "synoSMBRWPktPS", "gauge", 128),
        column(".1.3.6.1.4.1.6574.111.3.1.4", "synoSMBRWPktAvgLatency", "gauge", 128)
      ]
    }
  end

  defp nfs do
    %{
      id: "18a68d0c-f66e-4d51-add5-f6d96f9622e2",
      vendor: "Synology",
      name: "NFS Performance",
      category: "Services",
      description: "NFS share names, operation counts and maximum read and write latency.",
      oids: [
        column(".1.3.6.1.4.1.6574.107.1.1.2", "synoNfsName", "string", 512),
        column(".1.3.6.1.4.1.6574.107.1.1.3", "synoNfsTotalMaxLatency", "gauge", 512),
        column(".1.3.6.1.4.1.6574.107.1.1.4", "synoNfsReadMaxLatency", "gauge", 512),
        column(".1.3.6.1.4.1.6574.107.1.1.5", "synoNfsWriteMaxLatency", "gauge", 512),
        column(".1.3.6.1.4.1.6574.107.1.1.6", "synoNfsTotalOPS", "counter", 512),
        column(".1.3.6.1.4.1.6574.107.1.1.7", "synoNfsReadOPS", "counter", 512),
        column(".1.3.6.1.4.1.6574.107.1.1.8", "synoNfsWriteOPS", "counter", 512)
      ]
    }
  end

  defp flash do
    %{
      id: "da55c485-d025-4793-9d0c-594d3f4ee4dc",
      vendor: "Synology",
      name: "SSD Cache",
      category: "Storage",
      description:
        "SSD cache hit rates, hits, disk operations, sequential skips and write misses.",
      oids: [
        column(".1.3.6.1.4.1.6574.103.1.1.2", "synoFlashCacheSSDDev", "string", 128),
        column(".1.3.6.1.4.1.6574.103.1.1.3", "synoFlashCacheSpaceDev", "string", 128),
        column(".1.3.6.1.4.1.6574.103.1.1.4", "synoFlashCacheReadHits", "counter", 128),
        column(".1.3.6.1.4.1.6574.103.1.1.5", "synoFlashCacheWriteHits", "counter", 128),
        column(".1.3.6.1.4.1.6574.103.1.1.6", "synoFlashCacheDiskRead", "counter", 128),
        column(".1.3.6.1.4.1.6574.103.1.1.7", "synoFlashCacheDiskWrite", "counter", 128),
        column(".1.3.6.1.4.1.6574.103.1.1.8", "synoFlashCacheTotalRead", "counter", 128),
        column(".1.3.6.1.4.1.6574.103.1.1.9", "synoFlashCacheTotalWrite", "counter", 128),
        column(".1.3.6.1.4.1.6574.103.1.1.10", "synoFlashCacheReadHitRate", "gauge", 128),
        column(".1.3.6.1.4.1.6574.103.1.1.11", "synoFlashCacheWriteHitRate", "gauge", 128),
        column(".1.3.6.1.4.1.6574.103.1.1.12", "synoFlashCacheReadSeqSkip", "counter", 128),
        column(".1.3.6.1.4.1.6574.103.1.1.13", "synoFlashCacheWriteSeqSkip", "counter", 128),
        column(".1.3.6.1.4.1.6574.103.1.1.14", "synoFlashCacheWriteMissSsd", "counter", 128)
      ]
    }
  end

  defp iscsi do
    %{
      id: "0b005b97-45c9-415a-8ee9-e7cb998ee207",
      vendor: "Synology",
      name: "iSCSI LUN Performance",
      category: "Storage",
      description:
        "LUN names, IOPS, latency, transfer sizes, queue depth and free space for thin provisioning.",
      oids: [
        column(".1.3.6.1.4.1.6574.104.1.1.3", "synoISCSILUNName", "string", 512),
        column(".1.3.6.1.4.1.6574.104.1.1.8", "synoISCSILUNIopsRead", "gauge", 512),
        column(".1.3.6.1.4.1.6574.104.1.1.9", "synoISCSILUNIopsWrite", "gauge", 512),
        column(".1.3.6.1.4.1.6574.104.1.1.10", "synoISCSILUNDiskLatencyRead", "gauge", 512),
        column(".1.3.6.1.4.1.6574.104.1.1.11", "synoISCSILUNDiskLatencyWrite", "gauge", 512),
        column(".1.3.6.1.4.1.6574.104.1.1.12", "synoISCSILUNNetworkLatencyTx", "gauge", 512),
        column(".1.3.6.1.4.1.6574.104.1.1.13", "synoISCSILUNNetworkLatencyRx", "gauge", 512),
        column(".1.3.6.1.4.1.6574.104.1.1.14", "synoISCSILUNIoSizeRead", "gauge", 512),
        column(".1.3.6.1.4.1.6574.104.1.1.15", "synoISCSILUNIoSizeWrite", "gauge", 512),
        column(".1.3.6.1.4.1.6574.104.1.1.16", "synoISCSILUNQueueDepth", "gauge", 512),
        column(".1.3.6.1.4.1.6574.104.1.1.18", "synoISCSILUNDiskLatencyAvg", "gauge", 512),
        column(
          ".1.3.6.1.4.1.6574.104.1.1.19",
          "synoISCSILUNThinProvisionVolFreeMBs",
          "gauge",
          512
        )
      ]
    }
  end

  defp ups do
    %{
      id: "be4e03a5-4a1c-4b05-8f2d-f516b61e93a9",
      vendor: "Synology",
      name: "UPS",
      category: "Power",
      description:
        "UPS status, battery charge and runtime, load, temperature, power and voltage when supported by the UPS.",
      oids: [
        scalar(".1.3.6.1.4.1.6574.4.2.1.0", "synoUpsInfoStatus", "string"),
        scalar(".1.3.6.1.4.1.6574.4.3.1.1.0", "synoUpsBatteryChargeValue", "float"),
        scalar(".1.3.6.1.4.1.6574.4.3.6.1.0", "synoUpsBatteryRuntimeValue", "gauge"),
        scalar(".1.3.6.1.4.1.6574.4.2.12.1.0", "synoUpsInfoLoadValue", "float"),
        scalar(".1.3.6.1.4.1.6574.4.2.11.0", "synoUpsInfoTemperature", "float"),
        scalar(".1.3.6.1.4.1.6574.4.2.21.1.0", "synoUpsInfoRealPowerValue", "float"),
        scalar(".1.3.6.1.4.1.6574.4.3.2.1.0", "synoUpsBatteryVoltageValue", "float"),
        scalar(".1.3.6.1.4.1.6574.4.4.1.1.0", "synoUpsInputVoltageValue", "float"),
        scalar(".1.3.6.1.4.1.6574.4.5.1.1.0", "synoUpsOutputVoltageValue", "float")
      ]
    }
  end

  defp expansion do
    %{
      id: "7a742f79-7e07-4097-90b0-0e990444fc69",
      vendor: "Synology",
      name: "Expansion Units",
      category: "Hardware",
      description: "Expansion unit model and primary and redundant power status.",
      oids: [
        column(".1.3.6.1.4.1.6574.105.1.1.2", "synoEboxModel", "string", 128),
        column(".1.3.6.1.4.1.6574.105.1.1.3", "synoEboxPower", "gauge", 128),
        column(".1.3.6.1.4.1.6574.105.1.1.4", "synoEboxRedundantPower", "gauge", 128)
      ]
    }
  end

  defp cluster do
    %{
      id: "a0815198-844a-4f47-94c2-8edf7b0f961b",
      vendor: "Synology",
      name: "High Availability",
      category: "System",
      description:
        "Synology High Availability cluster state, failover configuration, heartbeat status, transmit rate and latency.",
      oids: [
        scalar(".1.3.6.1.4.1.6574.106.5.0", "synoClusterStatus", "gauge"),
        scalar(".1.3.6.1.4.1.6574.106.3.0", "synoClusterAutoFailover", "gauge"),
        scalar(".1.3.6.1.4.1.6574.106.6.0", "synoHeartbeatStatus", "gauge"),
        scalar(".1.3.6.1.4.1.6574.106.7.0", "synoHeartbeatTxRate", "gauge"),
        scalar(".1.3.6.1.4.1.6574.106.8.0", "synoHeartbeatLatency", "gauge")
      ]
    }
  end

  defp scalar(oid, name, data_type) do
    %{oid: oid, name: name, data_type: data_type, scale: 1.0, delta: false}
  end

  defp column(oid, name, data_type, max_rows) do
    Map.merge(scalar(oid, name, data_type), %{
      mode: "walk",
      max_rows: max_rows,
      walk_timeout_seconds: 10
    })
  end
end
