defmodule ServiceRadarWebNG.CameraRecordingEvidenceExportTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.CameraRecordingEvidenceExport, as: Export
  alias ServiceRadarWebNGWeb.CameraLive.Recordings

  @moduletag :db_free

  defp accepted_hold(overrides \\ %{}) do
    Map.merge(
      %{
        id: "hold-1111-2222-3333-444444444444",
        state: :accepted,
        kind: :export,
        camera_source_id: "cam-1111-2222-3333-444444444444",
        start_us: 1_760_000_000_000_000,
        end_us: 1_760_000_300_000_000
      },
      overrides
    )
  end

  test "probe_capabilities enables export only when paired, ready, and advertising evidence_bundle_export" do
    ok_reply =
      Jason.encode!(%{
        schema: "integrity.evidence.capabilities.v1",
        capabilities: ["evidence_bundle_export"],
        paired: true,
        readiness_state: "ready",
        anchoring: %{tsa_degraded: false, dusk_degraded: false}
      })

    assert {:ok, %{export_available?: true, paired?: true, readiness_state: "ready"}} =
             Export.probe_capabilities(
               request: fn "integrity.rpc.evidence.capabilities.v1", "{}", _timeout -> {:ok, ok_reply} end
             )

    for body <- [
          Jason.encode!(%{
            schema: "integrity.evidence.capabilities.v1",
            capabilities: [],
            paired: true,
            readiness_state: "ready"
          }),
          Jason.encode!(%{
            schema: "integrity.evidence.capabilities.v1",
            capabilities: ["evidence_bundle_export"],
            paired: false,
            readiness_state: "unpaired"
          }),
          Jason.encode!(%{
            schema: "integrity.evidence.capabilities.v1",
            capabilities: ["evidence_bundle_export"],
            paired: true,
            readiness_state: "degraded"
          })
        ] do
      assert {:ok, %{export_available?: false}} =
               Export.probe_capabilities(request: fn _, _, _ -> {:ok, body} end)
    end

    for bad <- [
          {:error, :timeout},
          {:ok, "{"},
          {:ok, String.duplicate("x", 16_385)},
          {:ok,
           Jason.encode!(%{
             schema: "wrong.v1",
             capabilities: ["evidence_bundle_export"],
             paired: true,
             readiness_state: "ready"
           })}
        ] do
      assert {:error, _} = Export.probe_capabilities(request: fn _, _, _ -> bad end)
    end
  end

  test "export_bundle writes an :evidence_exported audit before calling the RPC and validates the HTTPS download URL" do
    parent = self()
    hold = accepted_hold()

    audit_fn = fn attrs, _scope ->
      send(parent, {:audited, attrs})
      {:ok, %{id: "audit-1"}}
    end

    request_fn = fn "integrity.rpc.evidence.bundle.v1", body, _timeout ->
      assert_received {:audited, audited}
      assert audited.event_kind == :evidence_exported
      assert audited.recording_hold_id == hold.id
      assert audited.camera_source_id == hold.camera_source_id
      assert audited.actor_id == "user-42"

      decoded = Jason.decode!(body)
      assert decoded["hold_id"] == hold.id
      assert decoded["authorized_camera_source_ids"] == [hold.camera_source_id]
      assert decoded["actor_id"] == "user-42"

      {:ok,
       Jason.encode!(%{
         schema: "integrity.evidence.bundle.v1",
         ok: true,
         hold_id: hold.id,
         hold_ref: "hold-ref-1",
         download_url: "https://storage.example.test/bundles/#{hold.id}_evidence_bundle.zip?sig=abc",
         filename: "#{hold.id}_evidence_bundle.zip",
         expires_at: "2026-12-22T01:00:00Z",
         manifest_sha256: String.duplicate("a", 64),
         export_statement_digest: String.duplicate("b", 64),
         export_receipt_leaf_index: 42,
         missing_facility_attestation_blocks: ["block-9"],
         rebuilt_from_hold_package: false
       })}
    end

    assert {:ok, bundle} =
             Export.export_bundle(hold, [hold.camera_source_id], "user-42",
               record_audit: audit_fn,
               request: request_fn
             )

    assert bundle.hold_id == hold.id
    assert bundle.filename == "#{hold.id}_evidence_bundle.zip"
    assert bundle.export_receipt_leaf_index == 42
    assert bundle.missing_facility_attestation_blocks == ["block-9"]
  end

  test "export_bundle fails closed if audit fails, hold is not accepted, camera is unauthorized, or URL is non-HTTPS" do
    hold = accepted_hold()

    # Refuses RPC when audit fails
    assert {:error, :audit_failed} =
             Export.export_bundle(hold, [hold.camera_source_id], "user-42",
               record_audit: fn _, _ -> {:error, :db_down} end,
               request: fn _, _, _ -> flunk("RPC must not run if audit fails") end
             )

    # Refuses non-accepted hold before audit or RPC
    assert {:error, :invalid_hold_state} =
             Export.export_bundle(accepted_hold(%{state: :released}), [hold.camera_source_id], "user-42",
               record_audit: fn _, _ -> flunk("audit must not run for released hold") end,
               request: fn _, _, _ -> flunk("RPC must not run for released hold") end
             )

    # Refuses unauthorized camera
    assert {:error, :unauthorized_camera} =
             Export.export_bundle(hold, ["other-cam"], "user-42",
               record_audit: fn _, _ -> flunk("audit must not run for unauthorized camera") end,
               request: fn _, _, _ -> flunk("RPC must not run for unauthorized camera") end
             )

    # Refuses non-HTTPS download URL (XSS/HTTP downgrade guard)
    for bad_url <- ["javascript:alert(1)", "http://insecure.example/bundle.zip", "/relative/path"] do
      reply =
        Jason.encode!(%{
          schema: "integrity.evidence.bundle.v1",
          ok: true,
          hold_id: hold.id,
          download_url: bad_url,
          filename: "bundle.zip"
        })

      assert {:error, :invalid_download_url} =
               Export.export_bundle(hold, [hold.camera_source_id], "user-42",
                 record_audit: fn _, _ -> :ok end,
                 request: fn _, _, _ -> {:ok, reply} end
               )
    end

    # Maps structured provider error replies
    err_reply =
      Jason.encode!(%{
        schema: "integrity.evidence.bundle.v1",
        ok: false,
        error: "export_too_large",
        message: "Hold exceeds export staging limit"
      })

    assert {:error, {"export_too_large", "Hold exceeds export staging limit"}} =
             Export.export_bundle(hold, [hold.camera_source_id], "user-42",
               record_audit: fn _, _ -> :ok end,
               request: fn _, _, _ -> {:ok, err_reply} end
             )
  end

  test "LiveView async handlers ignore stale tokens and clear in-progress state cleanly" do
    cap_token = make_ref()
    exp_token = make_ref()

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        mode: :timeline,
        evidence_export_available?: false,
        evidence_export_capabilities_token: cap_token,
        evidence_export_in_progress_hold_id: "hold-1",
        evidence_export_token: exp_token,
        evidence_export_results: %{}
      }
    }

    assert {:noreply, ^socket} =
             Recordings.handle_async(
               :evidence_export_capabilities,
               {:ok, {make_ref(), {:ok, %{export_available?: true}}}},
               socket
             )

    assert {:noreply, cap_updated} =
             Recordings.handle_async(
               :evidence_export_capabilities,
               {:ok, {cap_token, {:ok, %{export_available?: true}}}},
               socket
             )

    assert cap_updated.assigns.evidence_export_available? == true
    assert is_nil(cap_updated.assigns.evidence_export_capabilities_token)

    assert {:noreply, exp_updated} =
             Recordings.handle_async(
               :evidence_bundle_export,
               {:ok, {exp_token, "hold-1", {:error, :timeout}}},
               cap_updated
             )

    assert is_nil(exp_updated.assigns.evidence_export_in_progress_hold_id)
    assert {:error, msg} = exp_updated.assigns.evidence_export_results["hold-1"]
    assert msg =~ "timed out"
  end
end
