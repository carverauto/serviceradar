defmodule ServiceRadar.Inventory do
  @moduledoc """
  The Inventory domain manages devices, interfaces, and device groups.

  This domain is responsible for:
  - Device management (OCSF-aligned schema)
  - Network interface tracking
  - Device grouping and organization
  - Device identity reconciliation

  ## Resources

  - `ServiceRadar.Inventory.Device` - Network devices (OCSF-aligned)
  - `ServiceRadar.Inventory.Interface` - Network interfaces
  - `ServiceRadar.Inventory.DeviceGroup` - Device grouping

  ## OCSF Alignment

  Device attributes are mapped to OCSF (Open Cybersecurity Schema Framework)
  columns using the `source:` option for backward compatibility with
  existing database tables.
  """

  use Ash.Domain,
    extensions: [
      AshJsonApi.Domain,
      AshAdmin.Domain,
      AshPaperTrail.Domain
    ]

  admin do
    show?(true)
  end

  paper_trail do
    include_versions? true
  end

  resources do
    resource ServiceRadar.Inventory.AvailabilitySourceProfile
    resource ServiceRadar.Inventory.BumblebeeCatalogEntry
    resource ServiceRadar.Inventory.BumblebeeCatalogSnapshot
    resource ServiceRadar.Inventory.BumblebeeCatalogSource
    resource ServiceRadar.Inventory.BumblebeeDevicePosture
    resource ServiceRadar.Inventory.BumblebeeFinding
    resource ServiceRadar.Inventory.DeletedDeviceSighting
    resource ServiceRadar.Inventory.Device
    resource ServiceRadar.Inventory.DeviceSensor
    resource ServiceRadar.Inventory.HardwareEntity
    resource ServiceRadar.Inventory.HardwareResource
    resource ServiceRadar.Inventory.Transceiver
    resource ServiceRadar.Inventory.DeviceFleetOrdinal
    resource ServiceRadar.Inventory.FleetDictionaryEpoch
    resource ServiceRadar.Inventory.DeviceAgentAvailability
    resource ServiceRadar.Inventory.Availability.DeviceEvidence
    resource ServiceRadar.Inventory.Availability.VantageExpectation
    resource ServiceRadar.Inventory.Availability.LegacyValue
    resource ServiceRadar.Inventory.Availability.Invalidation
    resource ServiceRadar.Inventory.Interface
    resource ServiceRadar.Inventory.InterfaceSettings
    resource ServiceRadar.Inventory.InterfaceClassificationRule
    resource ServiceRadar.Inventory.DeviceSNMPCredential
    resource ServiceRadar.Inventory.VisibilityProfile
    resource ServiceRadar.Inventory.DeviceGroup
    resource ServiceRadar.Inventory.DeviceGroupMembership
    resource ServiceRadar.Inventory.DeviceIdentifier
    resource ServiceRadar.Inventory.DeviceInterfaceMac
    resource ServiceRadar.Inventory.DevicePassiveBaseline
    resource ServiceRadar.Inventory.DeviceSourceObservation
    resource ServiceRadar.Inventory.DeviceSourceSnapshot
    resource ServiceRadar.Inventory.SyncIngestRun
    resource ServiceRadar.Inventory.DeviceSourceFact
    resource ServiceRadar.Inventory.SourceFactAuthority
    resource ServiceRadar.Inventory.SourceFactDisagreement
    resource ServiceRadar.Inventory.SourceIdentityConflict
    resource ServiceRadar.Inventory.IdentityDecision
    resource ServiceRadar.Inventory.DeduplicationTask
    resource ServiceRadar.Inventory.DistinctDeviceAssertion
    resource ServiceRadar.Inventory.MergeAudit
    resource ServiceRadar.Inventory.Identity.ReconciliationRun
    resource ServiceRadar.Inventory.AvailabilitySettings
    resource ServiceRadar.Inventory.DeviceCleanupSettings
    resource ServiceRadar.Inventory.DeviceHostnameRdnsSettings
    resource ServiceRadar.Inventory.VirtualizationCluster
    resource ServiceRadar.Inventory.VirtualizationHost
    resource ServiceRadar.Inventory.VirtualizationGuest
    resource ServiceRadar.Inventory.VirtualizationIdentityAlias
    resource ServiceRadar.Inventory.VirtualizationDatastore
    resource ServiceRadar.Inventory.VirtualizationHostDisk
    resource ServiceRadar.Inventory.VirtualizationNetworkInterface
    resource ServiceRadar.Inventory.VirtualizationStorageSystem
    resource ServiceRadar.Inventory.DeviceRiskContribution
    resource ServiceRadar.Inventory.DeviceSNMPFact
    resource ServiceRadar.Inventory.EndpointInventoryArtifact
    resource ServiceRadar.Inventory.EndpointInventoryArtifactContent
    resource ServiceRadar.Inventory.EndpointInventoryPackage
    resource ServiceRadar.Inventory.EndpointInventoryScan
    resource ServiceRadar.Inventory.EndpointInventorySettings
    resource ServiceRadar.Inventory.EndpointPackage
    resource ServiceRadar.Inventory.EndpointVulnerabilityAssessment
    resource ServiceRadar.Inventory.WebProperty
    resource ServiceRadar.Inventory.WebPropertyBinding
  end

  authorization do
    require_actor? false
    authorize :by_default
  end
end
