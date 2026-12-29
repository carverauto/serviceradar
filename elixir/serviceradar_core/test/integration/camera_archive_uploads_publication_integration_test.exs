defmodule ServiceRadar.Camera.ArchiveUploadsPublicationIntegrationTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.Test.CameraArchiveAuthorityFixtures
  import ServiceRadar.Test.CameraArchiveFixtures

  alias ServiceRadar.Camera.ArchiveAuthorities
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

  test "verified manifest publishes once under a new lease after stop and authority revocation",
       ctx do
    bind(ctx)
    verified_object(ctx, :media)
    verified_object(ctx, :init)
    manifest = verified_object(ctx, :manifest, 5000)
    Process.sleep(5_100)

    assert %{rows: [[true]]} =
             Repo.query!(
               "SELECT manifest_deadline_at < clock_timestamp() FROM platform.camera_archive_upload_dispatches WHERE id = $1",
               [Ecto.UUID.dump!(manifest.dispatch.id)]
             )

    assert {:ok, _} =
             ArchiveAuthorities.revoke(
               :manifest,
               @installation,
               revoke_document(ctx, "2"),
               ctx.opts
             )

    assert {:ok, %{"stop_enforced" => true}} =
             RecordingControl.stop(@installation, stop_document(), ctx.opts)

    assert {:ok, :released} = RecordingBlocks.release_upload(ctx.lease, ctx.opts)

    assert {:ok, lease} =
             RecordingBlocks.acquire_upload(ctx.block.id, Ecto.UUID.generate(), 30_000, ctx.opts)

    assert {:ok, %{status: :archive_verified, result: nil}} =
             ArchiveUploads.publication_status(ctx.block.id, ctx.opts)

    assert {:error, :upload_lease_lost} = ArchiveUploads.publish_archive(ctx.lease, ctx.opts)

    results = race(fn -> ArchiveUploads.publish_archive(lease, ctx.opts) end)
    assert Enum.all?(results, &match?({:ok, _}, &1))
    assert [{:ok, receipt}] = Enum.uniq(results)
    assert receipt["schema_version"] == 1 and receipt["status"] == "archive_published"
    assert receipt["block_id"] == ctx.block.id
    assert receipt["manifest_dispatch_id"] == manifest.dispatch.id

    assert receipt["manifest_verification_sha256"] ==
             manifest.dispatch.manifest_verification_sha256

    assert receipt["recording_readiness"] == "unavailable" and
             receipt["archive_readiness"] == "unavailable"

    assert map_size(receipt) == 8
    assert {:ok, published} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)
    assert receipt["published_at"] == DateTime.to_iso8601(published.archive_published_at)
    assert published.state == :uploading and published.descriptor == ctx.block.descriptor
    assert {:ok, :released} = RecordingBlocks.release_upload(lease, ctx.opts)

    assert {:ok, %{status: :available, result: ^receipt}} =
             ArchiveUploads.publication_status(ctx.block.id, ctx.opts)

    assert {:ok, retained} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)

    assert retained.state == :sealed and
             retained.archive_published_at == published.archive_published_at

    assert {:ok, dispatch} = Ash.get(ArchiveUploadDispatch, manifest.dispatch.id, ctx.opts)
    assert dispatch_identity(dispatch) == dispatch_identity(manifest.dispatch)
    assert dispatch.manifest_verified_at == manifest.dispatch.manifest_verified_at
  end

  test "recovery closure withholds publication without discarding its committed receipt", ctx do
    bind(ctx)
    verified_object(ctx, :media)
    verified_object(ctx, :init)
    manifest = verified_object(ctx, :manifest)
    File.rm!(ctx.recovery.path)

    assert {:error, :nvr_recovery_closed} = ArchiveUploads.publish_archive(ctx.lease, ctx.opts)

    assert {:ok, %{status: :archive_verified, result: nil}} =
             ArchiveUploads.publication_status(ctx.block.id, ctx.opts)

    File.write!(ctx.recovery.path, ctx.recovery.ready)

    assert {:error, :nvr_recovery_closed} =
             close_recovery_during_query(
               ctx,
               fn query ->
                 String.starts_with?(query, "UPDATE") and
                   String.contains?(query, "camera_recording_blocks")
               end,
               fn -> ArchiveUploads.publish_archive(ctx.lease, ctx.opts) end
             )

    assert {:ok, %{status: :available, result: receipt}} =
             ArchiveUploads.publication_status(ctx.block.id, ctx.opts)

    assert receipt["manifest_dispatch_id"] == manifest.dispatch.id
    assert {:error, :nvr_recovery_closed} = ArchiveUploads.publish_archive(ctx.lease, ctx.opts)

    File.write!(ctx.recovery.path, ctx.recovery.ready)
    assert {:ok, ^receipt} = ArchiveUploads.publish_archive(ctx.lease, ctx.opts)
    File.rm!(ctx.recovery.path)
    assert {:ok, :released} = RecordingBlocks.release_upload(ctx.lease, ctx.opts)

    assert {:error, :archive_upload_response_conflict} =
             ArchiveUploads.observe_response(
               ctx.lease,
               manifest.dispatch.id,
               %{"status" => 503},
               ctx.opts
             )

    assert {:ok, %{status: :reconciliation_required, result: ^receipt}} =
             ArchiveUploads.publication_status(ctx.block.id, ctx.opts)
  end

  for operation <- [:metadata, :range, :inventory, :empty_inventory] do
    @tag archive_read_operation: operation
    test "recovery gates #{operation} and withholds results when it closes during queries", ctx do
      if ctx.archive_read_operation != :empty_inventory, do: publish_inventory_block(ctx)

      read =
        case ctx.archive_read_operation do
          :metadata ->
            fn -> ArchiveUploads.archive_metadata(ctx.source.id, ctx.block.id, ctx.opts) end

          :range ->
            fn -> ArchiveUploads.archive_range(ctx.source.id, ctx.block.id, :init, ctx.opts) end

          _ ->
            fn -> ArchiveUploads.archive_inventory(ctx.source.id, [], ctx.opts) end
        end

      assert {:ok, expected} = read.()
      File.rm!(ctx.recovery.path)
      assert {:error, :nvr_recovery_closed} = read.()
      File.write!(ctx.recovery.path, ctx.recovery.ready)

      assert {:error, :nvr_recovery_closed} =
               close_recovery_during_query(
                 ctx,
                 &String.contains?(&1, "camera_recording_blocks"),
                 read
               )

      File.write!(ctx.recovery.path, ctx.recovery.ready)
      assert {:ok, ^expected} = read.()
    end
  end

  @tag defer_upload_lease: true
  test "publication inventory advances a bounded candidate page through hidden conflicts", ctx do
    # Only reservation and freezing need the recorder claim. Start upload leases
    # just before use so they cannot expire while earlier blocks are being published.
    frozen_second = archive_context(ctx, %{})
    frozen_third = archive_context(ctx, %{})
    frozen_unpublished = archive_context(ctx, %{})

    first = ctx |> acquire_upload() |> publish_inventory_block()
    second = frozen_second |> acquire_upload() |> publish_inventory_block()
    third = frozen_third |> acquire_upload() |> publish_inventory_block()
    _unpublished = acquire_upload(frozen_unpublished)

    # Invented equal publication times exercise the UUID tie-break independently
    # of the recorder's epoch/sequence and of wall-clock capture claims.
    tied_at = ~U[2025-01-02 03:04:05.123456Z]
    older_at = ~U[2025-01-02 03:04:05.123455Z]
    tied_ids = Enum.map([first, second], &Ecto.UUID.dump!(&1.block.id))

    assert %{num_rows: 2} =
             Repo.query!(
               "UPDATE platform.camera_recording_blocks SET archive_published_at = $1 WHERE id = ANY($2::uuid[])",
               [tied_at, tied_ids]
             )

    assert %{num_rows: 1} =
             Repo.query!(
               "UPDATE platform.camera_recording_blocks SET archive_published_at = $1 WHERE id = $2",
               [older_at, Ecto.UUID.dump!(third.block.id)]
             )

    [newest, next] = Enum.sort_by([first, second], & &1.block.id, :desc)

    expected = [
      inventory_item(newest, tied_at),
      inventory_item(next, tied_at),
      inventory_item(third, older_at)
    ]

    assert {:ok, %{schema_version: 1, items: ^expected, next_cursor: nil}} =
             ArchiveUploads.archive_inventory(ctx.source.id, [], ctx.opts)

    assert {:ok, %{items: ^expected, next_cursor: nil}} =
             ArchiveUploads.archive_inventory(ctx.source.id, [limit: 20], ctx.opts)

    assert {:ok, %{items: [], next_cursor: nil}} =
             ArchiveUploads.archive_inventory(Ecto.UUID.generate(), [], ctx.opts)

    assert {:ok, page} = ArchiveUploads.archive_inventory(ctx.source.id, [limit: 1], ctx.opts)
    assert page.items == [hd(expected)]
    assert is_binary(page.next_cursor) and byte_size(page.next_cursor) <= 512

    assert {:ok, second_page} =
             ArchiveUploads.archive_inventory(
               ctx.source.id,
               [limit: 1, cursor: page.next_cursor],
               ctx.opts
             )

    assert second_page.items == [Enum.at(expected, 1)]
    assert is_binary(second_page.next_cursor)

    assert {:ok, %{items: last, next_cursor: nil}} =
             ArchiveUploads.archive_inventory(
               ctx.source.id,
               [limit: 1, cursor: second_page.next_cursor],
               ctx.opts
             )

    assert last == [List.last(expected)]

    assert {:error, :invalid_page} =
             ArchiveUploads.archive_inventory(
               Ecto.UUID.generate(),
               [cursor: page.next_cursor],
               ctx.opts
             )

    assert {:error, :archive_upload_response_conflict} =
             ArchiveUploads.observe_response(
               newest.lease,
               newest.manifest.dispatch.id,
               %{"status" => 503},
               ctx.opts
             )

    assert {:ok, %{items: [], next_cursor: cursor}} =
             ArchiveUploads.archive_inventory(ctx.source.id, [limit: 1], ctx.opts)

    assert cursor == page.next_cursor

    assert {:ok, ^second_page} =
             ArchiveUploads.archive_inventory(ctx.source.id, [limit: 1, cursor: cursor], ctx.opts)

    assert %{num_rows: 1} =
             Repo.query!(
               "UPDATE platform.camera_recording_blocks SET descriptor_sha256 = $1 WHERE id = $2",
               [String.duplicate("0", 64), Ecto.UUID.dump!(next.block.id)]
             )

    assert {:error, :recording_block_mismatch} =
             ArchiveUploads.archive_inventory(ctx.source.id, [], ctx.opts)
  end

  test "publication inventory rejects malformed pages instead of silently restarting", ctx do
    for options <- [
          nil,
          %{},
          [:limit],
          [limit: "1"],
          [limit: 0],
          [limit: 21],
          [limit: 1, limit: 2],
          [other: 1],
          [cursor: ""],
          [cursor: "!"],
          [cursor: String.duplicate("a", 513)],
          [cursor: %{}]
        ] do
      assert {:error, :invalid_page} =
               ArchiveUploads.archive_inventory(ctx.source.id, options, ctx.opts)
    end

    assert {:error, :invalid_page} = ArchiveUploads.archive_inventory("invalid", [], ctx.opts)

    cursor = %{
      "schema_version" => 1,
      "source_id" => ctx.source.id,
      "published_at" => "2025-01-02T03:04:05.000000Z",
      "id" => ctx.block.id
    }

    for invalid <- [
          Map.put(cursor, "schema_version", 2),
          Map.put(cursor, "source_id", Ecto.UUID.generate()),
          Map.put(cursor, "published_at", nil),
          Map.put(cursor, "published_at", "not-a-date"),
          Map.put(cursor, "published_at", "-9999-01-02T03:04:05.000000Z"),
          Map.put(cursor, "id", "invalid"),
          Map.put(cursor, "extra", true),
          Map.delete(cursor, "id"),
          [],
          nil
        ] do
      encoded = invalid |> Jason.encode!() |> Base.url_encode64(padding: false)

      assert {:error, :invalid_page} =
               ArchiveUploads.archive_inventory(ctx.source.id, [cursor: encoded], ctx.opts)
    end
  end

  defp publish_inventory_block(ctx) do
    bind(ctx)
    verified_object(ctx, :media)
    verified_object(ctx, :init)
    manifest = verified_object(ctx, :manifest)
    assert {:ok, _} = ArchiveUploads.publish_archive(ctx.lease, ctx.opts)
    Map.put(ctx, :manifest, manifest)
  end

  defp inventory_item(ctx, published_at) do
    %{
      block_id: ctx.block.id,
      camera_source_id: ctx.source.id,
      stream_profile_id: ctx.block.stream_profile_id,
      published_at: DateTime.to_iso8601(published_at)
    }
  end
end
