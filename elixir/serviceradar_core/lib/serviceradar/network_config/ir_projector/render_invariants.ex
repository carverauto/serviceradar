defmodule ServiceRadar.NetworkConfig.IrProjector.RenderInvariants do
  @moduledoc """
  Structural render-safety invariants enforced by `RenderGuard`:
  - `R95` (`AclIntegrity`): rejects partial structured edits to opaque `raw`
    ACL entries or inconsistent `raw` + structured ACL fields.
  - `R96` (`CollectionSafety`): rejects unsupported list/section removals when
    target renderers only emit add/update commands.
  - `R97` (`CollectionSafety`): rejects firewall rule reorderings and invalid
    entry sequence orderings when renderers cannot move rules.
  - `R100` (`VendorChecks`): rejects ambiguous multi-VRF `ssh`/`https-server`
    mutations on Aruba AOS-CX, invalid FortiOS NTP edit IDs, and PAN-OS NTP
    slot overflows.
  """

  alias ServiceRadar.NetworkConfig.IrProjector.RenderInvariants.AclIntegrity
  alias ServiceRadar.NetworkConfig.IrProjector.RenderInvariants.CollectionSafety
  alias ServiceRadar.NetworkConfig.IrProjector.RenderInvariants.Structure
  alias ServiceRadar.NetworkConfig.IrProjector.RenderInvariants.VendorChecks

  @spec validate(String.t(), map(), map()) :: :ok | {:error, term()}
  def validate(vendor, desired_ir, observed_ir) do
    with :ok <- Structure.validate_ir_shapes(desired_ir),
         :ok <- Structure.validate_ir_shapes(observed_ir),
         :ok <- VendorChecks.check_aruba_vrf_ambiguity(vendor, desired_ir, observed_ir),
         :ok <- AclIntegrity.check_opaque_acl_edits(desired_ir, observed_ir),
         :ok <- CollectionSafety.check_firewall_rule_order(desired_ir, observed_ir),
         :ok <- CollectionSafety.check_unsupported_list_removals(desired_ir, observed_ir),
         :ok <- VendorChecks.check_fortios_ntp_edit_ids(vendor, desired_ir, observed_ir),
         :ok <- VendorChecks.check_panos_ntp_slots(vendor, desired_ir, observed_ir) do
      CollectionSafety.check_entry_sequence_order(desired_ir, observed_ir)
    end
  end

  @spec validate_ir_shapes(term()) :: :ok | {:error, term()}
  defdelegate validate_ir_shapes(ir), to: Structure
end
