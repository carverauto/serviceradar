defmodule ServiceRadar.Routing do
  @moduledoc """
  Control-plane routing observability domain.

  Manages canonical projections for:
  - BGP peer sessions unified across BMP, gNMI, and SNMP (`bmp > gnmi > snmp`)
  - IS-IS, OSPF, and OSPFv3 neighbor adjacencies
  - BFD sessions and flap detection state
  - VPLS, VPWS, SPBM, and VRF transport services
  """

  use Ash.Domain

  resources do
    resource ServiceRadar.Routing.BgpPeer
    resource ServiceRadar.Routing.IgpAdjacency
    resource ServiceRadar.Routing.BfdSession
    resource ServiceRadar.Routing.L2vpnService
  end

  authorization do
    require_actor? false
    authorize :by_default
  end
end
