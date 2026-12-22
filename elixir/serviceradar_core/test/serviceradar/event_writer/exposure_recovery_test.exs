defmodule ServiceRadar.EventWriter.ExposureRecoveryTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.EventWriter.ExposureRecovery
  alias ServiceRadar.EventWriter.ExposureSnapshotEnvelope, as: Snapshot
  alias ServiceRadar.Inventory.ExposureSnapshotFinalizer, as: Finalizer
  alias ServiceRadar.Inventory.ExposureSnapshotWorker
  alias ServiceRadar.Inventory.ExposureTransitionRelay
  alias ServiceRadar.TestSupport.ExposureBroker

  @moduletag :db_free
  @moduletag :tmp_dir

  test "only a committed forward scan without repairs signals more immediate work" do
    cursor = [7, 12, 4]
    next = [7, 13, 1]
    current = %{"status" => "finalizing", "cursor" => cursor, "repairs" => [], "pending" => %{}}

    assert {:ok, %{"cursor" => ^next, "status" => "finalizing"} = advanced, :advanced} =
             Finalizer.advance_cursor(current, cursor, next, [])

    repairs = [%{"id" => 23}]

    assert {:ok, %{"repairs" => ^repairs, "cursor" => ^next} = blocked,
            {:error, :exposure_snapshot_finalization_pending}} =
             Finalizer.advance_cursor(current, cursor, next, repairs)

    for {state, start, finish} <- [
          {advanced, cursor, next},
          {current, cursor, cursor},
          {current, cursor, [6, 99, 8]},
          {blocked, next, [8, 1, 1]},
          {%{current | "status" => "aborted"}, cursor, next},
          {%{current | "pending" => %{"device-1" => %{}}}, cursor, next}
        ] do
      assert {:error, :exposure_snapshot_finalizer_changed} =
               Finalizer.advance_cursor(state, start, finish, [])
    end
  end

  test "mixed source pages pack full receipts without changing lane order or losing the tail" do
    rows =
      for i <- 1..12_345 do
        [i, %{"device_uid" => "fixture-#{rem(i, 23)}", "seq" => i}]
      end

    {pages, buffers} =
      rows
      |> Enum.chunk_every(500)
      |> Enum.map_reduce(%{}, &ExposureSnapshotWorker.pack_facts/2)

    full = Enum.concat(pages)
    assert Enum.all?(full, fn {_, records} -> length(records) == 500 end)
    assert length(full) >= 9
    tail = ExposureSnapshotWorker.flush_facts(buffers)
    assert tail != []
    assert Enum.all?(tail, fn {_, records} -> length(records) in 1..499 end)

    expected =
      Enum.group_by(
        rows,
        fn [_, record] ->
          bucket =
            record["device_uid"]
            |> ExposureTransitionRelay.subject()
            |> String.split(".")
            |> List.last()

          "device-#{bucket}"
        end,
        &List.last/1
      )

    assert map_size(expected) > 1
    actual = Enum.group_by(full ++ tail, &elem(&1, 0), &elem(&1, 1))
    assert Map.new(actual, fn {lane, parts} -> {lane, Enum.concat(parts)} end) == expected
  end

  test "fact buffers flush at the byte boundary and defer oversize rejection to the wire encoder" do
    generation = %{"id" => 1, "scope" => nil, "snapshot" => "10:20:12"}
    payload = %{"device_uid" => "fixture", "value" => String.duplicate("x", 280_000)}
    other = Map.put(payload, "seq", 2)
    assert {[], partial} = ExposureSnapshotWorker.pack_facts([[1, payload]], %{})
    assert {[{lane, [^payload]}], rest} = ExposureSnapshotWorker.pack_facts([[2, other]], partial)
    assert [{^lane, [^other]}] = ExposureSnapshotWorker.flush_facts(rest)
    huge = Map.put(payload, "value", String.duplicate("a", 525_000))

    assert {[{^lane, [^other]}, {^lane, [^huge]}], empty} =
             ExposureSnapshotWorker.pack_facts([[3, huge]], rest)

    assert ExposureSnapshotWorker.flush_facts(empty) == []

    assert {:error, :exposure_snapshot_record_too_large} =
             Snapshot.split(generation, lane, Snapshot.empty_receipt(), "facts", [huge])
  end

  test "snapshot envelopes bind their contents and order, and retain one immutable page", ctx do
    generation = %{"id" => 1, "scope" => nil, "snapshot" => "10:20:12"}
    records = Enum.map(1..500, &%{"ordinal" => &1, "value" => String.duplicate("x", 1_100)})

    assert {:ok, pages} =
             Snapshot.split(generation, "cve", Snapshot.empty_receipt(), "dimensions", records)

    assert length(pages) == 2
    assert Enum.flat_map(pages, fn {page, _, _} -> page["records"] end) == records
    [{first, body, hash}, {last, _, last_hash}] = pages
    assert byte_size(body) <= 512 * 1024

    assert {:error, :exposure_snapshot_receipt_conflict} =
             Snapshot.advance(Snapshot.empty_receipt(), last, last_hash)

    assert {:ok, receipt} = Snapshot.advance(Snapshot.empty_receipt(), first, hash)
    assert {:ok, ^receipt} = Snapshot.advance(receipt, first, hash)
    assert {:ok, %{"count" => 500, "page" => 2}} = Snapshot.advance(receipt, last, last_hash)
    corrupted = body |> Jason.decode!() |> Map.put("count", 1) |> Snapshot.canonical()
    assert {:error, :invalid_exposure_snapshot_envelope} = Snapshot.decode(corrupted)

    assert {:error, :exposure_snapshot_record_too_large} =
             Snapshot.split(generation, "cve", Snapshot.empty_receipt(), "dimensions", [
               %{"value" => String.duplicate("x", 524_288)}
             ])

    ExposureBroker.with_broker(ctx.tmp_dir, fn _conn, _port ->
      subject = Snapshot.subject(1, "cve", 1)
      assert {:ok, position} = ExposureRecovery.retain_envelope(subject, body, hash)
      assert {:ok, ^position, ^body} = ExposureRecovery.fetch_envelope(subject, hash)
      assert {:ok, ^position} = ExposureRecovery.retain_envelope(subject, body, hash)
      {:ok, changed, changed_hash} = Snapshot.encode(Map.put(first, "scope", 8))

      assert {:error, :exposure_recovery_content_conflict} =
               ExposureRecovery.retain_envelope(subject, changed, changed_hash)

      assert :ok = ExposureRecovery.delete(position)
    end)
  end

  test "retained bytes survive repeat publication and reject conflicting operation content",
       ctx do
    ExposureBroker.with_broker(ctx.tmp_dir, fn conn, _port ->
      id = Ecto.UUID.generate()
      entries = [entry(1, "original")]
      {:ok, body, hash} = ExposureRecovery.encode(3, id, entries)
      assert {:ok, position} = ExposureRecovery.retain(3, id, body, hash)
      assert {:ok, ^position} = ExposureRecovery.retain(3, id, body, hash)
      assert {:ok, ^position, ^entries} = ExposureRecovery.fetch(3, id, hash)

      {:ok, changed, changed_hash} = ExposureRecovery.encode(3, id, [entry(1, "changed")])

      assert {:error, :exposure_recovery_content_conflict} =
               ExposureRecovery.retain(3, id, changed, changed_hash)

      assert {:ok, ^position, ^entries} = ExposureRecovery.fetch(3, id, hash)

      %{"config" => config} =
        ExposureBroker.request(conn, "$JS.API.STREAM.INFO.EXPOSURE_RECOVERY", %{})

      assert config["max_age"] == 0
      assert config["max_bytes"] == 64 * 1024 * 1024

      assert %{"error" => _} =
               ExposureBroker.request(conn, "$JS.API.STREAM.PURGE.EXPOSURE_RECOVERY", %{})

      assert :ok = ExposureRecovery.delete(position)
      assert :ok = ExposureRecovery.delete(position)
      assert :missing = ExposureRecovery.fetch(3, id, hash)
    end)
  end

  test "a refused deletion leaves the exact retained bytes in place", ctx do
    ExposureBroker.with_broker(ctx.tmp_dir, fn conn, _port ->
      id = Ecto.UUID.generate()
      entries = [entry(1, "keep")]
      {:ok, body, hash} = ExposureRecovery.encode(3, id, entries)
      assert {:ok, position} = ExposureRecovery.retain(3, id, body, hash)

      %{"config" => config} =
        ExposureBroker.request(conn, "$JS.API.STREAM.INFO.EXPOSURE_RECOVERY", %{})

      updated =
        ExposureBroker.request(
          conn,
          "$JS.API.STREAM.UPDATE.EXPOSURE_RECOVERY",
          Map.put(config, "deny_delete", true)
        )

      assert updated["config"]["deny_delete"] == true

      assert {:error, {:exposure_recovery_cleanup, _}} = ExposureRecovery.delete(position)

      assert %{"message" => %{"seq" => ^position, "data" => data}} =
               ExposureBroker.request(conn, "$JS.API.STREAM.MSG.GET.EXPOSURE_RECOVERY", %{
                 seq: position
               })

      assert Base.decode64!(data) == body
      assert {:ok, ^position, ^entries} = ExposureRecovery.fetch(3, id, hash)
    end)
  end

  test "a full stream preserves an unfinished batch and cleanup restores progress", ctx do
    ExposureBroker.with_broker(ctx.tmp_dir, fn conn, _port ->
      entries = [entry(1, String.duplicate("x", 510_000))]
      id = Ecto.UUID.generate()
      {:ok, body, hash} = ExposureRecovery.encode(3, id, entries)
      assert {:ok, position} = ExposureRecovery.retain(3, id, body, hash)

      full? =
        Enum.reduce_while(1..150, false, fn n, _ ->
          {:ok, %{body: reply}} = Gnat.request(conn, "exposure.delivery.recovery.fill.#{n}", body)

          case Jason.decode!(reply) do
            %{"error" => _} -> {:halt, true}
            %{"seq" => seq} when seq > 0 -> {:cont, false}
          end
        end)

      assert full?, "stream never enforced its byte ceiling"
      next = Ecto.UUID.generate()
      {:ok, next_body, next_hash} = ExposureRecovery.encode(3, next, entries)
      assert {:error, _} = ExposureRecovery.retain(3, next, next_body, next_hash)
      assert {:ok, ^position, ^entries} = ExposureRecovery.fetch(3, id, hash)
      assert :ok = ExposureRecovery.delete(position)
      assert {:ok, _} = ExposureRecovery.retain(3, next, next_body, next_hash)
    end)
  end

  test "admission splits on both record and encoded byte bounds and rejects an oversized record" do
    assert {:ok, [first, last]} = ExposureRecovery.split(Enum.map(1..501, &entry(&1, "small")))
    assert length(first) == 500
    assert [entry] = last
    assert elem(entry, 0) == 501

    assert {:ok, [[_], [_]]} =
             ExposureRecovery.split([
               entry(1, String.duplicate("x", 300_000)),
               entry(2, String.duplicate("x", 300_000))
             ])

    assert {:error, :exposure_recovery_record_too_large} =
             ExposureRecovery.split([entry(1, String.duplicate("x", 524_288))])
  end

  test "raises EXPOSURE_RECOVERY replicas when the update is accepted" do
    with_recovery_replicas("3", fn ->
      assert :ok = ExposureRecovery.ensure_stream(request: recovery_request(1, :accepted))
    end)

    assert_received {:recovery_update, %{"num_replicas" => 3}}
  end

  test "returns :ok when a standalone server cannot place more than one EXPOSURE_RECOVERY replica" do
    with_recovery_replicas("3", fn ->
      assert :ok =
               ExposureRecovery.ensure_stream(request: recovery_request(1, :standalone))
    end)

    assert_received {:recovery_update, %{"num_replicas" => 3}}
  end

  test "returns the stream update error when raising EXPOSURE_RECOVERY replicas fails" do
    with_recovery_replicas("3", fn ->
      assert {:error, %{"err_code" => 10_023, "description" => "insufficient storage"}} =
               ExposureRecovery.ensure_stream(request: recovery_request(1, :rejected))
    end)

    assert_received {:recovery_update, %{"num_replicas" => 3}}
  end

  test "leaves an EXPOSURE_RECOVERY stream that already has the desired replicas" do
    with_recovery_replicas("3", fn ->
      assert :ok = ExposureRecovery.ensure_stream(request: recovery_request(3, :rejected))
    end)

    refute_received {:recovery_update, _}
  end

  defp entry(seq, data),
    do: {seq, %{data: data, metadata: %{subject: "vulnerability.assessment.transitions.3"}}}

  defp with_recovery_replicas(value, fun) do
    key = "SERVICERADAR_JS_EXPOSURE_RECOVERY_REPLICAS"
    previous = System.get_env(key)
    System.put_env(key, value)

    try do
      fun.()
    after
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end
  end

  defp recovery_request(current_replicas, update_result) do
    parent = self()

    fn subject, body ->
      cond do
        String.contains?(subject, "STREAM.INFO.EXPOSURE_RECOVERY") ->
          {:ok,
           %{"config" => recovery_stream_config(current_replicas), "state" => %{"bytes" => 0}}}

        String.contains?(subject, "STREAM.UPDATE.EXPOSURE_RECOVERY") ->
          send(parent, {:recovery_update, Jason.decode!(body)})

          case update_result do
            :accepted ->
              {:ok, %{"did_update" => true}}

            :standalone ->
              {:ok,
               %{
                 "error" => %{
                   "err_code" => 10_074,
                   "description" => "replicas > 1 not supported in non-clustered mode"
                 }
               }}

            :rejected ->
              {:ok,
               %{
                 "error" => %{
                   "err_code" => 10_023,
                   "description" => "insufficient storage"
                 }
               }}
          end
      end
    end
  end

  defp recovery_stream_config(replicas) do
    %{
      "name" => "EXPOSURE_RECOVERY",
      "subjects" => ["exposure.delivery.recovery.>", "exposure.snapshots.>"],
      "retention" => "limits",
      "storage" => "file",
      "num_replicas" => replicas,
      "max_age" => 0,
      "max_bytes" => 64 * 1024 * 1024,
      "max_msg_size" => 512 * 1024,
      "max_msgs_per_subject" => 1,
      "discard" => "new",
      "discard_new_per_subject" => true,
      "deny_purge" => true,
      "deny_delete" => false,
      "allow_rollup_hdrs" => false
    }
  end
end
