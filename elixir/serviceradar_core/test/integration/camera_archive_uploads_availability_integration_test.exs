defmodule ServiceRadar.Camera.ArchiveUploadsAvailabilityIntegrationTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.Test.CameraArchiveAuthorityFixtures
  import ServiceRadar.Test.CameraArchiveFixtures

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

  for role <- [:init, :media, :manifest], conflict <- [:response, :verification] do
    test "late #{conflict} conflict for #{role} excludes availability while keeping publication history",
         ctx do
      bind(ctx)
      media = verified_object(ctx, :media)
      init = verified_object(ctx, :init)
      manifest = verified_object(ctx, :manifest)
      assert {:ok, receipt} = ArchiveUploads.publish_archive(ctx.lease, ctx.opts)
      assert {:ok, :released} = RecordingBlocks.release_upload(ctx.lease, ctx.opts)
      role = unquote(role)
      original = %{init: init, media: media, manifest: manifest}[role]
      assert_late_conflict(unquote(conflict), role, original, ctx)

      assert {:ok, status} = ArchiveUploads.publication_status(ctx.block.id, ctx.opts)
      assert status.status == :reconciliation_required
      assert status.roles[role] == :conflicted
      assert status.result == receipt

      assert {:ok, fresh} =
               RecordingBlocks.acquire_upload(
                 ctx.block.id,
                 Ecto.UUID.generate(),
                 30_000,
                 ctx.opts
               )

      assert {:error, :archive_publication_unverified} =
               ArchiveUploads.publish_archive(fresh, ctx.opts)

      assert {:ok, retained} = Ash.get(ArchiveUploadDispatch, original.dispatch.id, ctx.opts)

      field =
        %{init: :init_verification, media: :media_verification, manifest: :manifest_verification}[
          role
        ]

      assert Map.fetch!(retained, field) == original.verification
      assert {:ok, block} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)
      assert DateTime.to_iso8601(block.archive_published_at) == receipt["published_at"]
      assert block.archive_manifest_dispatch_id == manifest.dispatch.id
    end
  end

  @tag archive_ranges: true
  test "archive reads derive exact bounded ranges from current published proofs without renewing ownership",
       ctx do
    ctx = Map.put(ctx, :object_versions, %{init: nil})

    assert {:error, :archive_unavailable} =
             ArchiveUploads.archive_range(ctx.source.id, ctx.block.id, :init, ctx.opts)

    bind(ctx)
    verified_object(ctx, :media)
    verified_object(ctx, :init)
    manifest = verified_object(ctx, :manifest)

    assert {:error, :archive_unavailable} =
             ArchiveUploads.archive_range(ctx.source.id, ctx.block.id, {:fragment, 0}, ctx.opts)

    assert {:ok, receipt} = ArchiveUploads.publish_archive(ctx.lease, ctx.opts)
    assert {:ok, :released} = RecordingBlocks.release_upload(ctx.lease, ctx.opts)
    assert {:ok, _} = RecordingControl.stop(@installation, stop_document(), ctx.opts)
    assert {:ok, retained} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)
    retained_dispatches = Enum.sort_by(dispatches(ctx), & &1.id)

    common = %{
      "schema_version" => 1,
      "binding_id" => ctx.binding.id,
      "destination_sha256" => ctx.binding.destination_sha256,
      "descriptor_sha256" => ctx.block.descriptor_sha256,
      "manifest_verification_sha256" => manifest.dispatch.manifest_verification_sha256,
      "block_id" => ctx.block.id
    }

    assert {:ok, init} =
             ArchiveUploads.archive_range(ctx.source.id, ctx.block.id, :init, ctx.opts)

    assert init ==
             Map.merge(common, %{
               "object_key" => "recordings/v1/#{ctx.block.block_key}/init.mp4",
               "first" => 0,
               "last" => 0,
               "size" => 1,
               "etag" => ~s("synthetic-init-etag"),
               "version_id" => nil,
               "sha256" => digest("i")
             })

    assert {:ok, fragment} =
             ArchiveUploads.archive_range(ctx.source.id, ctx.block.id, {:fragment, 1}, ctx.opts)

    assert fragment ==
             Map.merge(common, %{
               "object_key" => "recordings/v1/#{ctx.block.block_key}/media.m4s",
               "first" => 2,
               "last" => 4_194_305,
               "size" => 8_388_611,
               "etag" => ~s("synthetic-media-etag"),
               "version_id" => "synthetic-media-version",
               "sha256" => digest(:binary.copy("c", 4_194_304))
             })

    assert {:error, :recording_range_too_large} =
             ArchiveUploads.archive_range(ctx.source.id, ctx.block.id, {:fragment, 2}, ctx.opts)

    for selector <- [
          :media,
          :manifest,
          {:fragment, -1},
          {:fragment, "1"},
          {:fragment, 3},
          {:fragment, 4096}
        ] do
      assert {:error, :invalid_recording_range} =
               ArchiveUploads.archive_range(ctx.source.id, ctx.block.id, selector, ctx.opts)
    end

    assert {:error, :recording_block_not_found} =
             ArchiveUploads.archive_range(Ecto.UUID.generate(), ctx.block.id, :init, ctx.opts)

    assert {:error, :recording_block_not_found} =
             ArchiveUploads.archive_range(ctx.source.id, Ecto.UUID.generate(), :init, ctx.opts)

    assert {:ok, ^retained} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)
    assert Enum.sort_by(dispatches(ctx), & &1.id) == retained_dispatches

    assert {:error, :archive_upload_response_conflict} =
             ArchiveUploads.observe_response(
               ctx.lease,
               manifest.dispatch.id,
               %{"status" => 503},
               ctx.opts
             )

    assert {:error, :archive_unavailable} =
             ArchiveUploads.archive_range(ctx.source.id, ctx.block.id, {:fragment, 1}, ctx.opts)

    assert {:ok, %{status: :reconciliation_required, result: ^receipt}} =
             ArchiveUploads.publication_status(ctx.block.id, ctx.opts)
  end

  test "publication owners reject ambient transactions and invalid actors without creating evidence",
       ctx do
    bind(ctx)

    for opts <- [[], [actor: %{role: :viewer, id: "synthetic-viewer"}]] do
      assert {:error, :invalid_dispatcher} = ArchiveUploads.publication_status(ctx.block.id, opts)

      assert {:error, :invalid_dispatcher} =
               ArchiveUploads.archive_inventory(ctx.source.id, [], opts)

      assert {:error, :invalid_dispatcher} =
               ArchiveUploads.archive_range(ctx.source.id, ctx.block.id, :init, opts)

      assert {:error, :invalid_dispatcher} = ArchiveUploads.prepare_manifest(ctx.lease, opts)

      assert {:error, :invalid_dispatcher} =
               ArchiveUploads.prepare_manifest_dispatch(ctx.lease, 30_000, opts)

      assert {:error, :invalid_dispatcher} = ArchiveUploads.publish_archive(ctx.lease, opts)
    end

    assert {:ok, :checked} =
             Repo.transaction(fn ->
               assert {:error, :ambient_transaction} =
                        ArchiveUploads.publication_status(ctx.block.id, ctx.opts)

               assert {:error, :ambient_transaction} =
                        ArchiveUploads.archive_inventory(ctx.source.id, [], ctx.opts)

               assert {:error, :ambient_transaction} =
                        ArchiveUploads.archive_range(ctx.source.id, ctx.block.id, :init, ctx.opts)

               assert {:error, :ambient_transaction} =
                        ArchiveUploads.prepare_manifest(ctx.lease, ctx.opts)

               assert {:error, :ambient_transaction} =
                        ArchiveUploads.prepare_manifest_dispatch(ctx.lease, 30_000, ctx.opts)

               assert {:error, :ambient_transaction} =
                        ArchiveUploads.publish_archive(ctx.lease, ctx.opts)

               :checked
             end)

    assert [] = intents(ctx)
    assert [] = dispatches(ctx)
  end

  defp assert_late_conflict(:response, _role, original, ctx) do
    assert {:error, :archive_upload_response_conflict} =
             ArchiveUploads.observe_response(
               ctx.lease,
               original.dispatch.id,
               %{"status" => 503},
               ctx.opts
             )
  end

  defp assert_late_conflict(:verification, role, original, ctx) do
    reason =
      %{
        init: :init_verification_conflict,
        media: :media_verification_conflict,
        manifest: :manifest_verification_conflict
      }[role]

    assert {:error, ^reason} =
             ArchiveUploads.observe_verification(
               role,
               ctx.lease,
               original.dispatch.id,
               original.principal,
               original.context,
               %{original.verification | "etag" => ~s("synthetic-conflicting-etag")},
               ctx.opts
             )
  end
end
