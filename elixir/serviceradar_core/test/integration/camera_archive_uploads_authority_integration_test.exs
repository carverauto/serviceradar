defmodule ServiceRadar.Camera.ArchiveUploadsAuthorityIntegrationTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.Test.CameraArchiveAuthorityFixtures
  import ServiceRadar.Test.CameraArchiveFixtures

  alias ServiceRadar.Camera.ArchiveAuthorities
  alias ServiceRadar.Camera.ArchiveAuthorityConfig
  alias ServiceRadar.Camera.ArchiveBinding
  alias ServiceRadar.Camera.ArchiveInitAuthority
  alias ServiceRadar.Camera.ArchiveUploads
  alias ServiceRadar.Repo

  @moduletag :integration
  @moduletag sandbox: :unboxed
  @moduletag :tmp_dir

  @installation archive_installation()

  setup tags do
    setup_archive(tags)
  end

  for {kind, operation, byte_limit} <- [
        {:init, "init_put_verified_v1", "max_init_bytes"},
        {:media, "media_put_verified_v1", "max_media_bytes"},
        {:manifest, "manifest_put_verified_v1", "max_manifest_bytes"}
      ] do
    @tag authority_kind: kind, authority_operation: operation, authority_byte_limit: byte_limit
    test "closed recovery refuses #{kind} authority issuance and application but permits revocation",
         ctx do
      kind = ctx.authority_kind

      {principal, desired, challenge, _} =
        init_documents(ctx, "1", fn desired ->
          desired
          |> Map.put("operation", ctx.authority_operation)
          |> Map.put("limits", %{
            ctx.authority_byte_limit => 4096,
            "max_operation_ms" => 5000,
            "max_in_flight" => 1
          })
        end)

      application = %{"schema_version" => 1, "desired" => desired, "nonce" => challenge["nonce"]}
      File.rm!(ctx.recovery.path)

      assert {:error, :nvr_recovery_closed} =
               ArchiveAuthorities.challenge(kind, principal, challenge, ctx.opts)

      assert {:ok, %{"state" => "not_configured"}} =
               ArchiveAuthorities.status(kind, @installation, ctx.binding.id, ctx.opts)

      File.write!(ctx.recovery.path, ctx.recovery.ready)
      assert {:ok, pending} = ArchiveAuthorities.challenge(kind, principal, challenge, ctx.opts)
      File.rm!(ctx.recovery.path)

      assert {:error, :nvr_recovery_closed} =
               ArchiveAuthorities.apply(kind, @installation, application, ctx.opts)

      assert {:ok, retained} =
               ArchiveAuthorities.status(kind, @installation, ctx.binding.id, ctx.opts)

      assert Map.delete(retained, "remaining_ms") == Map.delete(pending, "remaining_ms")

      File.write!(ctx.recovery.path, ctx.recovery.ready)

      assert {:ok, %{"state" => "applied"}} =
               ArchiveAuthorities.apply(kind, @installation, application, ctx.opts)

      File.rm!(ctx.recovery.path)

      assert {:ok, %{"state" => "revoked", "revision" => "2"} = revoked} =
               ArchiveAuthorities.revoke(kind, @installation, revoke_document(ctx, "2"), ctx.opts)

      assert {:ok, ^revoked} =
               ArchiveAuthorities.status(kind, @installation, ctx.binding.id, ctx.opts)

      assert {:ok, ^revoked} =
               ArchiveAuthorities.revoke(kind, @installation, revoke_document(ctx, "2"), ctx.opts)
    end
  end

  for phase <- [:challenge, :apply] do
    @tag authority_phase: phase
    test "recovery closure during authority #{phase} retains the original committed window",
         ctx do
      {principal, desired, challenge, _} = init_documents(ctx)
      application = %{"schema_version" => 1, "desired" => desired, "nonce" => challenge["nonce"]}

      {operation, sql, expected_state} =
        case ctx.authority_phase do
          :challenge ->
            {fn -> ArchiveAuthorities.challenge(:init, principal, challenge, ctx.opts) end,
             "INSERT INTO", "pending"}

          :apply ->
            assert {:ok, _} = ArchiveAuthorities.challenge(:init, principal, challenge, ctx.opts)

            {fn -> ArchiveAuthorities.apply(:init, @installation, application, ctx.opts) end,
             "UPDATE", "applied"}
        end

      assert {:error, :nvr_recovery_closed} =
               close_recovery_during_query(
                 ctx,
                 fn query ->
                   String.starts_with?(query, sql) and
                     String.contains?(query, "camera_archive_init_authorities")
                 end,
                 operation
               )

      assert {:ok, retained} =
               ArchiveAuthorities.status(:init, @installation, ctx.binding.id, ctx.opts)

      assert retained["state"] == expected_state
      assert retained["revision"] == "1"
      assert retained["nonce"] == challenge["nonce"]

      File.write!(ctx.recovery.path, ctx.recovery.ready)
      assert {:ok, repeated} = operation.()
      assert Map.delete(repeated, "remaining_ms") == Map.delete(retained, "remaining_ms")
      assert repeated["remaining_ms"] <= retained["remaining_ms"]
    end
  end

  test "init authority retains its original window and consumes revisions before application",
       ctx do
    {principal, desired, challenge, context} = init_documents(ctx)
    assert {:ok, pending} = ArchiveAuthorities.challenge(:init, principal, challenge, ctx.opts)
    assert pending["state"] == "pending" and pending["applied_revision"] == nil
    assert pending["remaining_ms"] in 1..30_000
    assert {:ok, retry} = ArchiveAuthorities.challenge(:init, principal, challenge, ctx.opts)
    assert Map.delete(retry, "remaining_ms") == Map.delete(pending, "remaining_ms")
    assert retry["remaining_ms"] <= pending["remaining_ms"]
    application = %{"schema_version" => 1, "desired" => desired, "nonce" => challenge["nonce"]}
    assert {:ok, applied} = ArchiveAuthorities.apply(:init, @installation, application, ctx.opts)
    assert applied["applied_revision"] == "1"
    assert applied["recording_readiness"] == "unavailable"
    assert applied["archive_readiness"] == "unavailable"
    assert {:ok, repeated} = ArchiveAuthorities.apply(:init, @installation, application, ctx.opts)
    assert repeated["expires_at_ms"] == applied["expires_at_ms"]

    assert {:ok, stored} =
             fn -> ArchiveAuthorities.status(:init, @installation, ctx.binding.id, ctx.opts) end
             |> Task.async()
             |> Task.await()

    assert Map.delete(stored, "remaining_ms") == Map.delete(applied, "remaining_ms")

    assert {:error, :init_authority_revision_conflict} =
             ArchiveAuthorities.challenge(
               :init,
               principal,
               Map.put(challenge, "storage_boot_id", Ecto.UUID.generate()),
               ctx.opts
             )

    assert {:error, :init_authority_origin_mismatch} =
             ArchiveAuthorities.status(
               :init,
               %{@installation | deployment_ref: Ecto.UUID.generate()},
               ctx.binding.id,
               ctx.opts
             )

    next_principal = %{principal | generation: 2}
    next_desired = Map.put(desired, "revision", "2")
    assert {:ok, parsed} = ArchiveAuthorityConfig.parse(:init, next_principal, next_desired)

    next_challenge =
      Map.merge(challenge, %{
        "revision" => "2",
        "desired_sha256" => parsed.desired_sha256,
        "storage_boot_id" => Ecto.UUID.generate(),
        "nonce" => digest("invented-next-challenge")
      })

    assert {:ok, %{"state" => "pending", "applied_revision" => nil}} =
             ArchiveAuthorities.challenge(:init, next_principal, next_challenge, ctx.opts)

    assert {:error, :init_authority_generation_stale} =
             ArchiveAuthorities.status(:init, @installation, ctx.binding.id, ctx.opts)

    assert {:error, :init_authority_generation_stale} =
             ArchiveAuthorities.apply(:init, @installation, application, ctx.opts)

    assert {:ok, revoked} =
             ArchiveAuthorities.revoke(:init, next_principal, revoke_document(ctx, "3"), ctx.opts)

    assert revoked["state"] == "revoked" and revoked["applied_revision"] == nil

    assert {:ok, ^revoked} =
             ArchiveAuthorities.revoke(:init, next_principal, revoke_document(ctx, "3"), ctx.opts)

    assert {:error, :init_authority_revision_stale} =
             ArchiveAuthorities.challenge(:init, next_principal, next_challenge, ctx.opts)

    assert {:ok, retained} = Ash.get(ArchiveInitAuthority, ctx.binding.id, ctx.opts)
    assert retained.desired_document == nil and retained.nonce == nil and retained.revision == 3
    assert context.desired_sha256 == applied["desired_sha256"]

    assert {:error, %Postgrex.Error{postgres: %{code: :restrict_violation}}} =
             Repo.query("DELETE FROM platform.camera_archive_bindings WHERE id = $1", [
               Ecto.UUID.dump!(ctx.binding.id)
             ])
  end

  test "init authority rejects invalid actors, exact schemas and ambient transactions before writes",
       ctx do
    {principal, desired, challenge, _} = init_documents(ctx)
    application = %{"schema_version" => 1, "desired" => desired, "nonce" => challenge["nonce"]}

    for opts <- [[], [actor: %{role: :viewer, id: "invented-viewer"}], [actor: %{role: :system}]] do
      assert {:error, :invalid_init_principal} =
               ArchiveAuthorities.challenge(:init, principal, challenge, opts)

      assert {:error, :invalid_init_principal} =
               ArchiveAuthorities.apply(:init, @installation, application, opts)
    end

    for invalid <- [
          Map.put(challenge, "revision", "01"),
          Map.put(challenge, "schema_version", 1.0),
          Map.put(challenge, "extra", true),
          Map.put(challenge, "nonce", "invalid")
        ] do
      assert {:error, :invalid_init_challenge} =
               ArchiveAuthorities.challenge(:init, principal, invalid, ctx.opts)
    end

    assert {:error, :invalid_init_application} =
             ArchiveAuthorities.apply(
               :init,
               @installation,
               Map.put(application, "ready", true),
               ctx.opts
             )

    assert {:error, :invalid_init_revocation} =
             ArchiveAuthorities.revoke(
               :init,
               @installation,
               Map.put(revoke_document(ctx, "1"), "revision", 1),
               ctx.opts
             )

    assert {:ok, :checked} =
             Repo.transaction(fn ->
               assert {:error, :ambient_transaction} =
                        ArchiveAuthorities.challenge(:init, principal, challenge, ctx.opts)

               assert {:error, :ambient_transaction} =
                        ArchiveAuthorities.apply(:init, @installation, application, ctx.opts)

               assert {:error, :ambient_transaction} =
                        ArchiveAuthorities.revoke(
                          :init,
                          @installation,
                          revoke_document(ctx, "1"),
                          ctx.opts
                        )

               assert {:error, :ambient_transaction} =
                        ArchiveUploads.authorize(
                          :init,
                          ctx.lease,
                          Ecto.UUID.generate(),
                          principal,
                          %{},
                          ctx.opts
                        )

               assert {:error, :ambient_transaction} =
                        ArchiveUploads.observe_verification(
                          :init,
                          ctx.lease,
                          Ecto.UUID.generate(),
                          principal,
                          %{},
                          %{},
                          ctx.opts
                        )

               :checked
             end)

    assert {:ok, %{"state" => "not_configured"}} =
             ArchiveAuthorities.status(:init, @installation, ctx.binding.id, ctx.opts)
  end

  test "init application cannot promote failed, stale or retargeted qualification reports", ctx do
    {principal, desired, _, _} = init_documents(ctx)

    variations = [
      {put_in(desired, ["qualification_report", "checks", "anonymous_access_denied"], "failed"),
       :init_authority_report_unqualified},
      {desired
       |> put_in(["qualification_report", "issued_at_ms"], 1)
       |> put_in(["qualification_report", "expires_at_ms"], 2), :init_authority_expired},
      {put_in(
         desired,
         ["qualification_report", "destination", "bucket"],
         "invented-other-recordings"
       ), :init_authority_context_mismatch}
    ]

    for {{changed, reason}, revision} <- Enum.with_index(variations, 1) do
      desired = Map.put(changed, "revision", Integer.to_string(revision))
      {challenge, _} = challenge_for(principal, desired)
      assert {:ok, _} = ArchiveAuthorities.challenge(:init, principal, challenge, ctx.opts)

      assert {:error, ^reason} =
               ArchiveAuthorities.apply(
                 :init,
                 @installation,
                 %{"schema_version" => 1, "desired" => desired, "nonce" => challenge["nonce"]},
                 ctx.opts
               )

      assert {:ok, %{"state" => "pending", "applied_revision" => nil}} =
               ArchiveAuthorities.status(:init, @installation, ctx.binding.id, ctx.opts)
    end

    newer_origin = %{@installation | generation: 2}
    crossed_desired = Map.put(desired, "revision", "4")
    {crossed_challenge, _} = challenge_for(principal, crossed_desired)

    assert {:ok, newer_identity} =
             ArchiveAuthorityConfig.parse(:init, newer_origin, crossed_desired)

    crossed_challenge =
      Map.put(crossed_challenge, "desired_sha256", newer_identity.desired_sha256)

    assert {:ok, _} = ArchiveAuthorities.challenge(:init, principal, crossed_challenge, ctx.opts)

    assert {:error, :init_authority_context_mismatch} =
             ArchiveAuthorities.apply(
               :init,
               newer_origin,
               %{
                 "schema_version" => 1,
                 "desired" => crossed_desired,
                 "nonce" => crossed_challenge["nonce"]
               },
               ctx.opts
             )

    assert {:ok, %{"state" => "pending", "applied_revision" => nil}} =
             ArchiveAuthorities.status(:init, @installation, ctx.binding.id, ctx.opts)

    assert {:ok, %{capability_state: :unqualified}} =
             Ash.get(ArchiveBinding, ctx.binding.id, ctx.opts)
  end

  test "a fractional millisecond cannot apply an init authority", ctx do
    {principal, desired, challenge, _} = init_documents(ctx)
    assert {:ok, _} = ArchiveAuthorities.challenge(:init, principal, challenge, ctx.opts)
    application = %{"schema_version" => 1, "desired" => desired, "nonce" => challenge["nonce"]}

    applied =
      Enum.reduce_while([500, 2_000, 8_000, 20_000, 80_000, 250_000], false, fn lead, _ ->
        assert %{num_rows: 1} = shift_authority_expiry(ctx.binding.id, lead)

        case ArchiveAuthorities.apply(:init, @installation, application, ctx.opts) do
          {:ok, %{"state" => "applied"}} ->
            assert {:ok, authority} = Ash.get(ArchiveInitAuthority, ctx.binding.id, ctx.opts)
            assert DateTime.diff(authority.expires_at, authority.applied_at, :millisecond) >= 1
            {:halt, true}

          {:error, :init_authority_expired} ->
            assert {:ok, %{state: :pending, applied_at: nil}} =
                     Ash.get(ArchiveInitAuthority, ctx.binding.id, ctx.opts)

            {:cont, false}

          other ->
            flunk("short init application returned #{inspect(other)}")
        end
      end)

    if applied == false do
      assert %{num_rows: 1} = restore_authority_expiry(ctx.binding.id)

      assert {:ok, %{"state" => "applied"}} =
               ArchiveAuthorities.apply(:init, @installation, application, ctx.opts)

      assert {:ok, authority} = Ash.get(ArchiveInitAuthority, ctx.binding.id, ctx.opts)
      assert DateTime.diff(authority.expires_at, authority.applied_at, :millisecond) >= 1
    end
  end

  defp shift_authority_expiry(id, lead_us) do
    Repo.query!(
      "UPDATE platform.camera_archive_init_authorities " <>
        "SET expires_at = clock_timestamp() + ($2 * interval '1 microsecond') " <>
        "WHERE archive_binding_id = $1 AND state = 'pending'",
      [Ecto.UUID.dump!(id), lead_us]
    )
  end

  defp restore_authority_expiry(id) do
    Repo.query!(
      "UPDATE platform.camera_archive_init_authorities " <>
        "SET expires_at = issued_at + interval '20 seconds' " <>
        "WHERE archive_binding_id = $1 AND state = 'pending'",
      [Ecto.UUID.dump!(id)]
    )
  end
end
