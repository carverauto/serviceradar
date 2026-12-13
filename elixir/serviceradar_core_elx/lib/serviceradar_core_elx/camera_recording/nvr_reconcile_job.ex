defmodule ServiceRadarCoreElx.CameraRecording.NVRReconcileJob do
  @moduledoc """
  Periodic Oban worker (`maintenance` queue, every 5 minutes) that finishes the
  recording blocks a recorder reserved but never cataloged.

  A block is left behind when its recorder loses the relay or the ingest lease
  before registering the block, when the NVR refuses a stream part way, or when
  either process stops. Nothing else revisits it, so it would hide its footage,
  count against the volume budget and never be evicted.

  The cron trigger fans out one unique job per configured NVR member. A pass takes
  the member's oldest unresolved reservations, asks the NVR what it holds, and for
  each block:

  - `sealed`: reads the descriptor, registers the block with
    `ServiceRadar.Camera.RecordingBlocks.freeze_historical/3` under the camera's
    recording policy and enqueues its archive job. A block whose seal does not
    verify is recorded as unrecoverable and stays on the volume;
  - `incomplete` or `unresolved`: asks the NVR to finish the block, which seals it
    at its last committed fragment or removes it when it committed none, then
    continues as `sealed` or `absent`. A journal that cannot be verified is
    recorded as unrecoverable and stays on the volume;
  - `absent` or `reclaimed`: marks the reservation absent. It records no gap: the
    recorder recorded the interval it lost, and this job cannot know it.

  Reservations younger than 10 minutes are left alone, because a block and
  its live registration can take that long. Core also refuses a block whose writer
  has not retired, and the NVR refuses one it is still writing.
  """

  # ServiceRadar runs OSS Oban (Oban.Engines.Basic), not Oban Pro.
  # credo:disable-for-next-line Jump.CredoChecks.UseObanProWorker
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:member],
      states: [:available, :scheduled, :retryable, :executing]
    ]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.CameraRecordingPolicy
  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadar.Camera.RecordingBlocks
  alias ServiceRadarCoreElx.CameraRecording.ArchiveBlockJob
  alias ServiceRadarCoreElx.CameraRecording.NVRMemberPass

  require Logger

  @system_actor SystemActor.system(:camera_nvr_reconcile)
  @max_blocks_per_pass 100
  @lookup_batch_size 50
  # A block lasts at most 270 s and its request at most 300 s.
  @min_age_seconds 600
  @telemetry_event [:serviceradar, :camera_recording, :reconcile, :pass]
  @outcomes [:adopted, :absent, :unrecoverable, :deferred]

  @type member_summary :: %{
          member: String.t(),
          storage_id: String.t(),
          status: :ok | :skipped,
          skipped_reason: atom() | nil,
          adopted: non_neg_integer(),
          absent: non_neg_integer(),
          unrecoverable: non_neg_integer(),
          deferred: non_neg_integer()
        }

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"member" => member}}) when is_binary(member) do
    with {:ok, _summary} <- run_member(member), do: :ok
  end

  def perform(%Oban.Job{}) do
    with {:ok, _jobs} <- enqueue_all(), do: :ok
  end

  @doc "Enqueues one unique reconcile job per configured NVR member."
  @spec enqueue_all(keyword()) :: {:ok, [Oban.Job.t()]} | {:error, term()}
  def enqueue_all(opts \\ []) when is_list(opts), do: NVRMemberPass.enqueue_all(__MODULE__, opts)

  @doc """
  Runs one pass for a configured member.

  Tests replace the calls that leave this module: `:recovery_gate_fn`,
  `:status_fn`, `:lookup_fn`, `:recover_fn`, `:descriptor_fn`, `:reservations_fn`,
  `:policy_fn`, `:freeze_fn`, `:absent_fn`, `:unrecoverable_fn`, `:archive_fn` and
  `:now_fn`.
  """
  @spec run_member(String.t(), keyword()) :: {:ok, member_summary()} | {:error, term()}
  def run_member(member, opts \\ []) when is_binary(member) and is_list(opts) do
    with {:ok, target} <- NVRMemberPass.resolve_target(member, opts), do: run_target(target, opts)
  end

  @doc "Runs one pass for an already resolved member; takes the options of `run_member/2`."
  @spec run_target(map(), keyword()) :: {:ok, member_summary()} | {:error, term()}
  def run_target(%{member: member, storage_id: storage_id} = target, opts \\ []) do
    summary =
      Map.merge(
        %{member: member, storage_id: storage_id, status: :ok, skipped_reason: nil},
        Map.new(@outcomes, &{&1, 0})
      )

    with {:ok, status} <- NVRMemberPass.ready_status(target, opts),
         {:ok, blocks} <- settled_reservations(storage_id, opts) do
      pass = %{target: target, recovery_generation: status.recovery.generation, opts: opts}

      summary =
        blocks
        |> Enum.chunk_every(@lookup_batch_size)
        |> Enum.reduce(summary, &reconcile_batch(&1, pass, &2))

      {:ok, emit_telemetry(summary)}
    else
      {:skip, reason} -> {:ok, emit_telemetry(%{summary | status: :skipped, skipped_reason: reason})}
      {:error, _reason} = error -> error
    end
  end

  defp settled_reservations(storage_id, opts) do
    reservations_fn = Keyword.get(opts, :reservations_fn, &list_reservations/1)
    cutoff = DateTime.shift(Keyword.get(opts, :now_fn, &DateTime.utc_now/0).(), second: -@min_age_seconds)

    with {:ok, blocks} <- reservations_fn.(storage_id) do
      {:ok, Enum.filter(blocks, &DateTime.before?(&1.inserted_at, cutoff))}
    end
  end

  defp list_reservations(storage_id) do
    RecordingBlocks.list_unresolved_reservations(%{storage_id: storage_id, limit: @max_blocks_per_pass},
      actor: @system_actor
    )
  end

  defp reconcile_batch(blocks, pass, summary) do
    case NVRMemberPass.lookup_blocks(pass.target, Enum.map(blocks, & &1.block_key), pass.opts) do
      {:ok, states} ->
        Enum.reduce(blocks, summary, fn block, summary ->
          count(summary, resolve(block, Map.get(states, block.block_key), pass))
        end)

      {:error, reason} ->
        Logger.warning("NVR reconcile lookup failed for #{pass.target.member}: #{inspect(reason, limit: 8)}")
        Map.update!(summary, :deferred, &(&1 + length(blocks)))
    end
  end

  defp resolve(block, state, pass) do
    with {:error, reason} <- resolve_state(block, state, pass) do
      Logger.warning(
        "NVR reconcile deferred block #{block.block_key} on #{pass.target.member}: #{inspect(reason, limit: 8)}"
      )

      :deferred
    end
  end

  defp resolve_state(_block, %{writing: true}, _pass), do: :deferred
  defp resolve_state(block, %{state: :sealed}, pass), do: adopt(block, pass)
  defp resolve_state(block, %{state: state}, pass) when state in [:absent, :reclaimed], do: mark_absent(block, pass)
  defp resolve_state(block, %{state: state}, pass) when state in [:incomplete, :unresolved], do: finish(block, pass)

  defp finish(block, pass) do
    recover_fn = Keyword.get(pass.opts, :recover_fn, &ServiceRadarNVRClient.recover_block/3)

    case recover_fn.(pass.target.client_config, block.block_key, header(block, pass)) do
      {:ok, :sealed} -> adopt(block, pass)
      {:ok, :discarded} -> mark_absent(block, pass)
      {:error, {:recover_status, 409, %{"error" => "block_active"}}} -> :deferred
      {:error, {:recover_status, 409, %{"error" => "block_unrecoverable"}}} -> mark_unrecoverable(block, pass)
      {:error, _reason} = error -> error
    end
  end

  defp header(block, pass) do
    %{
      "version" => 1,
      "storage_id" => pass.target.storage_id,
      "recovery_generation" => pass.recovery_generation,
      "identity" => Map.delete(RecordingBlock.identity(block), "clock"),
      "clock_epoch" => block.clock["clock_epoch"]
    }
  end

  defp adopt(block, pass) do
    descriptor_fn = Keyword.get(pass.opts, :descriptor_fn, &ServiceRadarNVRClient.block_descriptor/2)
    policy_fn = Keyword.get(pass.opts, :policy_fn, &recording_policy/1)
    freeze_fn = Keyword.get(pass.opts, :freeze_fn, &RecordingBlocks.freeze_historical/4)
    archive_fn = Keyword.get(pass.opts, :archive_fn, &ArchiveBlockJob.enqueue_for_entry/1)

    with {:ok, descriptor} <- descriptor_fn.(pass.target.client_config, block.block_key),
         {:ok, policy} <- policy_fn.(block),
         {:ok, entry} <- freeze_fn.(block, descriptor, policy_attrs(policy), actor: @system_actor) do
      _ = archive_fn.(entry)
      :adopted
    else
      {:error, {:descriptor_status, 409, %{"error" => "block_not_sealed"}}} -> mark_unrecoverable(block, pass)
      error -> writer_retirement(error)
    end
  end

  defp recording_policy(block) do
    CameraRecordingPolicy.get_by_camera_profile(block.camera_source_id, block.stream_profile_id,
      actor: @system_actor,
      not_found_error?: false
    )
  end

  defp policy_attrs(%{id: id, storage: storage}), do: %{policy_id: id, policy_storage: storage}
  defp policy_attrs(nil), do: %{policy_storage: :local_only}

  defp mark_absent(block, pass) do
    absent_fn = Keyword.get(pass.opts, :absent_fn, &RecordingBlocks.resolve_reservation_absent/3)

    case absent_fn.(block, %{record_gap?: false}, actor: @system_actor) do
      {:ok, _resolution} -> :absent
      error -> writer_retirement(error)
    end
  end

  defp mark_unrecoverable(block, pass) do
    unrecoverable_fn = Keyword.get(pass.opts, :unrecoverable_fn, &RecordingBlocks.resolve_reservation_unrecoverable/3)

    case unrecoverable_fn.(block, %{detail_class: "nvr_recovery_refused"}, actor: @system_actor) do
      {:ok, _resolution} -> :unrecoverable
      error -> writer_retirement(error)
    end
  end

  # Expected while the block's recorder still holds its claim; not worth a warning.
  defp writer_retirement({:error, :writer_not_retired}), do: :deferred
  defp writer_retirement({:error, _reason} = error), do: error

  defp count(summary, outcome) when outcome in @outcomes, do: Map.update!(summary, outcome, &(&1 + 1))

  defp emit_telemetry(summary) do
    :telemetry.execute(
      @telemetry_event,
      Map.take(summary, @outcomes),
      Map.take(summary, [:member, :storage_id, :status, :skipped_reason])
    )

    summary
  end
end
