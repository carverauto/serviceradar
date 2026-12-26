defmodule ServiceRadarWebNGWeb.DeviceLive.IndexImportProgressTest do
  @moduledoc """
  What the operator is told while a device CSV import runs, and after it finishes.

  Before this, `import_devices/2` was called synchronously inside `handle_event`,
  so the LiveView could not render a pending state at all — the screen was
  indistinguishable from a hang — and a success closed the modal behind a
  transient flash carrying only two counts.
  """

  use ExUnit.Case, async: true

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNGWeb.DeviceLive.Index
  alias ServiceRadarWebNGWeb.DeviceLive.IndexEvents.DeviceManagement

  @moduletag :db_free

  defp importing_socket(overrides \\ %{}) do
    base = %{
      importing: true,
      import_result: nil,
      import_skipped: [],
      csv_preview: [%{"hostname" => "a"}],
      csv_errors: [],
      csv_warnings: [],
      show_import_modal: true
    }

    Enum.reduce(Map.merge(base, overrides), %Socket{}, fn {key, value}, socket ->
      Phoenix.Component.assign(socket, key, value)
    end)
  end

  describe "a finished import reports what it did" do
    test "a wholly successful import reports created and updated, and keeps the modal open" do
      {:noreply, socket} =
        Index.handle_async(:import_devices, {:ok, {:ok, {12, 3}}}, importing_socket())

      refute socket.assigns.importing, "the pending state must clear"

      result = socket.assigns.import_result
      assert result.created == 12
      assert result.updated == 3
      assert result.failed == 0
      assert result.errors == []
      assert is_binary(result.summary)

      # The old success path closed the modal and patched to /devices, which is
      # what discarded the account of the import.
      assert socket.assigns.show_import_modal,
             "the summary must survive until the operator dismisses it"
    end

    test "a partial import reports the counts alongside the identified failures" do
      failure = {:error, %{created: 5, updated: 1, errors: ["Row 7: ip is invalid", "Row 9: duplicate"]}}

      {:noreply, socket} =
        Index.handle_async(:import_devices, {:ok, failure}, importing_socket())

      result = socket.assigns.import_result
      assert result.created == 5
      assert result.updated == 1
      assert result.failed == 2
      # Identified, not merely counted.
      assert result.errors == ["Row 7: ip is invalid", "Row 9: duplicate"]
      refute socket.assigns.importing
    end

    test "a row imported without its device groups counts as imported, not failed" do
      result =
        {:ok,
         %{
           created: 1,
           updated: 0,
           failed: 0,
           errors: [],
           group_errors: ["Row 2: no such group: Nowhere"],
           group_failed: 1
         }}

      {:noreply, socket} = Index.handle_async(:import_devices, {:ok, result}, importing_socket())

      result = socket.assigns.import_result
      assert result.created == 1
      assert result.failed == 0
      assert result.group_errors == ["Row 2: no such group: Nowhere"]
    end

    test "rows skipped while reading the file are reported with their reasons" do
      skipped = ["Row 4 skipped: missing hostname and ip", "... and 2 more row(s) skipped"]

      {:noreply, socket} =
        Index.handle_async(
          :import_devices,
          {:ok, {:ok, {1, 0}}},
          importing_socket(%{import_skipped: skipped})
        )

      result = socket.assigns.import_result
      assert result.skipped == skipped

      # A skipped row is not an imported one.
      assert result.created == 1
      assert result.updated == 0
    end

    test "an unrecognised result is reported as a failure rather than spinning forever" do
      {:noreply, socket} =
        Index.handle_async(:import_devices, {:ok, :something_else}, importing_socket())

      refute socket.assigns.importing
      assert socket.assigns.import_result.failed == 1
      assert [message] = socket.assigns.import_result.errors
      assert message =~ "unexpected result"
    end
  end

  describe "an import that fails outright" do
    test "a crashed import clears the pending state and reports the failure" do
      # There was no such path before: the work was synchronous, so a crash took
      # the whole LiveView down instead of being reportable.
      {:noreply, socket} =
        Index.handle_async(:import_devices, {:exit, {:shutdown, :killed}}, importing_socket())

      refute socket.assigns.importing, "a crash must not leave the UI claiming progress"
      assert socket.assigns.import_result.failed == 1
      assert [message] = socket.assigns.import_result.errors
      assert message =~ "Import failed"
    end
  end

  describe "re-entry" do
    test "a second import_csv while one is running starts no second import" do
      socket = importing_socket()

      # Returns the socket untouched: no new task, no state change. Without this,
      # a double click runs the whole import twice against the same file.
      assert {:noreply, ^socket} = DeviceManagement.handle_event("import_csv", %{}, socket)
    end
  end

  describe "dismissal" do
    test "dismissing clears the import state so the next import starts clean" do
      socket =
        importing_socket(%{
          importing: false,
          import_result: %{created: 1, updated: 0, failed: 0, errors: [], skipped: [], summary: "ok"}
        })

      {:noreply, socket} = DeviceManagement.handle_event("dismiss_import_result", %{}, socket)

      assert is_nil(socket.assigns.import_result)
      refute socket.assigns.show_import_modal
      assert socket.assigns.csv_errors == []
    end
  end

  describe "background chunked Oban import progress and dry-run toggle" do
    test "tracks progress and completion for the active import_id and ignores unrelated import_ids" do
      socket =
        importing_socket(%{
          import_job_id: "job-abc",
          import_progress: %{
            status: :queued,
            total: 1_000,
            processed: 0,
            created: 0,
            updated: 0,
            failed: 0,
            chunk_index: 0,
            total_chunks: 4,
            percent: 0
          }
        })

      # Unrelated job_id must be ignored.
      {:noreply, unchanged} =
        Index.handle_info({:bulk_device_import_progress, "job-other", %{percent: 50}}, socket)

      assert unchanged.assigns.import_progress.percent == 0

      progress = %{
        status: :running,
        total: 1_000,
        processed: 500,
        created: 450,
        updated: 50,
        failed: 0,
        chunk_index: 2,
        total_chunks: 4,
        percent: 50
      }

      {:noreply, updated_socket} =
        Index.handle_info({:bulk_device_import_progress, "job-abc", progress}, socket)

      assert updated_socket.assigns.import_progress.percent == 50
      assert updated_socket.assigns.import_progress.chunk_index == 2

      summary = %{
        import_id: "job-abc",
        dry_run: false,
        total: 1_000,
        processed: 1_000,
        valid: 1_000,
        invalid: 0,
        created: 900,
        updated: 100,
        failed: 0,
        chunks: 4,
        errors: [],
        reconcile_enqueued: true
      }

      {:noreply, finished_socket} =
        Index.handle_info({:bulk_device_import_completed, "job-abc", summary}, updated_socket)

      refute finished_socket.assigns.importing
      assert is_nil(finished_socket.assigns.import_job_id)
      assert is_nil(finished_socket.assigns.import_progress)
      assert finished_socket.assigns.import_result.created == 900
      assert finished_socket.assigns.import_result.updated == 100
      assert finished_socket.assigns.import_result.reconcile_enqueued == true
    end

    test "toggle_import_dry_run updates import_dry_run assign and dry-run summary reports no writes" do
      socket = importing_socket(%{importing: false, import_dry_run: false})
      {:noreply, enabled} = DeviceManagement.handle_event("toggle_import_dry_run", %{"dry_run" => "true"}, socket)
      assert enabled.assigns.import_dry_run == true

      {:noreply, disabled} = DeviceManagement.handle_event("toggle_import_dry_run", %{}, enabled)
      assert disabled.assigns.import_dry_run == false

      dry_summary = %{
        dry_run: true,
        valid: 5,
        invalid: 1,
        created: 0,
        updated: 0,
        failed: 1,
        errors: ["Row 3: invalid ip '192.0.2.999'"],
        chunks: 1,
        reconcile_enqueued: false
      }

      {:noreply, result_socket} =
        Index.handle_async(:import_devices, {:ok, {:ok, dry_summary}}, importing_socket())

      assert result_socket.assigns.import_result.dry_run == true
      assert result_socket.assigns.import_result.summary =~ "Dry run complete: 5 valid device(s)"
      assert result_socket.assigns.import_result.reconcile_enqueued == false
    end

    test "closing the modal while a background import runs keeps the job tracked" do
      socket = importing_socket(%{import_job_id: "job-running", import_progress: %{created: 10, updated: 0, failed: 0}})

      {:noreply, after_close} = DeviceManagement.handle_event("close_import_modal", %{}, socket)

      assert after_close.assigns.importing
      assert after_close.assigns.import_job_id == "job-running"
      assert after_close.assigns.show_import_modal

      {:noreply, finished} =
        Index.handle_info(
          {:bulk_device_import_completed, "job-running",
           %{created: 10, updated: 0, failed: 0, errors: [], dry_run: false}},
          after_close
        )

      refute finished.assigns.importing
      assert finished.assigns.import_result.created == 10
    end

    test "a background failure reports the rows earlier chunks already committed" do
      socket =
        importing_socket(%{
          import_job_id: "job-crash",
          import_progress: %{status: :running, created: 250, updated: 50, failed: 3, processed: 303}
        })

      {:noreply, failed} =
        Index.handle_info({:bulk_device_import_failed, "job-crash", %{import_id: "job-crash", error: "boom"}}, socket)

      refute failed.assigns.importing
      assert failed.assigns.import_result.created == 250
      assert failed.assigns.import_result.updated == 50
      assert failed.assigns.import_result.failed == 4
      assert ["Background import failed: boom"] = failed.assigns.import_result.errors
    end

    test "a dry run counts rows rejected while reading the file as errors" do
      dry_summary = %{dry_run: true, valid: 1, invalid: 0, created: 0, updated: 0, failed: 0, errors: [], chunks: 1}

      {:noreply, socket} =
        Index.handle_async(
          :import_devices,
          {:ok, {:ok, dry_summary}},
          importing_socket(%{import_skipped: ["Row 3 skipped: needs a hostname or an ip"], import_skipped_count: 14})
        )

      assert socket.assigns.import_result.skipped_count == 14
      assert socket.assigns.import_result.summary =~ "1 valid device(s), 14 error(s)"
    end

    test "a dry run reports every device group failure, not only the messages kept" do
      dry_summary = %{
        dry_run: true,
        valid: 3,
        created: 0,
        updated: 0,
        failed: 0,
        errors: [],
        group_errors: ["Row 2: no such group: Nowhere", "... and 2 more error(s)"],
        group_failed: 3
      }

      {:noreply, inline} = Index.handle_async(:import_devices, {:ok, {:ok, dry_summary}}, importing_socket())
      assert inline.assigns.import_result.summary =~ "0 error(s), 3 device group error(s)."

      {:noreply, background} =
        Index.handle_info(
          {:bulk_device_import_completed, "job-groups", dry_summary},
          importing_socket(%{import_job_id: "job-groups"})
        )

      assert background.assigns.import_result.summary =~ "0 error(s), 3 device group error(s)."
    end

    test "preserves hostname collision warnings in import_result" do
      warning =
        "Row 2: 2 other live devices in partition 'default' already share hostname 'dup.example.com'; no de-duplication task was opened"

      summary = %{created: 1, updated: 0, failed: 0, errors: [], warnings: [warning]}

      {:noreply, socket} = Index.handle_async(:import_devices, {:ok, {:ok, summary}}, importing_socket())
      assert socket.assigns.import_result.warnings == [warning]
      assert socket.assigns.import_result.failed == 0
    end

    test "preserves hostname collision warnings when the batch also has row errors" do
      warning =
        "Row 2: 2 other live devices in partition 'default' already share hostname 'dup.example.com'; no de-duplication task was opened"

      error = "Row 3: invalid IP address"
      result = %{created: 1, updated: 0, errors: [error], warnings: [warning]}

      {:noreply, socket} = Index.handle_async(:import_devices, {:ok, {:error, result}}, importing_socket())
      assert socket.assigns.import_result.warnings == [warning]
      assert socket.assigns.import_result.errors == [error]
      assert socket.assigns.import_result.failed == 1
    end
  end
end
