defmodule ServiceRadar.Test.CameraArchiveFixtures do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias ServiceRadar.Camera.ArchiveBinding
  alias ServiceRadar.Camera.ArchiveUploadDispatch
  alias ServiceRadar.Camera.ArchiveUploadIntent
  alias ServiceRadar.Camera.ArchiveUploads
  alias ServiceRadar.Camera.RecorderOwnership
  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadar.Camera.RecordingBlocks
  alias ServiceRadar.Repo
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures

  require Ash.Query

  @clock %{
    "clock_epoch" => "invented-upload-clock",
    "timebase" => 90_000,
    "dts_source" => "pts_no_reordering",
    "utc_mapping" => "unknown"
  }

  @installation %{deployment_ref: "79a7a564-aa29-40ca-8c2b-8cacb9664b6c", generation: 1}

  def archive_clock, do: @clock
  def archive_installation, do: @installation

  def setup_archive(tags) do
    recovery = Fixtures.recording_recovery_gate(tags.tmp_dir)
    control_owned? = Fixtures.preserve_recording_control(@installation.deployment_ref)
    ctx = Fixtures.context()
    {:ok, relay} = Fixtures.open(ctx)
    {:ok, relay} = Fixtures.activate(ctx, relay)
    owner = Fixtures.owner(ctx)

    {:ok, claim} =
      RecorderOwnership.acquire(
        owner,
        Ecto.UUID.generate(),
        relay.media_ingest_id,
        Ecto.UUID.generate(),
        30_000,
        ctx.opts
      )

    ctx
    |> Map.merge(%{
      owner: owner,
      claim: claim,
      relay: relay,
      control_owned?: control_owned?,
      recovery: recovery
    })
    |> archive_context(tags)
    |> maybe_acquire_upload(tags)
  end

  def archive_context(ctx, tags) do
    %{owner: owner, claim: claim} = ctx
    {:ok, block} = RecorderOwnership.reserve_block(owner, claim, @clock, ctx.opts)

    {description, media_bytes} =
      if tags[:archive_ranges], do: range_descriptor(block), else: {descriptor(block), "abc"}

    {:ok, block} = RecordingBlocks.freeze(owner, claim, block, description, ctx.opts)

    {:ok, binding} =
      ArchiveBinding.register(Fixtures.archive_destination(Ecto.UUID.generate()), ctx.opts)

    block_id = Ecto.UUID.dump!(block.id)
    binding_id = Ecto.UUID.dump!(binding.id)

    on_exit(fn ->
      Repo.query!(
        "DELETE FROM platform.camera_archive_manifest_authorities WHERE archive_binding_id = $1",
        [binding_id]
      )

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.camera_archive_manifest_authorities WHERE archive_binding_id = $1",
                 [binding_id]
               )

      Repo.query!(
        "DELETE FROM platform.camera_archive_media_authorities WHERE archive_binding_id = $1",
        [binding_id]
      )

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.camera_archive_media_authorities WHERE archive_binding_id = $1",
                 [binding_id]
               )

      Repo.query!(
        "DELETE FROM platform.camera_archive_init_authorities WHERE archive_binding_id = $1",
        [binding_id]
      )

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.camera_archive_init_authorities WHERE archive_binding_id = $1",
                 [binding_id]
               )

      Repo.query!(
        "DELETE FROM platform.camera_archive_qualification_receipts WHERE archive_binding_id = $1",
        [binding_id]
      )

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.camera_archive_qualification_receipts WHERE archive_binding_id = $1",
                 [binding_id]
               )

      Repo.query!(
        "UPDATE platform.camera_recording_blocks SET archive_manifest_dispatch_id = NULL, " <>
          "archive_manifest_verification_sha256 = NULL, archive_published_at = NULL WHERE id = $1",
        [block_id]
      )

      %{rows: manifest_dispatch_ids} =
        Repo.query!(
          "DELETE FROM platform.camera_archive_upload_dispatches WHERE archive_upload_intent_id IN " <>
            "(SELECT id FROM platform.camera_archive_upload_intents " <>
            "WHERE recording_block_id = $1 AND object_role = 'manifest') RETURNING id",
          [block_id]
        )

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.camera_archive_upload_dispatches WHERE id = ANY($1::uuid[])",
                 [List.flatten(manifest_dispatch_ids)]
               )

      Repo.query!(
        "DELETE FROM platform.camera_archive_upload_intents WHERE recording_block_id = $1 AND object_role = 'manifest'",
        [block_id]
      )

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.camera_archive_upload_intents " <>
                   "WHERE recording_block_id = $1 AND object_role = 'manifest'",
                 [block_id]
               )

      %{rows: dispatch_ids} =
        Repo.query!(
          "DELETE FROM platform.camera_archive_upload_dispatches WHERE archive_upload_intent_id IN " <>
            "(SELECT id FROM platform.camera_archive_upload_intents WHERE recording_block_id = $1) RETURNING id",
          [block_id]
        )

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.camera_archive_upload_dispatches WHERE id = ANY($1::uuid[])",
                 [List.flatten(dispatch_ids)]
               )

      Repo.query!(
        "DELETE FROM platform.camera_archive_upload_intents WHERE recording_block_id = $1",
        [block_id]
      )

      Repo.query!("DELETE FROM platform.camera_recording_blocks WHERE id = $1", [block_id])
      Repo.query!("DELETE FROM platform.camera_archive_bindings WHERE id = $1", [binding_id])

      assert %{rows: [[0, 0, 0]]} =
               Repo.query!(
                 "SELECT (SELECT count(*) FROM platform.camera_archive_upload_intents WHERE recording_block_id = $1), " <>
                   "(SELECT count(*) FROM platform.camera_recording_blocks WHERE id = $1), " <>
                   "(SELECT count(*) FROM platform.camera_archive_bindings WHERE id = $2)",
                 [block_id, binding_id]
               )
    end)

    ctx
    |> Map.delete(:lease)
    |> Map.merge(%{block: block, binding: binding, media_bytes: media_bytes})
  end

  def acquire_upload(ctx) do
    {:ok, lease} =
      RecordingBlocks.acquire_upload(ctx.block.id, Ecto.UUID.generate(), 30_000, ctx.opts)

    Map.put(ctx, :lease, lease)
  end

  defp maybe_acquire_upload(ctx, %{defer_upload_lease: true}), do: ctx
  defp maybe_acquire_upload(ctx, _tags), do: acquire_upload(ctx)

  def bind(ctx) do
    assert {:ok, _} =
             RecordingBlocks.bind_archive(
               ctx.lease,
               ctx.binding.id,
               ctx.binding.destination_sha256,
               ctx.opts
             )
  end

  def intents(ctx) do
    ArchiveUploadIntent
    |> Ash.Query.filter(recording_block_id == ^ctx.block.id)
    |> Ash.read!(ctx.opts)
  end

  def stop_document(revision \\ "1"),
    do: %{"contract_version" => 1, "revision" => revision, "admission" => "stopped"}

  def dispatch(ctx, ttl \\ 30_000),
    do: ArchiveUploads.prepare_dispatch(ctx.lease, :media, :put_object, ttl, ctx.opts)

  def dispatches(ctx) do
    ids = Enum.map(intents(ctx), & &1.id)

    ArchiveUploadDispatch
    |> Ash.Query.filter(archive_upload_intent_id in ^ids)
    |> Ash.read!(ctx.opts)
  end

  def dispatch_identity(dispatch) do
    Map.take(dispatch, [
      :id,
      :archive_upload_intent_id,
      :upload_epoch,
      :upload_token_sha256,
      :dispatcher_actor_id,
      :operation,
      :request_sha256,
      :prepared_at,
      :deadline_at
    ])
  end

  def close_recovery_during_query(ctx, query?, operation) do
    parent = self()
    handler = {__MODULE__, make_ref()}
    event = Repo.config() |> Keyword.fetch!(:telemetry_prefix) |> Kernel.++([:query])
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _event, _measurements, metadata, _config ->
          if self() == parent and query?.(metadata.query) and File.rm(ctx.recovery.path) == :ok do
            send(parent, {:recovery_closed_during_query, handler})
          end
        end,
        nil
      )

    result = operation.()
    assert_received {:recovery_closed_during_query, ^handler}
    :ok = :telemetry.detach(handler)
    result
  end

  def database_client(tag, fun) do
    parent = self()

    task =
      Task.async(fn ->
        Repo.checkout(
          fn ->
            %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
            send(parent, {tag, pid})
            fun.()
          end,
          timeout: 30_000
        )
      end)

    on_exit(fn -> Process.exit(task.pid, :kill) end)
    task
  end

  def blocked_by?(pid, blocker, attempts \\ 500) do
    case Repo.query!("SELECT $2 = ANY(pg_blocking_pids($1))", [pid, blocker]).rows do
      [[true]] ->
        true

      _ when attempts > 0 ->
        Process.sleep(10)
        blocked_by?(pid, blocker, attempts - 1)

      _ ->
        false
    end
  end

  def race(fun) do
    parent = self()

    tasks =
      for index <- 1..8 do
        Task.async(fn ->
          send(parent, :ready)

          receive do
            :go -> if is_function(fun, 1), do: fun.(index), else: fun.()
          end
        end)
      end

    for _ <- tasks, do: assert_receive(:ready, 5_000)
    Enum.each(tasks, &send(&1.pid, :go))
    Enum.map(tasks, &Task.await(&1, 10_000))
  end

  # Invented bytes describe this authority test; existing media keepers own decoding.
  defp range_descriptor(block) do
    parts = ["ab", :binary.copy("c", 4_194_304), :binary.copy("d", 4_194_305)]
    bytes = IO.iodata_to_binary(parts)
    original = descriptor(block)
    [template] = original["fragments"]

    {fragments, _size} =
      parts
      |> Enum.with_index()
      |> Enum.map_reduce(0, fn {part, index}, offset ->
        fragment = %{
          template
          | "sequence" => index,
            "offset" => offset,
            "length" => byte_size(part),
            "start_ns" => index * 1_000_000_000,
            "sha256" => digest(part)
        }

        {fragment, offset + byte_size(part)}
      end)

    {%{
       original
       | "media" => %{"length" => byte_size(bytes), "sha256" => digest(bytes)},
         "fragments" => fragments
     }, bytes}
  end

  def descriptor(block) do
    %{
      "version" => 1,
      "identity" => RecordingBlock.identity(block),
      "format" => %{"codec" => "avc1.42c00a", "timescale" => 90_000},
      "init" => %{"length" => 1, "sha256" => digest("i")},
      "media" => %{"length" => 3, "sha256" => digest("abc")},
      "fragments" => [
        %{
          "sequence" => 0,
          "offset" => 0,
          "length" => 3,
          "start_ns" => 0,
          "duration_ns" => 1_000_000_000,
          "sha256" => digest("abc"),
          "tail_duration_source" => nil,
          "motion" => "unknown"
        }
      ]
    }
  end

  def digest(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
end
