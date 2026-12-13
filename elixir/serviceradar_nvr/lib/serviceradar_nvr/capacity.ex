defmodule ServiceRadarNVR.Capacity do
  @moduledoc """
  Serializes volume reservations; retained bytes remain charged after worker exit.

  Admission reads an incremental block ledger instead of scanning the volume on
  every call. The ledger holds each block directory's charged bytes and missing
  publication allowances. It is built once per storage lifetime by a paged scan
  of 1,024 directories per step: a volume that fits in one step is ready at once,
  a larger one answers `:nvr_inventory_rebuilding` until the scan finishes, while
  reads keep working. Every change that passes through this process updates it:
  the block an admitted writer holds is re-measured on each measurement, when it
  rotates and when its writer exits, a block is re-measured after a
  publication record, archive receipt or recovery touches it, and a block is
  removed immediately when reclaimed via `reclaim_block/2`. A block that cannot
  be measured drops the ledger, so the next call rebuilds it and reports why.

  A bounded audit re-measures 64 settled blocks per second, rotating through the
  ledger, and on each full rotation compares the volume root with it. Any
  difference closes admission with `:nvr_inventory_mismatch` until the service
  restarts. The audit never repairs or deletes.

  One recovery runs at a time, in a supervised task with a 25-second deadline, so
  admitted writers keep being served while it verifies and seals its block or
  removes an empty one. This process holds the block until the task ends and then
  re-measures it.

  The block cap is the install bound `SERVICERADAR_NVR_MAX_BLOCKS`. At the cap
  admission refuses with `:nvr_inventory_limit`; reads, archive, reclaim and
  receipts keep working, and admission never deletes blocks to make room.
  """
  use GenServer

  alias ServiceRadarNVR.Blocks
  alias ServiceRadarNVR.Config
  alias ServiceRadarNVR.Disk
  alias ServiceRadarNVR.DispositionJournal
  alias ServiceRadarNVR.Publication
  alias ServiceRadarRecording.Spool
  alias ServiceRadarRecording.Storage
  alias ServiceRadarRecordingControl.RecoveryGate

  # Fixed: the archive uploads each block object in a single PUT of at most 16 MiB.
  @block_bytes %{max_block_bytes: 16_777_216, max_fragment_bytes: 4_194_304}
  @probe_interval_ms 1000
  @publication_timeout 30_000
  @recovery_timeout 25_000
  @rebuild_page 1024
  @audit_interval_ms 1000
  @audit_batch 64

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  @doc "Reserve a recording slot for the block `block_id` the caller is about to write."
  def reserve(block_id), do: GenServer.call(__MODULE__, {:reserve, block_id})

  @doc "Settle the caller's sealed block and move its reservation to `next_block_id`."
  def next_block(token, next_block_id), do: GenServer.call(__MODULE__, {:next_block, token, next_block_id})

  def check(token), do: GenServer.call(__MODULE__, {:check, token})
  def status, do: GenServer.call(__MODULE__, :status)
  def delivery_config, do: GenServer.call(__MODULE__, :delivery_config)
  def recovery_storage, do: GenServer.call(__MODULE__, :recovery_storage)
  def recovery_ready, do: GenServer.call(__MODULE__, :recovery_ready)

  @doc "Up to `limit` ledger block IDs strictly after `after_id` (nil from the start), ascending."
  def ledger_page(after_id, limit), do: GenServer.call(__MODULE__, {:ledger_page, after_id, limit})

  @doc "Block IDs that an admitted writer currently holds."
  def active_blocks, do: GenServer.call(__MODULE__, :active_blocks)

  @doc "Subset of `block_ids` that have a committed tombstone in the disposition journal."
  def tombstoned_blocks(block_ids), do: GenServer.call(__MODULE__, {:tombstoned_blocks, block_ids})

  @doc "Tombstone, unlink and remove from the ledger one verified sealed block."
  def reclaim_block(block_id, request), do: GenServer.call(__MODULE__, {:reclaim_block, block_id, request}, 25_000)

  def prepare_publication(block_id, reference),
    do: GenServer.call(__MODULE__, {:publication, block_id, :intent, reference}, @publication_timeout + 5_000)

  def acknowledge_publication(block_id, bytes),
    do: GenServer.call(__MODULE__, {:publication, block_id, :acknowledgement, bytes}, @publication_timeout + 5_000)

  # Shares the one publication slot, so the receipt spends its block's receipt
  # allowance under the same write guard as the publication records.
  def record_archive_receipt(block_id, bytes),
    do: GenServer.call(__MODULE__, {:publication, block_id, :archive_receipt, bytes}, @publication_timeout + 5_000)

  def recover_block(block_id, expected_identity),
    do: GenServer.call(__MODULE__, {:recover_block, block_id, expected_identity}, @recovery_timeout + 5_000)

  @doc """
  Finish one interrupted block: `{:ok, :sealed}` after repairing and sealing it, or
  `{:ok, :discarded}` after removing a block whose verified journal commits no media.
  """
  def finish_block(block_id, expected_identity),
    do: GenServer.call(__MODULE__, {:finish_block, block_id, expected_identity}, @recovery_timeout + 5_000)

  @impl true
  def init(config) do
    # Writers rotate at the configured fragment count. Reads, recovery and
    # publication accept the configured ceiling instead, so lowering the setting
    # never strands a block written before the change.
    limits = Map.put(@block_bytes, :max_fragments, config.max_block_fragments)
    {:ok, bytes} = Spool.reservation_bytes(limits)
    Process.send_after(self(), :audit, @audit_interval_ms)

    {:ok,
     %{
       config: config,
       limits: limits,
       read_limits: Map.put(@block_bytes, :max_fragments, Config.block_fragments_ceiling()),
       storage: nil,
       tombstones: nil,
       reservations: %{},
       active: %{},
       ledger: nil,
       rebuild: nil,
       inventory: :ok,
       audit_after: nil,
       block_bytes: bytes,
       publication_floor: 0,
       publication: nil,
       recovery: nil,
       probe: nil
     }}
  end

  @impl true
  def handle_call({:reserve, block_id}, {owner, _}, state) do
    with :ok <- valid_block_id(block_id),
         {:ok, storage, state} <- storage_state(state),
         :ok <- not_tombstoned(state, block_id),
         :ok <- not_recovering(state, block_id),
         {:ok, usage, state} <- measure(storage, state),
         :ok <- consistent(state),
         :ok <- admission(usage) do
      token = Process.monitor(owner)

      {:reply, {:ok, token, storage, state.limits},
       %{
         state
         | reservations: Map.put(state.reservations, token, owner),
           active: Map.put(state.active, token, block_id),
           publication_floor: usage.publication_reserved_bytes + usage.publication_block_bytes,
           probe: nil
       }}
    else
      {:error, _} = error -> {:reply, error, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:check, token}, {owner, _}, state) do
    if Map.get(state.reservations, token) == owner do
      {result, state} = pressure(state)
      {:reply, result, state}
    else
      {:reply, {:error, :nvr_reservation_lost}, state}
    end
  end

  def handle_call({:next_block, token, next_block_id}, {owner, _}, state) do
    # Replace this worker's reservation atomically; the sealed block and its
    # missing publication records stay charged at their measured size.
    with true <- Map.get(state.reservations, token) == owner || {:error, :nvr_reservation_lost},
         :ok <- valid_block_id(next_block_id),
         {:ok, storage, state} <- storage_state(state),
         :ok <- not_tombstoned(state, next_block_id),
         :ok <- not_recovering(state, next_block_id),
         {:ok, usage, state} <- measure(storage, state),
         :ok <- consistent(state),
         :ok <-
           admission(%{
             usage
             | reservations: usage.reservations - 1,
               reserved_bytes: usage.reserved_bytes - state.block_bytes,
               publication_reserved_bytes: usage.publication_reserved_bytes - usage.publication_block_bytes
           }) do
      active = Map.put(state.active, token, next_block_id)
      {:reply, :ok, %{state | active: active, publication_floor: usage.publication_reserved_bytes, probe: nil}}
    else
      {:error, _} = error -> {:reply, error, %{state | probe: nil}}
      {:error, reason, state} -> {:reply, {:error, reason}, %{state | probe: nil}}
    end
  end

  def handle_call(:delivery_config, _from, state) do
    result =
      with :ok <- RecoveryGate.check(state.config.recovery_gate) do
        if state.config.delivery, do: {:ok, state.config.delivery}, else: {:error, :nvr_delivery_not_configured}
      end

    {:reply, result, state}
  end

  def handle_call(:recovery_ready, _from, state) do
    {:reply, RecoveryGate.check(state.config.recovery_gate), state}
  end

  def handle_call(:status, _from, state) do
    with {:ok, storage, state} <- storage_state(state),
         {:ok, usage, state} <- measure(storage, state) do
      {:reply, {:ok, usage}, state}
    else
      {:error, _} = error -> {:reply, error, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:ledger_page, after_id, limit}, _from, state) do
    with {:ok, storage, state} <- storage_state(state),
         {:ok, state} <- ensure_ledger(state),
         {:ok, state} <- remeasure_active(state),
         :ok <- Storage.verify(storage),
         :ok <- RecoveryGate.check(state.config.recovery_gate) do
      {:reply, {:ok, page(state.ledger.entries, after_id, limit)}, state}
    else
      {:error, _} = error -> {:reply, error, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:active_blocks, _from, state), do: {:reply, MapSet.new(Map.values(state.active)), state}

  def handle_call({:tombstoned_blocks, block_ids}, _from, state) do
    tombstones = state.tombstones || %{}

    found =
      Enum.reduce(block_ids, MapSet.new(), fn id, acc ->
        if Map.has_key?(tombstones, id), do: MapSet.put(acc, id), else: acc
      end)

    {:reply, found, state}
  end

  def handle_call({:reclaim_block, block_id, request}, _from, state) do
    with :ok <- valid_block_id(block_id),
         {:ok, storage, state} <- storage_state(state),
         {:ok, state} <- ensure_ledger(state) do
      do_reclaim(storage, block_id, request, state)
    else
      {:error, _} = error -> {:reply, error, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:recovery_storage, _from, state) do
    case storage_state(state) do
      {:ok, storage, state} -> {:reply, {:ok, storage, state.read_limits}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({kind, block_id, identity}, from, state) when kind in [:recover_block, :finish_block],
    do: start_recovery(kind, block_id, identity, from, state)

  def handle_call({:publication, _block_id, _kind, _payload}, _from, %{publication: publication} = state)
      when not is_nil(publication) do
    {:reply, {:error, :nvr_publication_capacity}, state}
  end

  def handle_call({:publication, block_id, kind, payload}, from, state) do
    with {:ok, storage, state} <- storage_state(state),
         :ok <- valid_block_id(block_id),
         :ok <- not_recovering(state, block_id),
         {:ok, publication} <- start_publication(storage, block_id, kind, payload, state.read_limits, from) do
      {:noreply, %{state | publication: publication}}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:publication_write, kind, additional}, {owner, _}, %{publication: %{pid: owner} = publication} = state) do
    with {:ok, usage, state} <- measure(state.storage, state),
         :ok <- publication_capacity(usage, kind, additional) do
      # Write guards keep the missing record's allowance and the complete
      # pending write until the task exits and its block is re-measured.
      floor = usage.publication_reserved_bytes + additional
      publication = %{publication | reserved_bytes: additional}
      {:reply, :ok, %{state | publication: publication, publication_floor: floor, probe: nil}}
    else
      {:error, _} = error -> {:reply, error, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:publication_write, _kind, _additional}, _from, state) do
    {:reply, {:error, :nvr_publication_unavailable}, state}
  end

  @impl true
  def handle_info({:publication_result, token, result}, %{publication: %{token: token} = publication} = state) do
    {:noreply, %{state | publication: %{publication | result: result}}}
  end

  def handle_info(
        {:DOWN, monitor, :process, pid, reason},
        %{publication: %{monitor: monitor, pid: pid} = publication} = state
      ) do
    result =
      case reason do
        :normal -> publication.result
        {:shutdown, :nvr_publication_timeout} -> {:error, :nvr_publication_timeout}
        _ -> {:error, :nvr_publication_unavailable}
      end

    # A failed/partial write remains on disk. Re-measure its block only after
    # the writer is dead; a failed measure keeps the previous conservative floor.
    state = settle(%{state | publication: nil, probe: nil}, publication.block_id)

    state =
      case measure(state.storage, state) do
        {:ok, usage, state} -> %{state | publication_floor: usage.publication_reserved_bytes}
        {:error, _} -> state
        {:error, _reason, state} -> state
      end

    GenServer.reply(publication.from, result)
    {:noreply, state}
  end

  def handle_info({ref, result}, %{recovery: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    finish_recovery(state, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{recovery: %{ref: ref}} = state),
    do: finish_recovery(state, {:error, :nvr_recovery_unavailable})

  def handle_info({:DOWN, token, :process, owner, _}, state) do
    if Map.get(state.reservations, token) == owner do
      {block_id, active} = Map.pop(state.active, token)
      state = %{state | reservations: Map.delete(state.reservations, token), active: active, probe: nil}
      # The worker's last block is settled at the size it left on disk.
      {:noreply, settle(state, block_id)}
    else
      {:noreply, %{state | probe: nil}}
    end
  end

  def handle_info(:rebuild_page, %{rebuild: %{}} = state), do: {:noreply, rebuild_step(state)}
  def handle_info(:rebuild_page, state), do: {:noreply, state}

  def handle_info(:audit, state) do
    Process.send_after(self(), :audit, @audit_interval_ms)
    {:noreply, audit(state)}
  end

  defp start_publication(storage, block_id, kind, payload, limits, from) do
    owner = self()
    token = make_ref()

    case Task.Supervisor.start_child(ServiceRadarNVR.PublicationTasks, fn ->
           receive do
             {:publication_start, ^token} -> publish(owner, token, storage, block_id, kind, payload, limits)
           end
         end) do
      {:ok, pid} ->
        monitor = Process.monitor(pid)
        send(pid, {:publication_start, token})

        {:ok,
         %{
           pid: pid,
           monitor: monitor,
           token: token,
           from: from,
           block_id: block_id,
           reserved_bytes: 0,
           result: {:error, :nvr_publication_unavailable}
         }}

      {:error, :max_children} ->
        {:error, :nvr_publication_capacity}

      {:error, _} ->
        {:error, :nvr_publication_unavailable}
    end
  catch
    :exit, _ -> {:error, :nvr_publication_unavailable}
  end

  defp publish(owner, token, storage, block_id, kind, payload, limits) do
    # The task's own deadline survives loss of the requesting caller. Timeout
    # and crash are unknown outcomes; immutable files are preserved for retry.
    {:ok, timer} = :timer.exit_after(@publication_timeout, {:shutdown, :nvr_publication_timeout})

    try do
      result =
        with {:ok, bytes, additional} <- Publication.prepare(storage, block_id, kind, payload, limits),
             :ok <- GenServer.call(owner, {:publication_write, kind, additional}, :infinity),
             :ok <- Publication.persist(storage, block_id, kind, bytes) do
          {:ok, bytes}
        end

      send(owner, {:publication_result, token, result})
    after
      :timer.cancel(timer)
    end
  end

  defp storage_state(state) do
    with {:ok, storage} <- storage(state),
         {:ok, state} <- ensure_tombstones(%{state | storage: storage}) do
      {:ok, storage, state}
    end
  end

  defp ensure_tombstones(%{tombstones: %{}} = state), do: {:ok, state}

  defp ensure_tombstones(state) do
    with {:ok, tombstones} <- DispositionJournal.load(state.storage),
         :ok <- DispositionJournal.complete_pending(state.storage, tombstones) do
      {:ok, %{state | tombstones: tombstones}}
    end
  end

  defp not_tombstoned(%{tombstones: tombstones}, block_id) when is_map(tombstones) do
    if Map.has_key?(tombstones, block_id), do: {:error, :block_reclaimed}, else: :ok
  end

  defp not_tombstoned(_state, _block_id), do: :ok

  defp start_recovery(kind, block_id, identity, from, state) do
    with {:ok, storage, state} <- storage_state(state),
         :ok <- valid_block_id(block_id),
         true <- not MapSet.member?(busy_blocks(state), block_id) || {:error, :block_active},
         true <- is_nil(state.recovery) || {:error, :nvr_recovery_capacity},
         :ok <- not_tombstoned(state, block_id),
         {:ok, state} <- ensure_ledger(state),
         {:ok, free} <- Disk.available_bytes(storage.root),
         :ok <- writable(free, state.config.reserve_bytes),
         {:ok, ref} <- recovery_task(kind, storage, block_id, identity, state) do
      {:noreply, %{state | recovery: %{ref: ref, block_id: block_id, from: from}}}
    else
      {:error, _} = error -> {:reply, error, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  defp recovery_task(kind, storage, block_id, identity, %{read_limits: limits, config: %{recovery_gate: gate}}) do
    task =
      Task.Supervisor.async_nolink(ServiceRadarNVR.RecoveryTasks, fn ->
        {:ok, timer} = :timer.exit_after(@recovery_timeout, {:shutdown, :nvr_recovery_timeout})

        try do
          result = Spool.recover_sealed(storage, block_id, identity, limits)
          recovery_result(kind, result, storage, block_id, gate)
        after
          :timer.cancel(timer)
        end
      end)

    {:ok, task.ref}
  catch
    :exit, _ -> {:error, :nvr_recovery_unavailable}
  end

  defp recovery_result(_kind, {:error, :enoent}, storage, block_id, _gate), do: Blocks.missing(storage, block_id)
  defp recovery_result(:finish_block, {:ok, _snapshot}, _storage, _block_id, _gate), do: {:ok, :sealed}

  # The journal verified and commits no fragment, so any bytes left are a write
  # that never completed.
  defp recovery_result(:finish_block, {:error, :empty_block}, storage, block_id, gate) do
    with :ok <- RecoveryGate.check(gate),
         :ok <- DispositionJournal.unlink_block(storage, block_id),
         do: {:ok, :discarded}
  end

  defp recovery_result(_kind, result, _storage, _block_id, _gate), do: result

  defp finish_recovery(%{recovery: recovery} = state, result) do
    state = settle(%{state | recovery: nil, probe: nil}, recovery.block_id)
    GenServer.reply(recovery.from, result)
    {:noreply, state}
  end

  defp not_recovering(%{recovery: %{block_id: block_id}}, block_id), do: {:error, :block_active}
  defp not_recovering(_state, _block_id), do: :ok

  defp do_reclaim(storage, block_id, request, state) do
    case Map.fetch(state.tombstones, block_id) do
      {:ok, tombstone} ->
        reclaim_existing(storage, block_id, tombstone, request, state)

      :error ->
        reclaim_fresh(storage, block_id, request, state)
    end
  end

  defp reclaim_existing(storage, block_id, tombstone, request, state) do
    case DispositionJournal.unlink_block(storage, block_id) do
      :ok ->
        state = %{state | ledger: ledger_delete(state.ledger, block_id), probe: nil}

        cond do
          tombstone["expected_descriptor_sha256"] != request.expected_descriptor_sha256 ->
            {:reply, {:error, :descriptor_mismatch}, state}

          tombstone["operation_id"] != request.operation_id ->
            {:reply, {:error, :reclaim_conflict}, state}

          true ->
            {:reply, {:ok, reclaim_receipt(tombstone)}, state}
        end

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp reclaim_fresh(storage, block_id, request, state) do
    with true <- not MapSet.member?(busy_blocks(state), block_id) || {:error, :block_active},
         :ok <- verify_reclaim_target(storage, block_id, request.expected_descriptor_sha256, state.read_limits),
         :ok <- RecoveryGate.check(state.config.recovery_gate),
         :ok <- Storage.verify(storage),
         {:ok, tombstone} <-
           DispositionJournal.append(storage, block_id, request.operation_id, request.expected_descriptor_sha256) do
      state = %{state | tombstones: Map.put(state.tombstones, block_id, tombstone)}

      case DispositionJournal.unlink_block(storage, block_id) do
        :ok ->
          state = %{state | ledger: ledger_delete(state.ledger, block_id), probe: nil}
          {:reply, {:ok, reclaim_receipt(tombstone)}, state}

        {:error, _} = error ->
          {:reply, error, state}
      end
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp verify_reclaim_target(storage, block_id, expected_digest, read_limits) do
    case Blocks.descriptor(storage, block_id, read_limits) do
      {:ok, descriptor} ->
        actual = Base.encode16(:crypto.hash(:sha256, descriptor), case: :lower)
        if actual == expected_digest, do: :ok, else: {:error, :descriptor_mismatch}

      {:error, reason} ->
        case Blocks.read_error(reason, :descriptor) do
          :block_not_found -> {:error, :block_not_found}
          :block_not_sealed -> {:error, :block_not_sealed}
          _ -> {:error, :reclaim_unavailable}
        end
    end
  end

  defp reclaim_receipt(tombstone) do
    %{
      "version" => 1,
      "status" => "reclaimed",
      "storage_id" => tombstone["storage_id"],
      "block_id" => tombstone["block_id"],
      "operation_id" => tombstone["operation_id"],
      "reclaimed_at_ms" => tombstone["reclaimed_at_ms"]
    }
  end

  defp storage(%{config: %{root: nil}}), do: {:error, :nvr_storage_not_configured}

  defp storage(state) do
    with :ok <- RecoveryGate.check(state.config.recovery_gate), do: open_storage(state)
  end

  defp open_storage(%{storage: nil, config: config}), do: Storage.open(config.root, config.storage_id)
  defp open_storage(%{storage: storage}), do: with(:ok <- Storage.verify(storage), do: {:ok, storage})

  # Usage from the ledger, with each block an admitted writer holds re-measured.
  defp measure(storage, state) do
    with :ok <- RecoveryGate.check(state.config.recovery_gate),
         {:ok, state} <- ensure_ledger(%{state | storage: storage}),
         {:ok, state} <- remeasure_active(state),
         {:ok, free} <- Disk.available_bytes(storage.root),
         :ok <- Storage.verify(storage),
         :ok <- RecoveryGate.check(state.config.recovery_gate) do
      ledger = state.ledger

      {:ok,
       %{
         inventory: if(state.inventory == :ok, do: :ready, else: :mismatch),
         used_bytes: ledger.used_bytes,
         blocks: :gb_trees.size(ledger.entries),
         max_blocks: state.config.max_blocks,
         reservations: map_size(state.reservations),
         reserved_bytes: map_size(state.reservations) * state.block_bytes,
         publication_reserved_bytes:
           ledger.pending_bytes + map_size(state.reservations) * Publication.pending_bytes([]) +
             publication_write_bytes(state),
         publication_write_reserved_bytes: publication_write_bytes(state),
         publication_operations: if(is_nil(state.publication), do: 0, else: 1),
         publication_block_bytes: Publication.pending_bytes([]),
         available_bytes: free,
         max_spool_bytes: state.config.max_spool_bytes,
         reserve_bytes: state.config.reserve_bytes,
         block_bytes: state.block_bytes
       }, state}
    end
  end

  defp consistent(%{inventory: {:mismatch, _block}}), do: {:error, :nvr_inventory_mismatch}
  defp consistent(_state), do: :ok

  defp remeasure_active(state) do
    Enum.reduce_while(Map.values(state.active), {:ok, state}, fn block_id, {:ok, state} ->
      case remeasure(state, block_id) do
        {:ok, state} -> {:cont, {:ok, state}}
        {:error, reason} -> {:halt, {:error, reason, drop_ledger(state)}}
      end
    end)
  end

  # Re-measure one block after a change this process saw; a block that cannot
  # be measured drops the ledger so the next call rebuilds and reports it.
  defp settle(state, block_id) do
    if Blocks.valid_id?(block_id) do
      case remeasure(state, block_id) do
        {:ok, state} -> state
        {:error, _reason} -> drop_ledger(state)
      end
    else
      state
    end
  end

  defp remeasure(%{ledger: nil, rebuild: %{names: names} = rebuild} = state, block_id) do
    {:ok, %{state | rebuild: %{rebuild | names: names ++ [block_id]}}}
  end

  defp remeasure(%{ledger: nil} = state, _block_id), do: {:ok, state}

  defp remeasure(state, block_id) do
    case Disk.block_usage(state.storage.root, block_id) do
      {:ok, bytes, pending} -> {:ok, %{state | ledger: ledger_put(state.ledger, block_id, {bytes, pending})}}
      {:error, :enoent} -> {:ok, %{state | ledger: ledger_delete(state.ledger, block_id)}}
      {:error, _} = error -> error
    end
  end

  defp drop_ledger(state), do: %{state | ledger: nil, rebuild: nil, audit_after: nil}

  defp ensure_ledger(%{ledger: %{}} = state), do: {:ok, state}
  defp ensure_ledger(%{rebuild: %{}} = state), do: {:error, :nvr_inventory_rebuilding, state}
  defp ensure_ledger(%{rebuild: {:failed, reason}} = state), do: {:error, reason, %{state | rebuild: nil}}

  defp ensure_ledger(state) do
    with {:ok, names} <- Disk.block_names(state.storage) do
      ensure_ledger(rebuild_step(%{state | rebuild: %{names: names, ledger: empty_ledger()}}))
    end
  end

  # One page of the scan that builds the ledger. A larger volume continues by
  # message, so status and reads keep being served while it is measured.
  defp rebuild_step(%{rebuild: %{names: names, ledger: ledger}} = state) do
    {page, rest} = Enum.split(names, @rebuild_page)

    result =
      Enum.reduce_while(page, {:ok, ledger}, fn name, {:ok, ledger} ->
        case Disk.block_usage(state.storage.root, name) do
          {:ok, bytes, pending} -> {:cont, {:ok, ledger_put(ledger, name, {bytes, pending})}}
          {:error, :enoent} -> {:cont, {:ok, ledger_delete(ledger, name)}}
          {:error, _} -> {:halt, {:error, :nvr_inventory_unavailable}}
        end
      end)

    case {result, rest} do
      {{:ok, ledger}, []} ->
        %{state | ledger: ledger, rebuild: nil, audit_after: nil}

      {{:ok, ledger}, rest} ->
        send(self(), :rebuild_page)
        %{state | rebuild: %{names: rest, ledger: ledger}}

      {{:error, reason}, _rest} ->
        %{state | rebuild: {:failed, reason}}
    end
  end

  defp empty_ledger, do: %{entries: :gb_trees.empty(), used_bytes: 0, pending_bytes: 0}

  defp ledger_put(ledger, block_id, {bytes, pending} = usage) do
    {used, waiting} =
      case :gb_trees.lookup(block_id, ledger.entries) do
        {:value, {old_bytes, old_pending}} -> {ledger.used_bytes - old_bytes, ledger.pending_bytes - old_pending}
        :none -> {ledger.used_bytes, ledger.pending_bytes}
      end

    %{
      entries: :gb_trees.enter(block_id, usage, ledger.entries),
      used_bytes: used + bytes,
      pending_bytes: waiting + pending
    }
  end

  defp ledger_delete(ledger, block_id) do
    case :gb_trees.lookup(block_id, ledger.entries) do
      {:value, {bytes, pending}} ->
        %{
          entries: :gb_trees.delete(block_id, ledger.entries),
          used_bytes: ledger.used_bytes - bytes,
          pending_bytes: ledger.pending_bytes - pending
        }

      :none ->
        ledger
    end
  end

  defp page(entries, after_id, limit) do
    iterator =
      if is_nil(after_id), do: :gb_trees.iterator(entries), else: :gb_trees.iterator_from(after_id, entries)

    take(iterator, after_id, limit, [])
  end

  defp take(_iterator, _after_id, 0, acc), do: Enum.reverse(acc)

  defp take(iterator, after_id, limit, acc) do
    case :gb_trees.next(iterator) do
      {^after_id, _value, iterator} -> take(iterator, after_id, limit, acc)
      {key, _value, iterator} -> take(iterator, after_id, limit - 1, [key | acc])
      :none -> Enum.reverse(acc)
    end
  end

  # Re-measure a fixed number of settled blocks per tick, rotating, and on each
  # full rotation compare the volume root with the ledger. Blocks that a writer,
  # a publication or a recovery holds change legitimately and are skipped.
  defp audit(%{ledger: %{}, inventory: :ok, storage: %Storage{}} = state) do
    with :ok <- RecoveryGate.check(state.config.recovery_gate),
         :ok <- Storage.verify(state.storage) do
      busy = busy_blocks(state)
      batch = page(state.ledger.entries, state.audit_after, @audit_batch)

      case Enum.find(batch, &changed?(state, &1, busy)) do
        nil when length(batch) < @audit_batch -> audit_root(%{state | audit_after: nil}, busy)
        nil -> %{state | audit_after: List.last(batch)}
        block_id -> %{state | inventory: {:mismatch, block_id}}
      end
    else
      _ -> state
    end
  end

  defp audit(state), do: state

  defp changed?(state, block_id, busy) do
    not MapSet.member?(busy, block_id) and
      case Disk.block_usage(state.storage.root, block_id) do
        {:ok, bytes, pending} -> {bytes, pending} != :gb_trees.get(block_id, state.ledger.entries)
        {:error, _} -> true
      end
  end

  defp audit_root(state, busy) do
    case Disk.block_names(state.storage) do
      {:ok, names} ->
        case Enum.find(names, &(not :gb_trees.is_defined(&1, state.ledger.entries) and not MapSet.member?(busy, &1))) do
          nil -> state
          name -> %{state | inventory: {:mismatch, name}}
        end

      {:error, _} ->
        state
    end
  end

  defp busy_blocks(state) do
    held = for %{block_id: block_id} <- [state.publication, state.recovery], do: block_id
    MapSet.new(Map.values(state.active) ++ held)
  end

  defp valid_block_id(block_id) do
    if Blocks.valid_id?(block_id), do: :ok, else: {:error, :invalid_block_id}
  end

  defp publication_write_bytes(%{publication: nil}), do: 0
  defp publication_write_bytes(%{publication: publication}), do: publication.reserved_bytes

  # Exact retries only sync retained evidence and need no new budget.
  defp publication_capacity(_usage, _kind, 0), do: :ok

  defp publication_capacity(usage, kind, bytes) do
    # Spend only this absent record's allowance; preserve all other slots. A
    # retained partial record cannot reach this path because prepare refuses it.
    needed = usage.reserved_bytes + bytes + usage.publication_reserved_bytes - Publication.max_bytes(kind)

    cond do
      usage.used_bytes + needed > usage.max_spool_bytes -> {:error, :nvr_spool_budget_exhausted}
      usage.available_bytes < usage.reserve_bytes + needed -> {:error, :nvr_storage_pressure}
      true -> :ok
    end
  end

  @doc """
  Admission charges retained bytes, missing publication records, every full
  active reservation and the new block with its publication allowance. The
  physical floor plus these reservations must be free. Full active reservations
  stay charged even as they are written, conservatively under-admitting.
  """
  def admission(usage) do
    needed = usage.reserved_bytes + usage.block_bytes + usage.publication_reserved_bytes + usage.publication_block_bytes

    cond do
      usage.blocks + usage.reservations + 1 > usage.max_blocks ->
        {:error, :nvr_inventory_limit}

      usage.used_bytes + needed > usage.max_spool_bytes ->
        {:error, :nvr_spool_budget_exhausted}

      usage.available_bytes < usage.reserve_bytes + needed ->
        {:error, :nvr_storage_pressure}

      true ->
        :ok
    end
  end

  @doc "Admitted workers may consume reserved media space, but must preserve the supplied free-space floor."
  def writable(available_bytes, reserve_bytes) when available_bytes >= reserve_bytes, do: :ok
  def writable(_available_bytes, _reserve_bytes), do: {:error, :nvr_storage_pressure}

  defp pressure(state) do
    case RecoveryGate.check(state.config.recovery_gate) do
      :ok -> pressure(state, System.monotonic_time(:millisecond))
      error -> {error, %{state | probe: nil}}
    end
  end

  defp pressure(state, now) do
    case state.probe do
      {at, result} when now - at < @probe_interval_ms ->
        {result, state}

      _ ->
        result =
          with :ok <- Storage.verify(state.storage),
               {:ok, free} <- Disk.available_bytes(state.storage.root),
               do: writable(free, state.config.reserve_bytes + state.publication_floor)

        {result, %{state | probe: {now, result}}}
    end
  end
end
