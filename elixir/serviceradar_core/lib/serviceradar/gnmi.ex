defmodule ServiceRadar.Gnmi do
  @moduledoc """
  Domain for gNMI telemetry collector profiles, compiled target assignments,
  NATS KV desired-state publishing, runtime credential redemption, and
  capabilities probing.
  """

  use Ash.Domain, extensions: [AshAdmin.Domain]

  admin do
    show?(true)
  end

  resources do
    resource ServiceRadar.Gnmi.GnmiProfile
    resource ServiceRadar.Gnmi.GnmiDeviceOverride
    resource ServiceRadar.Gnmi.GnmiTargetAssignment
  end

  authorization do
    require_actor? false
    authorize :by_default
  end
end
