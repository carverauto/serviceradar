defmodule ServiceRadarWebNG.Devices.BulkDeviceImporterTest do
  @moduledoc false

  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Devices.BulkDeviceImporter
  alias ServiceRadarWebNG.Devices.BulkDeviceImportWorker

  @moduletag :db_free

  defp synthetic_camera(index, overrides \\ %{}) do
    octet3 = div(index, 250)
    octet4 = rem(index, 250) + 1

    Map.merge(
      %{
        ip: "198.51.#{rem(octet3, 255)}.#{octet4}",
        hostname: "cam-alpha-#{index}",
        name: "Camera #{index}",
        mac: "02:00:00:00:#{hex2(rem(octet3, 255))}:#{hex2(octet4)}",
        vendor_name: "Axis",
        model: "Camera Model A",
        type: "camera",
        zone: "site-alpha",
        partition: "",
        tags: ["vendor=axis", "role=camera", "site=site-alpha"],
        source_line: index + 1
      },
      overrides
    )
  end

  defp hex2(int), do: int |> Integer.to_string(16) |> String.pad_leading(2, "0")

  describe "chunk_devices/2" do
    test "clamps oversized chunk_size to 500 and respects hostname-only cap per chunk" do
      devices = Enum.map(1..600, &synthetic_camera/1)
      chunks = BulkDeviceImporter.chunk_devices(devices, chunk_size: 2_000)

      assert Enum.map(chunks, &length/1) == [500, 100]

      hostname_only =
        Enum.map(1..150, fn idx ->
          %{hostname: "cam-#{idx}.example.com", ip: "", source_line: idx + 1}
        end)

      host_chunks = BulkDeviceImporter.chunk_devices(hostname_only, chunk_size: 250)
      assert Enum.map(host_chunks, &length/1) == [100, 50]
    end
  end

  describe "import_chunks/3" do
    test "imports 8,000 synthetic cameras in 250-row chunks with progress and one coalesced reconcile" do
      test_pid = self()
      cameras = Enum.map(1..8_000, &synthetic_camera/1)

      upsert_fn = fn _scope, device ->
        if rem(device.source_line, 4) == 0 do
          {:ok, :updated, %{}}
        else
          {:ok, :created, %{}}
        end
      end

      reconcile_fn = fn ->
        send(test_pid, :reconcile_called)
        {:ok, :enqueued}
      end

      on_progress = fn progress ->
        send(test_pid, {:progress, progress.chunk_index, progress.processed, progress.percent})
      end

      assert {:ok, summary} =
               BulkDeviceImporter.import_chunks(:scope, cameras,
                 chunk_size: 250,
                 default_partition: "site-alpha",
                 upsert_fn: upsert_fn,
                 reconcile_fn: reconcile_fn,
                 on_progress: on_progress
               )

      assert summary.dry_run == false
      assert summary.total == 8_000
      assert summary.processed == 8_000
      assert summary.created == 6_000
      assert summary.updated == 2_000
      assert summary.failed == 0
      assert summary.chunks == 32
      assert summary.errors == []
      assert summary.reconcile_enqueued == true

      # Exactly one coalesced reconcile call after all 32 chunks complete.
      assert_received :reconcile_called
      refute_received :reconcile_called

      assert_received {:progress, 1, 250, 3}
      assert_received {:progress, 32, 8_000, 100}
    end

    test "dry_run validates rows without persisting or reconciling" do
      test_pid = self()

      devices = [
        synthetic_camera(1),
        synthetic_camera(2, %{ip: "192.0.2.999"}),
        synthetic_camera(3, %{mac: "not-a-mac"}),
        %{hostname: "", ip: "", source_line: 5}
      ]

      upsert_fn = fn _scope, _device ->
        send(test_pid, :unexpected_upsert)
        {:ok, :created, %{}}
      end

      reconcile_fn = fn ->
        send(test_pid, :unexpected_reconcile)
        {:ok, :enqueued}
      end

      assert {:ok, summary} =
               BulkDeviceImporter.import_chunks(:scope, devices,
                 dry_run: true,
                 upsert_fn: upsert_fn,
                 reconcile_fn: reconcile_fn
               )

      assert summary.dry_run == true
      assert summary.valid == 1
      assert summary.invalid == 3
      assert summary.created == 0
      assert summary.updated == 0
      assert summary.failed == 3
      assert summary.reconcile_enqueued == false
      assert length(summary.errors) == 3

      refute_received :unexpected_upsert
      refute_received :unexpected_reconcile
    end

    test "caps retained per-row error strings while preserving exact failed count" do
      bad_devices =
        Enum.map(1..12, fn idx ->
          %{ip: "192.0.2.999", source_line: idx + 1}
        end)

      assert {:ok, summary} =
               BulkDeviceImporter.import_chunks(:scope, bad_devices,
                 max_reported_errors: 5,
                 reconcile_fn: fn -> flunk("must not reconcile when zero devices succeeded") end
               )

      assert summary.failed == 12
      assert summary.reconcile_enqueued == false
      assert length(summary.errors) == 6
      assert List.last(summary.errors) == "... and 7 more error(s)"
    end
  end

  describe "BulkDeviceImportWorker" do
    test "build_job_args emits string-keyed JSON-safe arguments with no structs" do
      args =
        BulkDeviceImportWorker.build_job_args("import-123", [synthetic_camera(1)],
          default_partition: "site-alpha",
          dry_run: false,
          reconcile: true,
          requested_by: "ops@example.com"
        )

      assert args["import_id"] == "import-123"
      assert args["default_partition"] == "site-alpha"
      assert args["dry_run"] == false
      assert args["reconcile"] == true
      assert args["requested_by"] == "ops@example.com"
      assert [device] = args["devices"]
      assert device["ip"] == "198.51.0.2"
      assert device["vendor_name"] == "Axis"
      assert Enum.all?(Map.keys(args), &is_binary/1)
      assert Enum.all?(Map.keys(device), &is_binary/1)
    end

    test "perform_args processes multi-chunk payload, broadcasts progress and completion, and reconciles once" do
      test_pid = self()
      cameras = Enum.map(1..600, &synthetic_camera/1)
      args = BulkDeviceImportWorker.build_job_args("import-600", cameras, chunk_size: 250)

      broadcast_fn = fn import_id, message ->
        send(test_pid, {:broadcast, import_id, message})
        :ok
      end

      assert :ok =
               BulkDeviceImportWorker.perform_args(args,
                 broadcast_fn: broadcast_fn,
                 upsert_fn: fn _scope, _device -> {:ok, :created, %{}} end,
                 reconcile_fn: fn ->
                   send(test_pid, :worker_reconciled)
                   {:ok, :enqueued}
                 end
               )

      assert_received {:broadcast, "import-600",
                       {:bulk_device_import_progress, "import-600", %{chunk_index: 1, total_chunks: 3, processed: 250}}}

      assert_received {:broadcast, "import-600",
                       {:bulk_device_import_progress, "import-600", %{chunk_index: 2, total_chunks: 3, processed: 500}}}

      assert_received {:broadcast, "import-600",
                       {:bulk_device_import_progress, "import-600",
                        %{chunk_index: 3, total_chunks: 3, processed: 600, percent: 100}}}

      assert_received {:broadcast, "import-600",
                       {:bulk_device_import_completed, "import-600",
                        %{
                          import_id: "import-600",
                          created: 600,
                          updated: 0,
                          failed: 0,
                          chunks: 3,
                          reconcile_enqueued: true
                        }}}

      assert_received :worker_reconciled
      refute_received :worker_reconciled
    end

    test "perform_args broadcasts failure when an unexpected error is raised" do
      test_pid = self()
      args = BulkDeviceImportWorker.build_job_args("import-crash", [synthetic_camera(1)])

      assert {:error, "boom"} =
               BulkDeviceImportWorker.perform_args(args,
                 broadcast_fn: fn import_id, msg ->
                   send(test_pid, {:broadcast, import_id, msg})
                   :ok
                 end,
                 upsert_fn: fn _scope, _device -> raise "boom" end
               )

      assert_received {:broadcast, "import-crash",
                       {:bulk_device_import_failed, "import-crash", %{import_id: "import-crash", error: "boom"}}}
    end
  end
end
