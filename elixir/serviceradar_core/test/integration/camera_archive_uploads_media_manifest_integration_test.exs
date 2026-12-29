defmodule ServiceRadar.Camera.ArchiveUploadsMediaManifestIntegrationTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.Test.CameraArchiveAuthorityFixtures
  import ServiceRadar.Test.CameraArchiveFixtures

  alias ServiceRadar.Camera.ArchiveAuthorities
  alias ServiceRadar.Camera.ArchiveInitAuthority
  alias ServiceRadar.Camera.ArchiveManifestAuthority
  alias ServiceRadar.Camera.ArchiveMediaAuthority
  alias ServiceRadar.Camera.ArchiveUploadDispatch
  alias ServiceRadar.Camera.ArchiveUploads
  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadar.Camera.RecordingBlocks
  alias ServiceRadar.Camera.RecordingControl
  alias ServiceRadarRecordingMetadata.Manifest

  @moduletag :integration
  @moduletag sandbox: :unboxed
  @moduletag :tmp_dir

  @installation archive_installation()

  setup tags do
    setup_archive(tags)
  end

  test "media purpose is separately persisted and init authority cannot mark its dispatch", ctx do
    bind(ctx)
    {principal, init_context} = install_init(ctx)
    assert {:ok, dispatch} = dispatch(ctx)

    assert {:error, :init_authority_context_mismatch} =
             ArchiveUploads.authorize(
               :init,
               ctx.lease,
               dispatch.id,
               principal,
               init_context,
               ctx.opts
             )

    assert {:error, :media_authority_not_found} =
             ArchiveUploads.authorize(
               :media,
               ctx.lease,
               dispatch.id,
               principal,
               init_context,
               ctx.opts
             )

    assert {:ok, nil} =
             Ash.get(
               ArchiveMediaAuthority,
               ctx.binding.id,
               Keyword.put(ctx.opts, :not_found_error?, false)
             )

    {^principal, context} = install_media(ctx)
    assert {:ok, init} = Ash.get(ArchiveInitAuthority, ctx.binding.id, ctx.opts)
    assert init.desired_sha256 == init_context.desired_sha256
    assert {:ok, media} = Ash.get(ArchiveMediaAuthority, ctx.binding.id, ctx.opts)
    assert media.desired_sha256 == context.desired_sha256
    refute media.desired_sha256 == init.desired_sha256

    results =
      race(fn ->
        ArchiveUploads.authorize(:media, ctx.lease, dispatch.id, principal, context, ctx.opts)
      end)

    assert Enum.count(results, &match?({:ok, %{"status" => "granted"}}, &1)) == 1
    assert Enum.count(results, &match?({:error, :media_dispatch_already_marked}, &1)) == 7
    assert [retained] = dispatches(ctx)
    assert retained.media_authority_revision == 1
    assert retained.init_authority_revision == nil
    assert retained.media_verification == nil

    assert DateTime.diff(retained.media_deadline_at, retained.marked_at, :millisecond) in 1..30_000
  end

  test "media verification retains original grant evidence after revoke and replacement, with permanent conflicts",
       ctx do
    bind(ctx)
    {principal, context} = install_media(ctx)
    assert {:ok, dispatch} = dispatch(ctx)

    assert {:ok, grant} =
             ArchiveUploads.authorize(
               :media,
               ctx.lease,
               dispatch.id,
               principal,
               context,
               ctx.opts
             )

    assert {:ok, _} =
             ArchiveAuthorities.revoke(:media, @installation, revoke_document(ctx, "2"), ctx.opts)

    assert {:ok, :released} = RecordingBlocks.release_upload(ctx.lease, ctx.opts)

    assert {:ok, replacement} =
             RecordingBlocks.acquire_upload(ctx.block.id, Ecto.UUID.generate(), 30_000, ctx.opts)

    verification = %{
      "schema_version" => 1,
      "put_request_sha256" => digest("synthetic signed media request"),
      "etag" => ~s("synthetic-media-etag"),
      "version_id" => "synthetic-media-version",
      "byte_length" => grant["byte_length"],
      "object_sha256" => grant["object_sha256"],
      "encryption" => "AES256"
    }

    assert {:error, :media_verification_origin_mismatch} =
             ArchiveUploads.observe_verification(
               :media,
               ctx.lease,
               dispatch.id,
               principal,
               %{context | nonce: digest("different")},
               verification,
               ctx.opts
             )

    assert {:ok, recorded} =
             ArchiveUploads.observe_verification(
               :media,
               ctx.lease,
               dispatch.id,
               principal,
               context,
               verification,
               ctx.opts
             )

    assert recorded.media_verification == verification
    assert recorded.media_verified_at != nil and recorded.init_verified_at == nil

    assert {:ok, exact} =
             ArchiveUploads.observe_verification(
               :media,
               ctx.lease,
               dispatch.id,
               principal,
               context,
               verification,
               ctx.opts
             )

    assert exact.media_verified_at == recorded.media_verified_at

    assert {:error, :archive_upload_dispatch_conflict} =
             ArchiveUploads.authorize(
               :media,
               replacement,
               dispatch.id,
               principal,
               context,
               ctx.opts
             )

    assert {:error, :media_verification_conflict} =
             ArchiveUploads.observe_verification(
               :media,
               ctx.lease,
               dispatch.id,
               principal,
               context,
               %{verification | "etag" => ~s("different")},
               ctx.opts
             )

    assert {:error, :media_verification_conflict} =
             ArchiveUploads.observe_verification(
               :media,
               ctx.lease,
               dispatch.id,
               principal,
               context,
               verification,
               ctx.opts
             )

    assert [conflicted] = dispatches(ctx)
    assert conflicted.media_verification == verification
    assert conflicted.media_verification_conflict_at
    assert {:ok, block} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)
    assert block.descriptor == ctx.block.descriptor and block.state == :uploading
  end

  test "manifest identity consumes independent verified epochs without changing the frozen descriptor",
       ctx do
    bind(ctx)

    assert {:ok,
            %{
              status: :media_required,
              roles: %{init: :missing, media: :missing, manifest: :missing},
              result: nil
            }} =
             ArchiveUploads.publication_status(ctx.block.id, ctx.opts)

    assert {:error, :archive_dependencies_unverified} =
             ArchiveUploads.prepare_manifest(ctx.lease, ctx.opts)

    assert [] = intents(ctx)
    media = verified_object(ctx, :media)
    assert {:ok, :released} = RecordingBlocks.release_upload(ctx.lease, ctx.opts)

    assert {:ok, lease} =
             RecordingBlocks.acquire_upload(ctx.block.id, Ecto.UUID.generate(), 30_000, ctx.opts)

    next = %{ctx | lease: lease}
    init = verified_object(next, :init)
    assert init.dispatch.upload_epoch != media.dispatch.upload_epoch

    assert {:ok,
            %{
              status: :manifest_required,
              roles: %{init: :verified, media: :verified, manifest: :missing}
            }} =
             ArchiveUploads.publication_status(ctx.block.id, ctx.opts)

    assert {:ok, %{intent: intent, bytes: bytes}} =
             ArchiveUploads.prepare_manifest(lease, ctx.opts)

    assert intent.init_dispatch_id == init.dispatch.id
    assert intent.init_verification_sha256 == init.dispatch.init_verification_sha256
    assert intent.media_dispatch_id == media.dispatch.id
    assert intent.media_verification_sha256 == media.dispatch.media_verification_sha256
    assert intent.object_key == "recordings/v1/#{ctx.block.block_key}/manifest.json"
    assert intent.byte_length == byte_size(bytes) and intent.object_sha256 == digest(bytes)
    assert {:ok, decoded} = Manifest.decode(bytes, ctx.block.descriptor["identity"])
    assert decoded["init"]["etag"] == ~s("synthetic-init-etag")
    assert decoded["media"]["etag"] == ~s("synthetic-media-etag")
    assert decoded["fragments"] == ctx.block.descriptor["fragments"]

    assert {:ok, %{intent: retry, bytes: ^bytes}} =
             ArchiveUploads.prepare_manifest(lease, ctx.opts)

    assert retry.id == intent.id and retry.inserted_at == intent.inserted_at
    assert {:ok, retained} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)
    assert retained.descriptor == ctx.block.descriptor
    assert retained.descriptor_sha256 == ctx.block.descriptor_sha256
    assert retained.archive_published_at == nil
  end

  test "an unmarked manifest remains tied to its original lease and unavailable after replacement",
       ctx do
    bind(ctx)
    verified_object(ctx, :media)
    verified_object(ctx, :init)
    assert {:ok, dispatch} = ArchiveUploads.prepare_manifest_dispatch(ctx.lease, 30_000, ctx.opts)
    assert dispatch.marked_at == nil
    assert {:ok, :released} = RecordingBlocks.release_upload(ctx.lease, ctx.opts)

    assert {:ok, next} =
             RecordingBlocks.acquire_upload(ctx.block.id, Ecto.UUID.generate(), 30_000, ctx.opts)

    assert {:error, :archive_upload_dispatch_conflict} =
             ArchiveUploads.prepare_manifest_dispatch(next, 30_000, ctx.opts)

    assert {:error, :upload_lease_lost} = ArchiveUploads.publish_archive(ctx.lease, ctx.opts)

    assert {:error, :archive_publication_unverified} =
             ArchiveUploads.publish_archive(next, ctx.opts)

    assert {:ok, %{status: :reconciliation_required, roles: %{manifest: :prepared}, result: nil}} =
             ArchiveUploads.publication_status(ctx.block.id, ctx.opts)

    assert {:ok, retained} = Ash.get(ArchiveUploadDispatch, dispatch.id, ctx.opts)
    assert dispatch_identity(retained) == dispatch_identity(dispatch)
    assert retained.marked_at == nil and retained.manifest_authority_revision == nil
  end

  test "manifest grant rechecks its source evidence and preserves a prepared attempt on conflict",
       ctx do
    bind(ctx)
    verified_object(ctx, :media)
    init = verified_object(ctx, :init)
    assert {:ok, manifest} = ArchiveUploads.prepare_manifest_dispatch(ctx.lease, 30_000, ctx.opts)
    {principal, context} = install_manifest(ctx)
    assert {:ok, authority} = Ash.get(ArchiveManifestAuthority, ctx.binding.id, ctx.opts)
    assert authority.desired_sha256 == context.desired_sha256

    assert {:error, :archive_upload_response_conflict} =
             ArchiveUploads.observe_response(
               ctx.lease,
               init.dispatch.id,
               %{"status" => 503},
               ctx.opts
             )

    assert {:error, :archive_upload_intent_conflict} =
             ArchiveUploads.authorize(
               :manifest,
               ctx.lease,
               manifest.id,
               principal,
               context,
               ctx.opts
             )

    assert {:ok, unchanged} = Ash.get(ArchiveUploadDispatch, manifest.id, ctx.opts)
    assert unchanged.marked_at == nil and unchanged.manifest_authority_revision == nil

    assert {:ok,
            %{
              status: :reconciliation_required,
              roles: %{init: :conflicted, manifest: :conflicted}
            }} =
             ArchiveUploads.publication_status(ctx.block.id, ctx.opts)
  end

  test "stop refuses a new init dispatch and leaves the retained media attempt unchanged", ctx do
    bind(ctx)
    media = verified_object(ctx, :media)

    assert {:ok, %{"stop_enforced" => true}} =
             RecordingControl.stop(@installation, stop_document(), ctx.opts)

    assert {:error, :recording_stopped} =
             ArchiveUploads.prepare_dispatch(ctx.lease, :init, :put_object, 30_000, ctx.opts)

    assert [retained] = dispatches(ctx)
    assert dispatch_identity(retained) == dispatch_identity(media.dispatch)
    assert retained.deadline_at == media.dispatch.deadline_at
    assert Enum.filter(intents(ctx), &(&1.object_role == :init)) == []

    assert {:ok, retried} =
             ArchiveUploads.prepare_dispatch(ctx.lease, :media, :put_object, 30_000, ctx.opts)

    assert retried.id == media.dispatch.id
    assert retried.deadline_at == media.dispatch.deadline_at
    assert [unchanged] = dispatches(ctx)
    assert dispatch_identity(unchanged) == dispatch_identity(media.dispatch)
  end

  test "stop refuses a new manifest dispatch without changing verified init or media attempts",
       ctx do
    bind(ctx)
    media = verified_object(ctx, :media)
    init = verified_object(ctx, :init)

    assert {:ok, %{status: :manifest_required}} =
             ArchiveUploads.publication_status(ctx.block.id, ctx.opts)

    assert {:ok, %{"stop_enforced" => true}} =
             RecordingControl.stop(@installation, stop_document(), ctx.opts)

    assert {:error, :recording_stopped} =
             ArchiveUploads.prepare_manifest_dispatch(ctx.lease, 30_000, ctx.opts)

    assert Enum.filter(intents(ctx), &(&1.object_role == :manifest)) == []
    retained = Map.new(dispatches(ctx), &{&1.id, dispatch_identity(&1)})
    assert retained[media.dispatch.id] == dispatch_identity(media.dispatch)
    assert retained[init.dispatch.id] == dispatch_identity(init.dispatch)
    assert {:ok, media_row} = Ash.get(ArchiveUploadDispatch, media.dispatch.id, ctx.opts)
    assert {:ok, init_row} = Ash.get(ArchiveUploadDispatch, init.dispatch.id, ctx.opts)
    assert media_row.deadline_at == media.dispatch.deadline_at
    assert init_row.deadline_at == init.dispatch.deadline_at
  end
end
