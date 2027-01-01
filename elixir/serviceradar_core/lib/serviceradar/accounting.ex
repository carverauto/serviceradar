defmodule ServiceRadar.Accounting do
  @moduledoc """
  Traffic accounting (exact discrete nearest-rank 95th-percentile billing),
  backbone capacity groups, datacenter power topology, and kWh/kW power
  billing domain.
  """

  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource ServiceRadar.Accounting.BillingAccount
    resource ServiceRadar.Accounting.BillingPortMember
    resource ServiceRadar.Accounting.BillingPeriod
    resource ServiceRadar.Accounting.BackboneCapacityGroup
    resource ServiceRadar.Accounting.PowerTopologyEdge
    resource ServiceRadar.Accounting.PowerBillingAccount
    resource ServiceRadar.Accounting.PowerBillingPeriod
  end
end
