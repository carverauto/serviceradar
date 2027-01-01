defmodule ServiceRadarWebNGWeb.DeviceLive.IndexEvents.DeviceManagement do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias Ash.Error.Forbidden
  alias Ash.Error.Invalid
  alias ServiceRadar.Infrastructure.Partition
  alias ServiceRadarWebNG.Devices.BulkDeviceImporter
  alias ServiceRadarWebNG.Devices.BulkDeviceImportWorker
  alias ServiceRadarWebNG.Devices.CredentialRuleMatchPreview
  alias ServiceRadarWebNG.Devices.ManualDeviceCreator
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DeviceLive.IndexCsvImport

  require Logger

  def handle_event("open_add_device_modal", _params, %{assigns: %{importing: true}} = socket) do
    {:noreply, socket}
  end

  def handle_event("open_add_device_modal", _params, socket) do
    if RBAC.can?(socket.assigns.current_scope, "devices.create") do
      {:noreply,
       socket
       |> unsubscribe_import_progress()
       |> assign_partition_picker()
       |> assign(:show_import_modal, false)
       |> assign(:show_add_device_modal, true)}
    else
      {:noreply, put_flash(socket, :error, "You are not authorized to add devices")}
    end
  end

  def handle_event("close_add_device_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_add_device_modal, false)
     |> assign(:add_device_form, to_form(%{}, as: :device))}
  end

  def handle_event("open_import_modal", params, socket) do
    preset = parse_import_preset(Map.get(params, "preset"))

    if RBAC.can?(socket.assigns.current_scope, "devices.import") do
      {:noreply, open_import_modal_assigns(socket, preset)}
    else
      {:noreply, put_flash(socket, :error, "You are not authorized to import devices")}
    end
  end

  def handle_event("close_import_modal", _params, %{assigns: %{importing: true}} = socket) do
    {:noreply, socket}
  end

  def handle_event("close_import_modal", _params, socket) do
    {:noreply,
     socket
     |> unsubscribe_import_progress()
     |> assign(:show_import_modal, false)
     |> assign(:csv_preview, nil)
     |> assign(:csv_errors, [])
     |> assign(:csv_warnings, [])
     |> assign(:csv_skipped_count, 0)
     |> assign(:import_dry_run, false)
     |> assign(:import_progress, nil)
     |> assign(:import_job_id, nil)
     |> assign(:import_credential_preview, nil)}
  end

  def handle_event("validate_csv", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("toggle_import_dry_run", params, socket) do
    dry_run? = Map.get(params, "dry_run") in ["true", "on", true]
    {:noreply, assign(socket, :import_dry_run, dry_run?)}
  end

  def handle_event("set_import_partition", %{"partition" => partition}, socket) do
    case ManualDeviceCreator.parse_partition(partition) do
      {:ok, ""} ->
        socket =
          socket
          |> assign(import_partition: "default", import_partition_error: nil)
          |> refresh_credential_preview()

        {:noreply, socket}

      {:ok, slug} ->
        socket =
          socket
          |> assign(import_partition: slug, import_partition_error: nil)
          |> refresh_credential_preview()

        {:noreply, socket}

      {:error, _slug} ->
        {:noreply, assign(socket, :import_partition_error, "Use a lowercase slug such as default or lab")}
    end
  end

  def handle_event("preview_csv", _params, socket) do
    if RBAC.can?(socket.assigns.current_scope, "devices.import") do
      preview_csv_upload(socket)
    else
      {:noreply, put_flash(socket, :error, "You are not authorized to import devices")}
    end
  end

  # An import takes tens of seconds when rows need DNS resolution. The button is
  # disabled while it runs, but a guard here is the real protection: without it a
  # double click (or a client that replays the event) starts a second concurrent
  # import of the same file.
  def handle_event("import_csv", _params, %{assigns: %{importing: true}} = socket) do
    {:noreply, socket}
  end

  def handle_event("import_csv", _params, socket) do
    if RBAC.can?(socket.assigns.current_scope, "devices.import") do
      import_csv_preview(socket)
    else
      {:noreply, put_flash(socket, :error, "You are not authorized to import devices")}
    end
  end

  def handle_event("dismiss_import_result", _params, %{assigns: %{importing: true}} = socket) do
    {:noreply, socket}
  end

  def handle_event("dismiss_import_result", _params, socket) do
    # The summary is the only account of what the import did, so it is dismissed
    # explicitly rather than on a timer or a navigation. Clearing it is also when
    # the device list is refreshed, so the operator sees what they just imported.
    {:noreply,
     socket
     |> unsubscribe_import_progress()
     |> assign(:import_result, nil)
     |> assign(:import_progress, nil)
     |> assign(:import_job_id, nil)
     |> assign(:import_dry_run, false)
     |> assign(:import_credential_preview, nil)
     |> assign(:show_import_modal, false)
     |> assign(:csv_preview, nil)
     |> assign(:csv_warnings, [])
     |> assign(:csv_skipped_count, 0)
     |> assign(:csv_errors, [])
     |> push_patch(to: ~p"/devices")}
  end

  def handle_event("validate_device", %{"device" => params}, socket) do
    {:noreply, assign(socket, :add_device_form, to_form(params, as: :device))}
  end

  def handle_event("save_device", %{"device" => params}, socket) do
    if RBAC.can?(socket.assigns.current_scope, "devices.create") do
      save_device(socket, params)
    else
      {:noreply, put_flash(socket, :error, "You are not authorized to add devices")}
    end
  end

  @doc false
  def open_import_modal_from_params(socket, preset) do
    if RBAC.can?(socket.assigns.current_scope, "devices.import") do
      open_import_modal_assigns(socket, preset)
    else
      put_flash(socket, :error, "You are not authorized to import devices")
    end
  end

  defp parse_import_preset("cameras"), do: :cameras
  defp parse_import_preset(_preset), do: :devices

  defp open_import_modal_assigns(%{assigns: %{importing: true}} = socket, _preset) do
    socket
    |> assign(:show_add_device_modal, false)
    |> assign(:show_import_modal, true)
  end

  defp open_import_modal_assigns(socket, preset) do
    socket
    |> unsubscribe_import_progress()
    |> assign_partition_picker()
    |> assign(:show_add_device_modal, false)
    |> assign(:show_import_modal, true)
    |> assign(:import_preset, preset)
    |> assign(:import_dry_run, false)
    |> assign(:import_progress, nil)
    |> assign(:import_job_id, nil)
    |> assign(:import_credential_preview, nil)
    |> assign(:import_result, nil)
    |> assign(:csv_preview, nil)
    |> assign(:csv_errors, [])
    |> assign(:csv_warnings, [])
    |> assign(:csv_skipped_count, 0)
    |> assign(:import_partition_error, nil)
  end

  defp save_device(socket, params) do
    scope = socket.assigns.current_scope

    case IndexCsvImport.create_device(scope, params) do
      {:ok, device} ->
        {:noreply,
         socket
         |> assign(:show_add_device_modal, false)
         |> assign(:add_device_form, to_form(%{}, as: :device))
         |> put_flash(:info, "Device '#{device.hostname || device.ip}' saved successfully.")
         |> push_navigate(to: ~p"/devices/#{device.uid}")}

      {:ok, device, {:hostname_collision, %{hostname: hostname, partition: partition, count: count}}} ->
        {:noreply,
         socket
         |> assign(:show_add_device_modal, false)
         |> assign(:add_device_form, to_form(%{}, as: :device))
         |> put_flash(
           :info,
           "Device '#{device.hostname || device.ip}' saved, but #{count} other live devices in partition '#{partition}' already share hostname '#{hostname}'. No de-duplication task was opened."
         )
         |> push_navigate(to: ~p"/devices/#{device.uid}")}

      {:error, %Invalid{} = error} ->
        Logger.warning("Device create failed with validation error: #{inspect(error)}")
        {:noreply, put_flash(socket, :error, IndexCsvImport.format_device_error(error))}

      {:error, %Forbidden{}} ->
        {:noreply, put_flash(socket, :error, "You are not authorized to add devices")}

      {:error, :already_exists} ->
        {:noreply, put_flash(socket, :error, "A device with this IP address already exists.")}

      {:error, {:hostname_resolution_failed, hostname, reason}} ->
        Logger.warning("Device create failed: unable to resolve hostname #{inspect(hostname)}: #{inspect(reason)}")

        {:noreply, put_flash(socket, :error, "Unable to resolve hostname '#{hostname}' to an IP address.")}

      {:error, {:invalid_partition, slug}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Invalid partition '#{slug}'. Use a lowercase slug such as default or lab."
         )}

      {:error, :missing_device_address} ->
        {:noreply, put_flash(socket, :error, "Provide a hostname that resolves or an IP address.")}

      {:error, :missing_scope} ->
        Logger.error("Device create failed: missing scope for #{inspect(params)}")
        {:noreply, put_flash(socket, :error, "Failed to create device: missing user scope")}

      {:error, reason} ->
        Logger.error("Device create failed: #{inspect(reason)}")
        {:noreply, put_flash(socket, :error, "Failed to create device")}
    end
  end

  defp preview_csv_upload(socket) do
    # uploaded_entries/2 returns {completed, in_progress}, never a bare list.
    # Matching [] / [entry | _] CaseClauseError'd the LiveView on Preview.
    case IndexCsvImport.completed_csv_upload_entry(uploaded_entries(socket, :csv_file)) do
      {:error, :no_file} ->
        {:noreply, assign(socket, :csv_errors, ["No file selected"])}

      {:error, :in_progress} ->
        {:noreply, assign(socket, :csv_errors, ["Wait for the CSV upload to finish before previewing"])}

      {:ok, entry} ->
        result =
          consume_uploaded_entry(socket, entry, fn %{path: path} ->
            {:ok, IndexCsvImport.parse_csv_file_with_skip_count(path)}
          end)

        case result do
          # Parse warnings are kept apart from import errors: the preview still
          # shows the rows that parsed, so a partly-bad file is visibly partial,
          # but a later creation failure must not inherit the warning styling.
          {:ok, devices, warnings, skipped_count} ->
            {:noreply,
             socket
             |> assign(:csv_preview, devices)
             |> assign(:csv_warnings, warnings)
             |> assign(:csv_skipped_count, skipped_count)
             |> assign(:csv_errors, [])
             |> refresh_credential_preview()}

          {:error, errors} ->
            {:noreply,
             socket
             |> assign(:csv_preview, nil)
             |> assign(:csv_warnings, [])
             |> assign(:csv_skipped_count, 0)
             |> assign(:csv_errors, errors)
             |> assign(:import_credential_preview, nil)}
        end
    end
  end

  @doc false
  def apply_import_progress(socket, import_id, progress) do
    if socket.assigns[:import_job_id] == import_id do
      assign(socket, :import_progress, progress)
    else
      socket
    end
  end

  @doc false
  def apply_background_import_completed(socket, import_id, summary) do
    if socket.assigns[:import_job_id] == import_id do
      socket
      |> unsubscribe_import_progress()
      |> finish_import_summary(summary)
    else
      socket
    end
  end

  @doc false
  def apply_background_import_failed(socket, import_id, error) do
    if socket.assigns[:import_job_id] == import_id do
      progress = socket.assigns[:import_progress] || %{}

      socket
      |> unsubscribe_import_progress()
      |> finish_import(
        Map.get(progress, :created, 0),
        Map.get(progress, :updated, 0),
        ["Background import failed: #{error}"],
        %{failed: Map.get(progress, :failed, 0) + 1}
      )
    else
      socket
    end
  end

  # Called from Index.handle_async/3: start_async dispatches to the LiveView
  # module, so the callbacks live there and the state transition lives here.
  #
  # Accepts both BulkDeviceImporter summaries and legacy IndexCsvImport.import_devices/2
  # return tuples.
  def apply_import_result(socket, {:ok, %{created: _, updated: _, errors: _} = summary}) do
    finish_import_summary(socket, summary)
  end

  def apply_import_result(socket, {:ok, {created, updated}}), do: finish_import(socket, created, updated, [], %{})

  def apply_import_result(socket, {:error, %{created: created, updated: updated, errors: errors} = result}),
    do: finish_import(socket, created, updated, errors, result)

  # An unrecognised shape is still a finished import: report it rather than
  # leaving the modal spinning forever.
  def apply_import_result(socket, other),
    do: finish_import(socket, 0, 0, ["Import returned an unexpected result: #{inspect(other)}"], %{})

  def apply_import_failure(socket, reason), do: finish_import(socket, 0, 0, ["Import failed: #{inspect(reason)}"], %{})

  defp finish_import_summary(socket, summary) do
    finish_import(
      socket,
      Map.get(summary, :created, 0),
      Map.get(summary, :updated, 0),
      Map.get(summary, :errors, []),
      summary
    )
  end

  defp finish_import(socket, created, updated, errors, meta) do
    dry_run? = Map.get(meta, :dry_run, false)
    failed = Map.get(meta, :failed) || length(errors)
    skipped_count = socket.assigns[:import_skipped_count] || 0

    summary_text =
      if dry_run? do
        valid = Map.get(meta, :valid, 0)

        "Dry run complete: #{valid} valid device(s), #{failed + skipped_count} error(s)" <>
          group_error_count(meta) <> ". No inventory rows were changed."
      else
        success_summary(created, updated)
      end

    socket =
      if dry_run? do
        socket
      else
        assign(socket, :import_credential_preview, Map.get(meta, :credential_preview))
      end

    socket
    |> assign(:importing, false)
    |> assign(:import_progress, nil)
    |> assign(:import_job_id, nil)
    |> assign(:csv_preview, nil)
    |> assign(:csv_errors, errors)
    |> assign(:import_result, %{
      created: created,
      updated: updated,
      failed: failed,
      errors: errors,
      warnings: Map.get(meta, :warnings, []),
      dry_run: dry_run?,
      reconcile_enqueued: Map.get(meta, :reconcile_enqueued, false),
      chunks: Map.get(meta, :chunks, 1),
      group_errors: Map.get(meta, :group_errors, []),
      summary: summary_text,
      # Verbatim from parse time: each already names its row and reason, and the
      # list already summarises any overflow beyond the reported cap.
      skipped: socket.assigns[:import_skipped] || [],
      skipped_count: skipped_count
    })
  end

  defp group_error_count(meta) do
    case Map.get(meta, :group_failed, 0) do
      0 -> ""
      count -> ", #{count} device group error(s)"
    end
  end

  defp success_summary(0, 0), do: nil

  defp success_summary(created, updated) do
    IndexCsvImport.import_success_message(created, updated)
  end

  defp import_csv_preview(socket) do
    case socket.assigns.csv_preview do
      nil ->
        {:noreply, assign(socket, :csv_errors, ["No CSV data to import. Preview first."])}

      devices when is_list(devices) and devices != [] ->
        scope = socket.assigns.current_scope
        partition = socket.assigns.import_partition || "default"
        dry_run? = socket.assigns[:import_dry_run] == true
        devices = IndexCsvImport.apply_import_partition(devices, partition)
        socket = refresh_credential_preview(socket, devices)

        if IndexCsvImport.background_import?(devices) do
          start_background_import(socket, scope, devices, partition, dry_run?)
        else
          start_inline_async_import(socket, scope, devices, partition, dry_run?)
        end

      _ ->
        {:noreply, assign(socket, :csv_errors, ["No valid devices in CSV"])}
    end
  end

  defp start_background_import(socket, scope, devices, partition, dry_run?) do
    import_id = Ash.UUIDv7.generate()
    total_chunks = length(BulkDeviceImporter.chunk_devices(devices))

    if connected?(socket) do
      _ = BulkDeviceImportWorker.subscribe(import_id)
    end

    requested_by_user_id =
      case scope do
        %{user: %{id: id}} when not is_nil(id) -> to_string(id)
        _ -> nil
      end

    enqueue_opts = [
      import_id: import_id,
      default_partition: partition,
      dry_run: dry_run?,
      reconcile: not dry_run?,
      requested_by_user_id: requested_by_user_id
    ]

    initial_progress = %{
      status: :queued,
      total: length(devices),
      processed: 0,
      created: 0,
      updated: 0,
      failed: 0,
      chunk_index: 0,
      total_chunks: total_chunks,
      percent: 0
    }

    case BulkDeviceImportWorker.enqueue(devices, enqueue_opts) do
      {:ok, ^import_id, _job} ->
        {:noreply,
         socket
         |> assign(:importing, true)
         |> assign(:import_job_id, import_id)
         |> assign(:import_progress, initial_progress)
         |> assign(:import_result, nil)
         |> assign(:csv_errors, [])
         |> assign_import_skipped()}

      {:error, reason} ->
        _ = if connected?(socket), do: BulkDeviceImportWorker.unsubscribe(import_id)
        {:noreply, assign(socket, :csv_errors, ["Failed to enqueue bulk import job: #{inspect(reason)}"])}
    end
  end

  defp start_inline_async_import(socket, scope, devices, partition, dry_run?) do
    {:noreply,
     socket
     |> assign(:importing, true)
     |> assign(:import_progress, nil)
     |> assign(:import_job_id, nil)
     |> assign(:import_result, nil)
     |> assign(:csv_errors, [])
     # The rows dropped while READING the file are reported in the summary, so
     # hold on to them: the old success path cleared them before anyone could
     # read them.
     |> assign_import_skipped()
     |> start_async(:import_devices, fn ->
       {:ok, summary} =
         BulkDeviceImporter.import_chunks(scope, devices,
           default_partition: partition,
           dry_run: dry_run?,
           reconcile: not dry_run?
         )

       {:ok, BulkDeviceImporter.attach_credential_preview(summary, scope, default_partition: partition)}
     end)}
  end

  defp assign_import_skipped(socket) do
    socket
    |> assign(:import_skipped, socket.assigns[:csv_warnings] || [])
    |> assign(:import_skipped_count, socket.assigns[:csv_skipped_count] || 0)
  end

  defp refresh_credential_preview(socket, devices \\ nil) do
    batch = devices || socket.assigns[:csv_preview]

    if is_list(batch) and batch != [] do
      partition = socket.assigns[:import_partition] || "default"

      {:ok, preview} =
        CredentialRuleMatchPreview.preview_batch(
          socket.assigns[:current_scope],
          batch,
          default_partition: partition
        )

      assign(socket, :import_credential_preview, preview)
    else
      assign(socket, :import_credential_preview, nil)
    end
  end

  defp unsubscribe_import_progress(socket) do
    case socket.assigns[:import_job_id] do
      import_id when is_binary(import_id) ->
        if connected?(socket) do
          _ = BulkDeviceImportWorker.unsubscribe(import_id)
        end

        socket

      _ ->
        socket
    end
  end

  defp assign_partition_picker(socket) do
    assign(socket, :import_partition_options, partition_options(socket.assigns.current_scope))
  end

  defp partition_options(scope) do
    partitions =
      try do
        Partition
        |> Ash.Query.for_read(:enabled)
        |> Ash.read!(scope: scope)
      rescue
        _ -> []
      end

    others =
      partitions
      |> Enum.map(fn partition -> {partition.name || partition.slug, partition.slug} end)
      |> Enum.reject(fn {_name, slug} -> slug == "default" end)
      |> Enum.sort_by(&elem(&1, 0))

    [{"Default", "default"} | others]
  end
end
