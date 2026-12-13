defmodule ServiceRadarCoreElx.CameraRecording.NVRMemberPass do
  @moduledoc """
  What every periodic per-member NVR job shares: one unique Oban job per
  configured member, and the checks that must hold before a pass changes
  anything on that member.

  A pass runs only while Core's recovery gate is open and the member reports the
  configured storage UUID, an open gate in the same recovery generation and a
  complete block ledger. Otherwise it is skipped, and the next cron tick tries
  again.
  """

  alias ServiceRadarCoreElx.CameraRecording.NVRTargetConfig
  alias ServiceRadarRecordingControl.RecoveryGate

  require Logger

  @lookup_batch_size 50

  @doc """
  Inserts one `%{"member" => member}` job of `worker` per configured member.

  Returns `{:ok, []}` when this deployment has no NVR client configured.
  """
  @spec enqueue_all(module(), keyword()) :: {:ok, [Oban.Job.t()]} | {:error, term()}
  def enqueue_all(worker, opts) do
    insert_fn = Keyword.get(opts, :insert_fn, &Oban.insert/1)

    case list_targets(opts) do
      {:ok, targets} -> enqueue_targets(targets, worker, insert_fn)
      {:error, :nvr_client_not_configured} -> {:ok, []}
      {:error, _reason} = error -> error
    end
  end

  defp enqueue_targets(targets, worker, insert_fn) do
    targets
    |> Enum.reduce_while({:ok, []}, fn %{member: member}, {:ok, acc} ->
      case insert_fn.(worker.new(%{"member" => member})) do
        {:ok, job} -> {:cont, {:ok, [job | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, jobs} -> {:ok, Enum.reverse(jobs)}
      {:error, _reason} = error -> error
    end
  end

  defp list_targets(opts) do
    case Keyword.fetch(opts, :targets) do
      {:ok, targets} when is_list(targets) -> {:ok, targets}
      :error -> NVRTargetConfig.list_all(Keyword.get(opts, :target_opts, []))
    end
  end

  @spec resolve_target(String.t(), keyword()) :: {:ok, NVRTargetConfig.resolved_target()} | {:error, atom()}
  def resolve_target(member, opts), do: NVRTargetConfig.resolve(member, Keyword.get(opts, :target_opts, []))

  @doc """
  The member's status when a pass may run, or `{:skip, reason}`.

  Tests replace `:recovery_gate_fn` and `:status_fn`.
  """
  @spec ready_status(NVRTargetConfig.resolved_target(), keyword()) :: {:ok, map()} | {:skip, atom()}
  def ready_status(%{client_config: client_config, storage_id: storage_id}, opts) do
    with {:ok, gate_generation} <- check_recovery_gate(opts) do
      status_fn = Keyword.get(opts, :status_fn, &ServiceRadarNVRClient.status/1)

      case status_fn.(client_config) do
        {:ok, status} -> validate_status(status, storage_id, gate_generation)
        {:error, _reason} -> {:skip, :status_unavailable}
      end
    end
  end

  defp check_recovery_gate(opts) do
    gate_fn = Keyword.get(opts, :recovery_gate_fn, &default_recovery_gate_check/0)

    case gate_fn.() do
      :ok -> {:ok, nil}
      {:ok, generation} -> {:ok, generation}
      {:error, reason} -> {:skip, reason}
    end
  end

  defp default_recovery_gate_check do
    gate = Application.get_env(:serviceradar_core, :nvr_recovery_gate)

    case RecoveryGate.check(gate) do
      :ok -> {:ok, gate.generation}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_status(status, expected_storage_id, gate_generation) do
    cond do
      status.storage_id != expected_storage_id ->
        Logger.warning(
          "NVR member pass skipped: status storage_id #{inspect(status.storage_id)} did not match configured #{expected_storage_id}"
        )

        {:skip, :storage_id_mismatch}

      status.recovery.state != :ready or not is_binary(status.recovery.generation) ->
        {:skip, :member_recovery_closed}

      is_binary(gate_generation) and status.recovery.generation != gate_generation ->
        {:skip, :recovery_generation_mismatch}

      status.inventory != :ready or not is_map(status.capacity) ->
        {:skip, :inventory_not_ready}

      true ->
        {:ok, status}
    end
  end

  @doc "Splits blocks into the batches `lookup_blocks/3` is called with."
  @spec lookup_batches([block]) :: [[block]] when block: term()
  def lookup_batches(blocks), do: Enum.chunk_every(blocks, @lookup_batch_size)

  @doc "Local block states by block ID, refused when another volume answers. Tests replace `:lookup_fn`."
  @spec lookup_blocks(NVRTargetConfig.resolved_target(), [String.t()], keyword()) ::
          {:ok, %{String.t() => map()}} | {:error, term()}
  def lookup_blocks(%{client_config: client_config, storage_id: storage_id}, block_ids, opts) do
    lookup_fn = Keyword.get(opts, :lookup_fn, &ServiceRadarNVRClient.lookup_blocks/2)

    case lookup_fn.(client_config, block_ids) do
      {:ok, %{storage_id: ^storage_id, blocks: blocks}} when is_list(blocks) ->
        {:ok, Map.new(blocks, &{&1.block_id, &1})}

      {:ok, _mismatched} ->
        {:error, :storage_id_mismatch}

      {:error, _reason} = error ->
        error
    end
  end
end
