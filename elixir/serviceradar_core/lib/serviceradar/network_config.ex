defmodule ServiceRadar.NetworkConfig do
  @moduledoc """
  Domain for Chasm-backed network configuration management (NCM):
  verbatim content-addressed backups, chronological capture history,
  hierarchical stanzas, parsed interface facts, parameterized Command Scripts,
  Diagnostics, DBOS-style durable fleet rollouts, and compliance policy packs.

  All stored config bodies remain 100% verbatim in CNPG; reads, diffs,
  searches, diagnostics, scripts, and restores are enforced by explicit RBAC
  (`ncm.configs.view`, `ncm.diagnostics.run`, `ncm.scripts.execute`,
  `ncm.configs.restore`).
  """

  use Ash.Domain, extensions: [AshAdmin.Domain]

  admin do
    show?(true)
  end

  resources do
    resource ServiceRadar.NetworkConfig.Revision
    resource ServiceRadar.NetworkConfig.Capture
    resource ServiceRadar.NetworkConfig.Stanza
    resource ServiceRadar.NetworkConfig.InterfaceFact
    resource ServiceRadar.NetworkConfig.Profile
    resource ServiceRadar.NetworkConfig.Script
    resource ServiceRadar.NetworkConfig.Diagnostic
    resource ServiceRadar.NetworkConfig.NcmExecution
    resource ServiceRadar.NetworkConfig.NcmExecution.Version
    resource ServiceRadar.NetworkConfig.NcmExecutionTarget
    resource ServiceRadar.NetworkConfig.CompliancePack
    resource ServiceRadar.NetworkConfig.ComplianceResult
    resource ServiceRadar.NetworkConfig.DeviceGnmiCapability
    resource ServiceRadar.NetworkConfig.CuePack
    resource ServiceRadar.NetworkConfig.DeviceIrSnapshot
  end

  authorization do
    require_actor? false
    authorize :by_default
  end
end
