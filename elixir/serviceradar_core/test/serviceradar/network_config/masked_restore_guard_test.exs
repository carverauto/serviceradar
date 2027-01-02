defmodule ServiceRadar.NetworkConfig.MaskedRestoreGuardTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkConfig.Orchestrator.DispatchErrors
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetTransportValidator
  alias ServiceRadar.NetworkConfig.Revision

  test "refuses restoring masked revisions and never infers external_ncm transport" do
    masked = %Revision{
      id: Ash.UUIDv7.generate(),
      device_uid: "sr:leaf-01.example.net",
      config_kind: :running,
      config_format: "cli_text",
      transport_used: "external_ncm",
      secrets_masked: true,
      body: "username admin secret ****\n"
    }

    unmasked = %{masked | secrets_masked: false, body: "hostname leaf-01\n"}

    assert {:error, :cannot_restore_masked_revision} =
             TargetTransportValidator.validate_restore_allowed(masked)

    assert {:error, :cannot_restore_masked_revision} =
             TargetTransportValidator.validate_restore_by_format(false, masked, [], %{})

    assert {:error, :cannot_restore_masked_revision} =
             TargetTransportValidator.validate_restore_by_format(true, masked, [], %{})

    assert :ok = TargetTransportValidator.validate_restore_allowed(unmasked)
    assert "ssh" == TargetTransportValidator.resolve_restore_transport(unmasked, %{})

    assert "ssh" ==
             TargetTransportValidator.resolve_restore_transport(unmasked, %{
               "transport" => "external_ncm"
             })

    assert "gnmi" ==
             TargetTransportValidator.resolve_restore_transport(
               %{unmasked | config_format: "yang_json_ietf"},
               %{"transport" => "external_ncm"}
             )
  end

  test "classifies cannot_restore_masked_revision as a permanent non-retryable dispatch error" do
    assert DispatchErrors.permanent?(:cannot_restore_masked_revision)
  end
end
