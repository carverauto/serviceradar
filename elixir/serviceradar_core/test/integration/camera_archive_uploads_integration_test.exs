defmodule ServiceRadar.Camera.ArchiveUploadsIntegrationTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.Test.CameraArchiveFixtures

  alias ServiceRadar.Camera.ArchiveBinding
  alias ServiceRadar.Camera.ArchiveQualificationReceipt
  alias ServiceRadar.Camera.ArchiveQualifications
  alias ServiceRadar.Camera.ArchiveUploadIntent
  alias ServiceRadar.Camera.ArchiveUploads
  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadar.Camera.RecordingBlocks
  alias ServiceRadar.Repo

  require Ash.Query

  @moduletag :integration
  @moduletag sandbox: :unboxed
  @moduletag :tmp_dir

  setup tags do
    setup_archive(tags)
  end

  test "preparation retains derived object identity across upload lease replacement", ctx do
    bind(ctx)
    assert {:ok, init} = ArchiveUploads.prepare(ctx.lease, :init, ctx.opts)
    assert {:ok, media} = ArchiveUploads.prepare(ctx.lease, :media, ctx.opts)
    assert init.id != media.id
    assert init.byte_length == 1 and init.object_sha256 == digest("i")
    assert media.byte_length == 3 and media.object_sha256 == digest("abc")
    assert init.object_key == "recordings/v1/#{ctx.block.block_key}/init.mp4"
    assert media.object_key == "recordings/v1/#{ctx.block.block_key}/media.m4s"

    for intent <- [init, media] do
      assert intent.recording_block_id == ctx.block.id
      assert intent.archive_binding_id == ctx.binding.id
      assert intent.descriptor_sha256 == ctx.block.descriptor_sha256
      assert intent.destination_sha256 == ctx.binding.destination_sha256
      assert intent.schema_version == 1
    end

    assert {:ok, retry} = ArchiveUploads.prepare(ctx.lease, :media, ctx.opts)
    assert persisted_identity(retry) == persisted_identity(media)
    assert {:ok, :released} = RecordingBlocks.release_upload(ctx.lease, ctx.opts)
    assert {:error, :upload_lease_lost} = ArchiveUploads.prepare(ctx.lease, :media, ctx.opts)

    assert {:ok, replacement} =
             RecordingBlocks.acquire_upload(ctx.block.id, Ecto.UUID.generate(), 30_000, ctx.opts)

    assert {:ok, retained} = ArchiveUploads.prepare(replacement, :media, ctx.opts)
    assert persisted_identity(retained) == persisted_identity(media)
    assert {:ok, %{state: :uploading}} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)

    assert {:ok, %{capability_state: :unqualified}} =
             Ash.get(ArchiveBinding, ctx.binding.id, ctx.opts)
  end

  test "unbound blocks, unsupported roles, expired handles and viewers cannot prepare", ctx do
    assert {:error, :archive_binding_required} =
             ArchiveUploads.prepare(ctx.lease, :init, ctx.opts)

    bind(ctx)
    assert {:error, :invalid_object_role} = ArchiveUploads.prepare(ctx.lease, :manifest, ctx.opts)
    assert {:error, _} = ArchiveUploads.prepare(ctx.lease, :init, actor: %{role: :viewer})

    assert {:error, :upload_lease_lost} =
             ArchiveUploads.prepare(
               %{ctx.lease | descriptor_sha256: digest("substituted")},
               :init,
               ctx.opts
             )

    assert {:ok, :released} = RecordingBlocks.release_upload(ctx.lease, ctx.opts)

    assert {:ok, short} =
             RecordingBlocks.acquire_upload(ctx.block.id, Ecto.UUID.generate(), 2_000, ctx.opts)

    Process.sleep(2_100)
    assert {:error, :upload_lease_lost} = ArchiveUploads.prepare(short, :init, ctx.opts)
    assert [] = intents(ctx)
  end

  test "concurrent retries retain one intent and prevent deletion of its block", ctx do
    bind(ctx)
    parent = self()

    tasks =
      for _ <- 1..8 do
        Task.async(fn ->
          send(parent, :ready)
          receive do: (:go -> ArchiveUploads.prepare(ctx.lease, :media, ctx.opts))
        end)
      end

    for _ <- tasks, do: assert_receive(:ready, 5_000)
    Enum.each(tasks, &send(&1.pid, :go))

    ids =
      Enum.map(tasks, fn task ->
        assert {:ok, intent} = Task.await(task, 10_000)
        intent.id
      end)

    assert [id] = Enum.uniq(ids)
    assert [%{id: ^id}] = intents(ctx)

    assert {:error,
            %Postgrex.Error{
              postgres: %{
                code: :restrict_violation,
                pg_code: "23001",
                constraint: "camera_archive_upload_intents_recording_block_id_fkey"
              }
            }} =
             Repo.query("DELETE FROM platform.camera_recording_blocks WHERE id = $1", [
               Ecto.UUID.dump!(ctx.block.id)
             ])

    assert [%{id: ^id}] = intents(ctx)
    assert {:ok, %{id: block_id}} = Ash.get(RecordingBlock, ctx.block.id, ctx.opts)
    assert block_id == ctx.block.id
  end

  test "an ambient transaction is rejected before preparation writes", ctx do
    bind(ctx)

    assert {:ok, :checked} =
             Repo.transaction(fn ->
               assert {:error, :ambient_transaction} =
                        ArchiveUploads.prepare(ctx.lease, :init, ctx.opts)

               assert [] = intents(ctx)
               :checked
             end)

    assert [] = intents(ctx)
    assert {:ok, _} = ArchiveUploads.prepare(ctx.lease, :init, ctx.opts)
  end

  test "a conflicting retained intent is refused without replacing its evidence", ctx do
    bind(ctx)

    # The trusted persistence primitive can expose a caller bug. Preparation
    # must compare the retained content rather than bless any unique-key match.
    assert {:ok, conflicting} =
             ArchiveUploadIntent
             |> Ash.Changeset.for_create(:prepare, %{
               recording_block_id: ctx.block.id,
               archive_binding_id: ctx.binding.id,
               descriptor_sha256: ctx.block.descriptor_sha256,
               destination_sha256: ctx.binding.destination_sha256,
               object_role: :init,
               object_key: "recordings/v1/#{ctx.block.block_key}/init.mp4",
               byte_length: 1,
               object_sha256: digest("different")
             })
             |> Ash.create(ctx.opts)

    assert {:error, :archive_upload_intent_conflict} =
             ArchiveUploads.prepare(ctx.lease, :init, ctx.opts)

    assert {:error, :archive_upload_intent_conflict} =
             ArchiveUploads.prepare_dispatch(ctx.lease, :init, :put_object, 30_000, ctx.opts)

    assert [] = dispatches(ctx)

    assert [retained] = intents(ctx)
    assert persisted_identity(retained) == persisted_identity(conflicting)
  end

  test "qualification receipt retries and competing revisions serialize on the retained binding",
       ctx do
    first = withdrawal(1)
    results = race(fn _ -> ArchiveQualifications.submit(ctx.binding.id, first, ctx.opts) end)

    receipts =
      Enum.map(results, fn result ->
        assert {:ok, %{revision: 1, state: :withdrawn, report: nil, report_sha256: nil} = receipt} =
                 result

        receipt
      end)

    binding_id = ctx.binding.id
    assert [^binding_id] = receipts |> Enum.map(& &1.archive_binding_id) |> Enum.uniq()
    assert [_received_at] = receipts |> Enum.map(& &1.received_at) |> Enum.uniq()

    assert {:ok, %{archive_binding_id: ^binding_id, revision: 1} = received} =
             ArchiveQualifications.status(ctx.binding.id, ctx.opts)

    # Literal protocol bytes are independent of the production JSON encoder.
    expected_bytes = ~s(["archive-qualification-v1","#{binding_id}",1,"withdrawn",null])
    assert received.receipt_sha256 == digest(expected_bytes)

    results =
      race(fn index ->
        revision = index + 1
        {revision, ArchiveQualifications.submit(ctx.binding.id, withdrawal(revision), ctx.opts)}
      end)

    for {revision, result} <- results do
      case result do
        {:ok, receipt} ->
          assert receipt.archive_binding_id == binding_id and receipt.revision == revision

        {:error, reason} ->
          assert reason == :qualification_revision_stale
      end
    end

    assert {:ok, %{archive_binding_id: ^binding_id, revision: 9, state: :withdrawn}} =
             ArchiveQualifications.status(ctx.binding.id, ctx.opts)

    assert [%{archive_binding_id: ^binding_id}] =
             ArchiveQualificationReceipt
             |> Ash.Query.filter(archive_binding_id == ^ctx.binding.id)
             |> Ash.read!(ctx.opts)

    assert {:ok, %{capability_state: :unqualified}} =
             Ash.get(ArchiveBinding, ctx.binding.id, ctx.opts)
  end

  test "qualification receipt rejects invalid callers and input before writing", ctx do
    for opts <- [
          [],
          [actor: %{role: :viewer, id: "viewer"}],
          [actor: %{role: :system}],
          [actor: %{role: :system, id: " "}]
        ] do
      assert {:error, :invalid_qualification_submitter} =
               ArchiveQualifications.submit(ctx.binding.id, withdrawal(1), opts)

      assert {:error, :invalid_qualification_submitter} =
               ArchiveQualifications.status(ctx.binding.id, opts)
    end

    for id <- [nil, 1, "invalid", "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"] do
      assert {:error, :invalid_archive_binding_id} =
               ArchiveQualifications.submit(id, withdrawal(1), ctx.opts)

      assert {:error, :invalid_archive_binding_id} = ArchiveQualifications.status(id, ctx.opts)
    end

    for input <- [
          nil,
          Map.delete(withdrawal(1), "report"),
          Map.put(withdrawal(1), "unexpected", true),
          Map.put(withdrawal(1), "schema_version", 2),
          Map.put(withdrawal(1), "state", "applied"),
          Map.put(withdrawal(1), "report", %{}),
          Map.put(withdrawal(1), "revision", 0),
          Map.put(withdrawal(1), "revision", 1.0),
          Map.put(withdrawal(1), "revision", 9_223_372_036_854_775_808)
        ] do
      assert {:error, :invalid_qualification_submission} =
               ArchiveQualifications.submit(ctx.binding.id, input, ctx.opts)
    end

    missing_id = Ecto.UUID.generate()

    assert {:error, :archive_binding_not_found} =
             ArchiveQualifications.submit(missing_id, withdrawal(1), ctx.opts)

    assert {:error, :archive_binding_not_found} =
             ArchiveQualifications.status(missing_id, ctx.opts)

    assert {:ok, :checked} =
             Repo.transaction(fn ->
               assert {:error, :ambient_transaction} =
                        ArchiveQualifications.submit(ctx.binding.id, withdrawal(1), ctx.opts)

               :checked
             end)

    assert {:ok, nil} = ArchiveQualifications.status(ctx.binding.id, ctx.opts)
  end

  test "withdrawal preserves the binding reference and revision high-water", ctx do
    assert {:ok, receipt} = ArchiveQualifications.submit(ctx.binding.id, withdrawal(2), ctx.opts)

    assert {:error,
            %Postgrex.Error{
              postgres: %{
                code: :restrict_violation,
                constraint: "camera_archive_qualification_receipts_archive_binding_id_fkey"
              }
            }} =
             Repo.query("DELETE FROM platform.camera_archive_bindings WHERE id = $1", [
               Ecto.UUID.dump!(ctx.binding.id)
             ])

    assert {:error, :qualification_revision_stale} =
             ArchiveQualifications.submit(ctx.binding.id, withdrawal(1), ctx.opts)

    assert {:ok, retained} = ArchiveQualifications.status(ctx.binding.id, ctx.opts)

    assert retained.archive_binding_id == receipt.archive_binding_id and
             retained.receipt_sha256 == receipt.receipt_sha256

    assert retained.received_at == receipt.received_at and retained.revision == 2
  end

  defp withdrawal(revision),
    do: %{"schema_version" => 1, "revision" => revision, "state" => "withdrawn", "report" => nil}

  defp persisted_identity(intent) do
    Map.take(intent, [
      :id,
      :schema_version,
      :recording_block_id,
      :archive_binding_id,
      :descriptor_sha256,
      :destination_sha256,
      :object_role,
      :object_key,
      :byte_length,
      :object_sha256,
      :inserted_at
    ])
  end
end
