defmodule ServiceRadar.Camera.ArchiveUploadsInitGrantIntegrationTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.Test.CameraArchiveAuthorityFixtures
  import ServiceRadar.Test.CameraArchiveFixtures

  alias ServiceRadar.Camera.ArchiveAuthorities
  alias ServiceRadar.Camera.ArchiveBinding
  alias ServiceRadar.Camera.ArchiveUploadDispatch
  alias ServiceRadar.Camera.ArchiveUploads
  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadar.Camera.RecordingBlocks
  alias ServiceRadar.Camera.RecordingControl
  alias ServiceRadar.Repo

  @moduletag :integration
  @moduletag sandbox: :unboxed
  @moduletag :tmp_dir

  @installation archive_installation()

  setup tags do
    setup_archive(tags)
  end

  test "one init grant commits once and late verification preserves the original frozen media",
       ctx do
    bind(ctx)
    {principal, context} = install_init(ctx)

    assert {:ok, dispatch} =
             ArchiveUploads.prepare_dispatch(ctx.lease, :init, :put_object, 30_000, ctx.opts)

    results =
      race(fn _ ->
        ArchiveUploads.authorize(:init, ctx.lease, dispatch.id, principal, context, ctx.opts)
      end)

    assert [{:ok, grant}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert Enum.count(results, &(&1 == {:error, :init_dispatch_already_marked})) == 7
    assert grant["remaining_ms"] in 1..5000
    assert grant["byte_length"] == 1 and grant["object_sha256"] == digest("i")
    assert grant["local_storage_id"] == ctx.block.storage_id
    assert grant["object_key"] == "recordings/v1/#{ctx.block.block_key}/init.mp4"
    assert [marked] = dispatches(ctx)

    assert marked.init_authority_revision == 1 and
             marked.init_authority_sha256 == context.desired_sha256

    assert marked.init_storage_boot_id == context.storage_boot_id and
             marked.init_nonce_sha256 == digest(context.nonce)

    assert DateTime.diff(marked.init_deadline_at, marked.marked_at, :millisecond) in 1..5000

    assert {:ok, {:already_marked, _}} =
             ArchiveUploads.mark_dispatch(ctx.lease, dispatch.id, ctx.opts)

    assert {:ok, _} =
             ArchiveAuthorities.revoke(:init, @installation, revoke_document(ctx, "2"), ctx.opts)

    assert {:ok, :released} = RecordingBlocks.release_upload(ctx.lease, ctx.opts)

    assert {:ok, replacement} =
             RecordingBlocks.acquire_upload(ctx.block.id, Ecto.UUID.generate(), 30_000, ctx.opts)

    verification = %{
      "schema_version" => 1,
      "put_request_sha256" => digest("invented-signed-request"),
      "etag" => "\"invented-strong-etag\"",
      "version_id" => "invented-version",
      "byte_length" => 1,
      "object_sha256" => digest("i"),
      "encryption" => "AES256"
    }

    assert {:error, :archive_upload_dispatch_conflict} =
             ArchiveUploads.observe_verification(
               :init,
               replacement,
               dispatch.id,
               principal,
               context,
               verification,
               ctx.opts
             )

    assert {:error, :init_verification_origin_mismatch} =
             ArchiveUploads.observe_verification(
               :init,
               ctx.lease,
               dispatch.id,
               %{principal | credential_generation: 2},
               context,
               verification,
               ctx.opts
             )

    for invalid <- [
          Map.put(verification, "object_sha256", digest("wrong")),
          Map.put(verification, "byte_length", 2),
          Map.put(verification, "etag", "W/\"weak\""),
          Map.put(verification, "encryption", "none"),
          Map.put(verification, "extra", true)
        ] do
      assert {:error, :invalid_init_verification} =
               ArchiveUploads.observe_verification(
                 :init,
                 ctx.lease,
                 dispatch.id,
                 principal,
                 context,
                 invalid,
                 ctx.opts
               )
    end

    assert {:ok, first} =
             ArchiveUploads.observe_verification(
               :init,
               ctx.lease,
               dispatch.id,
               principal,
               context,
               verification,
               ctx.opts
             )

    assert {:ok, retry} =
             ArchiveUploads.observe_verification(
               :init,
               ctx.lease,
               dispatch.id,
               principal,
               context,
               verification,
               ctx.opts
             )

    assert first.init_verified_at == retry.init_verified_at

    assert {:error, :init_verification_conflict} =
             ArchiveUploads.observe_verification(
               :init,
               ctx.lease,
               dispatch.id,
               principal,
               context,
               Map.put(verification, "etag", "\"invented-other-etag\""),
               ctx.opts
             )

    assert {:ok, unknown} = ArchiveUploads.observe_unknown(ctx.lease, dispatch.id, ctx.opts)

    assert unknown.init_verification == verification and
             unknown.init_verified_at == first.init_verified_at

    assert unknown.init_verification_conflict_at != nil and unknown.marked_at == marked.marked_at

    assert {:ok, received} =
             ArchiveUploads.observe_response(ctx.lease, dispatch.id, %{"status" => 200}, ctx.opts)

    assert received.init_verification == verification and received.unknown_at != nil
    assert {:ok, block} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)
    assert block.state == :uploading and block.descriptor == ctx.block.descriptor

    assert {:ok, %{capability_state: :unqualified}} =
             Ash.get(ArchiveBinding, ctx.binding.id, ctx.opts)
  end

  test "init grants reject changed boot, local storage, media operation and bookkeeping markers",
       ctx do
    bind(ctx)
    {principal, context} = install_init(ctx)

    assert {:ok, dispatch} =
             ArchiveUploads.prepare_dispatch(ctx.lease, :init, :put_object, 30_000, ctx.opts)

    assert {:error, :init_authority_context_mismatch} =
             ArchiveUploads.authorize(
               :init,
               ctx.lease,
               dispatch.id,
               principal,
               %{context | storage_boot_id: Ecto.UUID.generate()},
               ctx.opts
             )

    assert {:error, :archive_upload_dispatch_conflict} =
             ArchiveUploads.authorize(
               :init,
               %{ctx.lease | upload_token: "invented-wrong"},
               dispatch.id,
               principal,
               context,
               ctx.opts
             )

    assert {:ok, media} = dispatch(ctx)

    assert {:error, :init_authority_context_mismatch} =
             ArchiveUploads.authorize(:init, ctx.lease, media.id, principal, context, ctx.opts)

    assert Enum.all?(dispatches(ctx), &is_nil(&1.marked_at))

    {principal, context} =
      install_init(ctx, "2", &Map.put(&1, "local_storage_id", Ecto.UUID.generate()))

    assert {:error, :init_authority_context_mismatch} =
             ArchiveUploads.authorize(:init, ctx.lease, dispatch.id, principal, context, ctx.opts)

    {principal, context} = install_init(ctx, "3")

    assert {:ok, {:marked, original}} =
             ArchiveUploads.mark_dispatch(ctx.lease, dispatch.id, ctx.opts)

    assert {:error, :init_dispatch_already_marked} =
             ArchiveUploads.authorize(:init, ctx.lease, dispatch.id, principal, context, ctx.opts)

    assert {:ok, retained} = Ash.get(ArchiveUploadDispatch, dispatch.id, ctx.opts)
    assert retained.marked_at == original.marked_at and retained.init_authority_revision == nil
  end

  for {restriction, denial} <- [stop: :recording_stopped, revoke: :init_authority_not_applied] do
    test "#{restriction} acknowledges only after an in-flight init grant commits", ctx do
      bind(ctx)
      {principal, context} = install_init(ctx)

      assert {:ok, dispatch} =
               ArchiveUploads.prepare_dispatch(ctx.lease, :init, :put_object, 30_000, ctx.opts)

      holder = hold_block(ctx)
      assert_receive {:block_holder, holder_pid}, 5_000
      assert_receive :block_locked, 5_000

      admission =
        database_client(:init_grant, fn ->
          ArchiveUploads.authorize(:init, ctx.lease, dispatch.id, principal, context, ctx.opts)
        end)

      assert_receive {:init_grant, admission_pid}, 5_000
      assert blocked_by?(admission_pid, holder_pid)
      restriction = unquote(restriction)

      restriction_task =
        database_client(:restriction, fn ->
          restrict_init(restriction, ctx)
        end)

      assert_receive {:restriction, restriction_pid}, 5_000
      assert blocked_by?(restriction_pid, admission_pid)
      reference = restriction_task.ref
      refute_receive {^reference, _}, 0
      send(holder.pid, :release_block)
      assert {:ok, :released} = Task.await(holder, 5_000)
      assert {:ok, %{"status" => "granted"}} = Task.await(admission, 5_000)
      assert {:ok, _} = Task.await(restriction_task, 5_000)

      expected = unquote(denial)

      assert {:error, ^expected} =
               ArchiveUploads.authorize(
                 :init,
                 ctx.lease,
                 dispatch.id,
                 principal,
                 context,
                 ctx.opts
               )

      assert [marked] = dispatches(ctx)
      assert marked.marked_at != nil and marked.init_authority_revision == 1
    end
  end

  test "authority expiry while waiting on the frozen block rolls back the first marker", ctx do
    bind(ctx)
    {principal, context} = install_init(ctx)

    assert {:ok, dispatch} =
             ArchiveUploads.prepare_dispatch(ctx.lease, :init, :put_object, 30_000, ctx.opts)

    holder = hold_block(ctx)
    assert_receive {:block_holder, holder_pid}, 5_000
    assert_receive :block_locked, 5_000

    # The authority's two-second lifetime starts once the setup above is done,
    # so only the admission's own reads come before it is judged live.
    expires_ms = expire_applied_authority_in(ctx.binding.id, 2_000)

    admission =
      database_client(:expiring_grant, fn ->
        ArchiveUploads.authorize(:init, ctx.lease, dispatch.id, principal, context, ctx.opts)
      end)

    assert_receive {:expiring_grant, admission_pid}, 5_000
    assert blocked_by?(admission_pid, holder_pid)
    assert database_clock_reaches?(expires_ms)
    send(holder.pid, :release_block)
    assert {:ok, :released} = Task.await(holder, 5_000)
    assert {:error, :upload_dispatch_expired} = Task.await(admission, 5_000)
    assert [retained] = dispatches(ctx)
    assert retained.marked_at == nil and retained.init_authority_revision == nil

    assert {:error, :init_authority_expired} =
             ArchiveUploads.authorize(:init, ctx.lease, dispatch.id, principal, context, ctx.opts)

    assert {:ok, block} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)
    assert block.descriptor == ctx.block.descriptor and block.state == :uploading
  end

  test "a fractional millisecond cannot commit the only init grant", ctx do
    bind(ctx)
    {principal, context} = install_init(ctx)

    assert {:ok, dispatch} =
             ArchiveUploads.prepare_dispatch(ctx.lease, :init, :put_object, 30_000, ctx.opts)

    granted =
      Enum.reduce_while([500, 2_000, 8_000, 20_000, 80_000, 250_000], false, fn lead, _ ->
        assert %{num_rows: 1} = shift_dispatch_deadline(dispatch.id, lead)

        case ArchiveUploads.authorize(:init, ctx.lease, dispatch.id, principal, context, ctx.opts) do
          {:ok, grant} ->
            assert grant["remaining_ms"] in 1..5000
            assert [marked] = dispatches(ctx)
            assert DateTime.diff(marked.init_deadline_at, marked.marked_at, :millisecond) >= 1
            {:halt, true}

          {:error, :upload_dispatch_expired} ->
            assert [retained] = dispatches(ctx)
            assert retained.marked_at == nil and retained.init_authority_revision == nil
            {:cont, false}

          other ->
            flunk("short init grant returned #{inspect(other)}")
        end
      end)

    if granted == false do
      assert %{num_rows: 1} = restore_dispatch_deadline(dispatch.id)

      assert {:ok, grant} =
               ArchiveUploads.authorize(
                 :init,
                 ctx.lease,
                 dispatch.id,
                 principal,
                 context,
                 ctx.opts
               )

      assert grant["remaining_ms"] in 1..5000
      assert [marked] = dispatches(ctx)
      assert marked.marked_at != nil and marked.init_authority_revision == 1
    end
  end

  defp restrict_init(:stop, ctx),
    do: RecordingControl.stop(@installation, stop_document(), ctx.opts)

  defp restrict_init(:revoke, ctx),
    do: ArchiveAuthorities.revoke(:init, @installation, revoke_document(ctx, "2"), ctx.opts)

  defp shift_dispatch_deadline(id, lead_us) do
    Repo.query!(
      "UPDATE platform.camera_archive_upload_dispatches " <>
        "SET deadline_at = clock_timestamp() + ($2 * interval '1 microsecond') WHERE id = $1",
      [Ecto.UUID.dump!(id), lead_us]
    )
  end

  defp restore_dispatch_deadline(id) do
    Repo.query!(
      "UPDATE platform.camera_archive_upload_dispatches " <>
        "SET deadline_at = prepared_at + interval '20 seconds' WHERE id = $1",
      [Ecto.UUID.dump!(id)]
    )
  end

  # Sets the applied authority to expire `lead_ms` after the database clock and
  # returns that expiry in database milliseconds.
  defp expire_applied_authority_in(id, lead_ms) do
    %{rows: [[expires_ms]]} =
      Repo.query!(
        "UPDATE platform.camera_archive_init_authorities " <>
          "SET expires_at = clock_timestamp() + ($2 * interval '1 millisecond') " <>
          "WHERE archive_binding_id = $1 AND state = 'applied' " <>
          "RETURNING ceil(extract(epoch FROM expires_at) * 1000)::bigint",
        [Ecto.UUID.dump!(id), lead_ms]
      )

    expires_ms
  end

  # Polls the database clock until it is past `target_ms`, for at most a minute.
  defp database_clock_reaches?(target_ms, attempts \\ 600) do
    remaining = target_ms - database_ms()

    cond do
      remaining < 0 ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(min(remaining + 1, 100))
        database_clock_reaches?(target_ms, attempts - 1)
    end
  end

  defp hold_block(ctx) do
    parent = self()

    database_client(:block_holder, fn ->
      Repo.transaction(fn ->
        Repo.query!("SELECT id FROM platform.camera_recording_blocks WHERE id = $1 FOR UPDATE", [
          Ecto.UUID.dump!(ctx.block.id)
        ])

        send(parent, :block_locked)

        receive do
          :release_block -> :released
        after
          15_000 -> flunk("test block lock was not released")
        end
      end)
    end)
  end
end
