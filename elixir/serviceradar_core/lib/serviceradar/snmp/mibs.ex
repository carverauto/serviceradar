defmodule ServiceRadar.SNMP.Mibs do
  @moduledoc """
  Ash domain for compiled SNMP MIB catalogs, module/object metadata, operator
  uploads, and notification severity overrides.
  """

  use Ash.Domain

  resources do
    resource ServiceRadar.SNMP.Mibs.MibCatalog
    resource ServiceRadar.SNMP.Mibs.MibModule
    resource ServiceRadar.SNMP.Mibs.MibObject
    resource ServiceRadar.SNMP.Mibs.MibUpload
    resource ServiceRadar.SNMP.Mibs.MibSeverityOverride
  end

  authorization do
    require_actor? false
    authorize :by_default
  end
end
