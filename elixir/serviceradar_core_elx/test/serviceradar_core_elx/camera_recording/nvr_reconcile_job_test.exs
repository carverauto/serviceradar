defmodule ServiceRadarCoreElx.CameraRecording.NVRReconcileJobTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.Camera.RecordingBlock
  alias ServiceRadarCoreElx.CameraRecording.NVRReconcileJob
  alias ServiceRadarRecordingMetadata.Descriptor

  @storage_id "00000000-0000-4000-8000-000000000011"
  @generation "00000000-0000-4000-8000-000000000021"
  @policy_id "00000000-0000-4000-8000-000000000031"
  @now ~U[2026-12-01 12:00:00.000000Z]
  @target %{member: "serviceradar-nvr-0", storage_id: @storage_id, client_config: :synthetic_client}

  test "every block the NVR can account for reaches the outcome its state calls for" do
    blocks = Enum.map(0..5, &block/1)
    [sealed, interrupted, empty, corrupt, absent, writing] = blocks

    opts =
      hooks(blocks,
        states: %{
          sealed.block_key => %{state: :sealed},
          interrupted.block_key => %{state: :incomplete},
          empty.block_key => %{state: :incomplete},
          corrupt.block_key => %{state: :unresolved},
          absent.block_key => %{state: :absent},
          writing.block_key => %{state: :incomplete, writing: true}
        },
        recover: %{
          interrupted.block_key => {:ok, :sealed},
          empty.block_key => {:ok, :discarded},
          corrupt.block_key => {:error, {:recover_status, 409, %{"error" => "block_unrecoverable"}}}
        }
      )

    assert {:ok, summary} = NVRReconcileJob.run_target(@target, opts)
    assert %{status: :ok, adopted: 2, absent: 2, unrecoverable: 1, deferred: 1} = summary

    # Both media-bearing blocks keep the camera's policy and go on to archive.
    for block <- [sealed, interrupted] do
      id = block.id
      key = block.block_key
      assert_received {:frozen, ^id, %{"block" => ^key}, %{policy_id: @policy_id, policy_storage: :local_and_archive}}
      assert_received {:archived, ^id}
    end

    # No gap: the reservation says nothing about when the missing interval ended.
    for %{id: id} <- [empty, absent], do: assert_received({:absent, ^id, %{record_gap?: false}})
    corrupt_id = corrupt.id
    assert_received {:unrecoverable, ^corrupt_id}

    # The NVR only acts on the exact block Core reserved, under its current generation.
    key = interrupted.block_key
    assert_received {:recover, ^key, header}

    assert header == %{
             "version" => 1,
             "storage_id" => @storage_id,
             "recovery_generation" => @generation,
             "identity" => %{
               "source_id" => interrupted.camera_source_id,
               "profile" => interrupted.stream_profile_id,
               "recorder_epoch" => 1,
               "block_sequence" => 1
             },
             "clock_epoch" => "synthetic-clock-1"
           }

    writing_key = writing.block_key
    refute_received {:recover, ^writing_key, _header}
    refute_received {:frozen, _, _, _}
    refute_received {:absent, _, _}
  end

  test "a reservation young enough to still be recording is not looked up" do
    young = block(0, DateTime.shift(@now, second: -599))
    settled = block(1, DateTime.shift(@now, second: -601))
    states = Map.new([young, settled], &{&1.block_key, %{state: :absent}})

    assert {:ok, %{absent: 1}} = NVRReconcileJob.run_target(@target, hooks([young, settled], states: states))
    settled_key = settled.block_key
    assert_received {:lookup, [^settled_key]}
  end

  test "one block that cannot be resolved yet does not stop the rest of the pass" do
    [held, active, failing, sealed] = blocks = Enum.map(0..3, &block/1)

    opts =
      hooks(blocks,
        states: %{
          held.block_key => %{state: :sealed},
          active.block_key => %{state: :incomplete},
          failing.block_key => %{state: :incomplete},
          sealed.block_key => %{state: :sealed}
        },
        recover: %{
          active.block_key => {:error, {:recover_status, 409, %{"error" => "block_active"}}},
          failing.block_key => {:error, :outcome_unknown}
        },
        freeze: %{held.block_key => {:error, :writer_not_retired}}
      )

    {result, log} = with_log(fn -> NVRReconcileJob.run_target(@target, opts) end)
    assert {:ok, %{adopted: 1, deferred: 3, absent: 0, unrecoverable: 0}} = result

    # Only the unexpected answer is worth an operator's attention.
    assert log =~ failing.block_key
    refute log =~ held.block_key
    refute log =~ active.block_key
  end

  test "a sealed block whose media fails verification is unrecoverable, unlike a failed read" do
    [damaged, damaged_after_recovery, busy, lost] = blocks = Enum.map(0..3, &block/1)
    not_sealed = {:error, {:descriptor_status, 409, %{"error" => "block_not_sealed"}}}

    opts =
      hooks(blocks,
        states: %{
          damaged.block_key => %{state: :sealed},
          damaged_after_recovery.block_key => %{state: :incomplete},
          busy.block_key => %{state: :sealed},
          lost.block_key => %{state: :sealed}
        },
        recover: %{damaged_after_recovery.block_key => {:ok, :sealed}},
        descriptor: %{
          damaged.block_key => not_sealed,
          damaged_after_recovery.block_key => not_sealed,
          busy.block_key => {:error, {:descriptor_status, 503, %{"error" => "descriptor_unavailable"}}},
          lost.block_key => {:error, :descriptor_unavailable}
        }
      )

    {result, _log} = with_log(fn -> NVRReconcileJob.run_target(@target, opts) end)
    assert {:ok, %{adopted: 0, absent: 0, unrecoverable: 2, deferred: 2}} = result

    for %{id: id} <- [damaged, damaged_after_recovery], do: assert_received({:unrecoverable, ^id})
    refute_received {:unrecoverable, _id}
    refute_received {:frozen, _, _, _}
  end

  test "a member that is closed, restored or still measuring its volume is left alone" do
    block = block(0)

    for {overrides, reason} <- [
          {%{recovery: %{state: :closed, generation: @generation}}, :member_recovery_closed},
          {%{recovery: %{state: :ready, generation: "00000000-0000-4000-8000-000000000022"}},
           :recovery_generation_mismatch},
          {%{inventory: :rebuilding, capacity: nil}, :inventory_not_ready}
        ] do
      opts = hooks([block], states: %{}, status: overrides)
      assert {:ok, %{status: :skipped, skipped_reason: ^reason}} = NVRReconcileJob.run_target(@target, opts)
    end

    refute_received {:lookup, _ids}
  end

  defp block(sequence, inserted_at \\ ~U[2026-12-01 09:00:00.000000Z]) do
    block = %RecordingBlock{
      id: "00000000-0000-4000-8000-0000000001" <> String.pad_leading("#{sequence}", 2, "0"),
      camera_source_id: "00000000-0000-4000-8000-000000000103",
      stream_profile_id: "00000000-0000-4000-8000-000000000104",
      recorder_epoch: 1,
      block_sequence: sequence,
      clock: %{
        "clock_epoch" => "synthetic-clock-1",
        "timebase" => 90_000,
        "dts_source" => "pts_no_reordering",
        "utc_mapping" => "unknown"
      },
      inserted_at: inserted_at
    }

    %{block | block_key: Descriptor.block_key(RecordingBlock.identity(block))}
  end

  defp hooks(blocks, opts) do
    test = self()
    states = Keyword.fetch!(opts, :states)
    recover = Keyword.get(opts, :recover, %{})
    freeze = Keyword.get(opts, :freeze, %{})
    descriptor = Keyword.get(opts, :descriptor, %{})

    status =
      Map.merge(
        %{
          storage_id: @storage_id,
          recovery: %{state: :ready, generation: @generation},
          inventory: :ready,
          capacity: %{}
        },
        Keyword.get(opts, :status, %{})
      )

    [
      now_fn: fn -> @now end,
      recovery_gate_fn: fn -> {:ok, @generation} end,
      status_fn: fn :synthetic_client -> {:ok, status} end,
      reservations_fn: fn @storage_id -> {:ok, blocks} end,
      lookup_fn: fn :synthetic_client, ids ->
        send(test, {:lookup, ids})
        entries = Enum.map(ids, &Map.merge(%{block_id: &1, writing: false}, Map.fetch!(states, &1)))
        {:ok, %{storage_id: @storage_id, blocks: entries}}
      end,
      recover_fn: fn :synthetic_client, key, header ->
        send(test, {:recover, key, header})
        Map.fetch!(recover, key)
      end,
      descriptor_fn: fn :synthetic_client, key -> Map.get(descriptor, key, {:ok, %{"block" => key}}) end,
      policy_fn: fn _block -> {:ok, %{id: @policy_id, storage: :local_and_archive}} end,
      freeze_fn: fn block, descriptor, attrs, _opts ->
        send(test, {:frozen, block.id, descriptor, attrs})
        Map.get(freeze, block.block_key, {:ok, %{id: block.id, archive_state: :pending}})
      end,
      archive_fn: fn entry -> send(test, {:archived, entry.id}) end,
      absent_fn: fn block, attrs, _opts ->
        send(test, {:absent, block.id, attrs})
        {:ok, %{block: block, gap: nil}}
      end,
      unrecoverable_fn: fn block, _attrs, _opts ->
        send(test, {:unrecoverable, block.id})
        {:ok, %{block: block, gap: nil, quarantined_entry: nil}}
      end
    ]
  end
end
