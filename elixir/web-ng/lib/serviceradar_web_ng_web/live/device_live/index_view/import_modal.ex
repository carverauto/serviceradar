defmodule ServiceRadarWebNGWeb.DeviceLive.IndexView.ImportModal do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNG.Devices.BulkDeviceImporter
  alias ServiceRadarWebNGWeb.DeviceLive.IndexCsvImport
  alias ServiceRadarWebNGWeb.DeviceLive.IndexView.DeviceModal

  # Import CSV Modal Component
  attr(:uploads, :any, required: true)
  attr(:csv_preview, :any, default: nil)
  attr(:csv_errors, :list, default: [])
  attr(:csv_warnings, :list, default: [])
  attr(:importing, :boolean, default: false)
  attr(:import_preset, :atom, default: :devices)
  attr(:import_dry_run, :boolean, default: false)
  attr(:import_progress, :any, default: nil)
  attr(:import_credential_preview, :any, default: nil)
  attr(:import_result, :any, default: nil)
  attr(:import_partition, :string, default: "default")
  attr(:import_partition_error, :string, default: nil)
  attr(:partition_options, :list, default: [{"Default", "default"}])
  attr(:can_create_device, :boolean, default: true)
  attr(:can_import_devices, :boolean, default: true)

  def import_csv_modal(assigns) do
    ~H"""
    <.ui_modal
      id="import_csv_modal"
      size="lg"
      on_cancel="close_import_modal"
      show_close={not @importing}
    >
      <:title>
        {if @import_preset == :cameras, do: "Bulk Import Cameras", else: "Import Devices from CSV"}
      </:title>

      <DeviceModal.modal_mode_tabs
        :if={is_nil(@import_result) and not @importing}
        active_mode={if(@import_preset == :cameras, do: :cameras, else: :devices)}
        can_create_device={@can_create_device}
        can_import_devices={@can_import_devices}
      />

      <p class="text-sm text-sr-muted">
        Upload a CSV file to bulk import cameras or network devices (supports 8,000+ rows in
        bounded background chunks). Rows matching an existing inventory device by UID,
        IP, or IP identifier in the same partition merge tags and metadata; hostname
        matches never merge or restore devices. Matching SRQL credential rules reconcile
        automatically after import.
      </p>

      <!-- Error Display -->
      <div
        :if={@csv_errors != [] and is_nil(@import_result)}
        class={ui_alert_class(variant: "error", class: "my-4")}
      >
        <.icon name="hero-exclamation-circle" class="size-5" />
        <div>
          <div class="font-semibold">Import Error</div>
          <ul class="text-sm list-disc list-inside">
            <%= for error <- @csv_errors do %>
              <li>{error}</li>
            <% end %>
          </ul>
        </div>
      </div>

      <!-- Skipped-row Display -->
      <div
        :if={@csv_warnings != [] and is_nil(@import_result)}
        class={ui_alert_class(variant: "warning", class: "my-4")}
      >
        <.icon name="hero-exclamation-triangle" class="size-5" />
        <div>
          <div class="font-semibold">Skipped Rows</div>
          <ul class="text-sm list-disc list-inside">
            <%= for warning <- @csv_warnings do %>
              <li>{warning}</li>
            <% end %>
          </ul>
        </div>
      </div>

      <!-- CSV Format Guide (collapsed when preview is shown or result is present) -->
      <div
        :if={is_nil(@csv_preview) and is_nil(@import_result)}
        class="my-4 p-4 bg-sr-subtle/60 rounded-lg"
      >
        <h4 class="font-medium text-sm mb-2">CSV Format</h4>
        <p class="text-xs text-sr-muted mb-3">
          Include at least an <span class="font-mono">ip</span>
          or <span class="font-mono">hostname</span>
          column. Camera fleets can include vendor, model, MAC, zone, and tags for SRQL credential rules:
        </p>
        <div class="sr-ui-table-shell">
          <table class={ui_table_class(size: "xs")}>
            <thead>
              <tr>
                <th>Column</th>
                <th>Required</th>
                <th>Description</th>
              </tr>
            </thead>
            <tbody class="text-xs">
              <tr>
                <td class="font-mono">ip</td>
                <td>
                  <.ui_badge size="xs" variant="warning">Either</.ui_badge>
                </td>
                <td>IPv4/IPv6 address (preferred for large camera imports)</td>
              </tr>
              <tr>
                <td class="font-mono">hostname</td>
                <td>
                  <.ui_badge size="xs" variant="warning">Either</.ui_badge>
                </td>
                <td>
                  Device hostname (resolved via DNS when ip is empty; bounded per chunk; never used to match or merge existing devices)
                </td>
              </tr>
              <tr>
                <td class="font-mono">name, mac</td>
                <td>
                  <.ui_badge size="xs" variant="ghost">No</.ui_badge>
                </td>
                <td>Display name and MAC address (e.g. 02:00:00:00:00:10)</td>
              </tr>
              <tr>
                <td class="font-mono">vendor_name, model</td>
                <td>
                  <.ui_badge size="xs" variant="ghost">No</.ui_badge>
                </td>
                <td>Hardware vendor and model (e.g. Axis, Camera Model A)</td>
              </tr>
              <tr>
                <td class="font-mono">type</td>
                <td>
                  <.ui_badge size="xs" variant="ghost">No</.ui_badge>
                </td>
                <td>Device type (camera, IOT, server, router, switch, firewall, etc.)</td>
              </tr>
              <tr>
                <td class="font-mono">zone, partition</td>
                <td>
                  <.ui_badge size="xs" variant="ghost">No</.ui_badge>
                </td>
                <td>
                  Site/zone label and network partition slug (overrides selector below when present)
                </td>
              </tr>
              <tr>
                <td class="font-mono">tags</td>
                <td>
                  <.ui_badge size="xs" variant="ghost">No</.ui_badge>
                </td>
                <td>Pipe-separated tags (vendor=axis|role=camera|site=site-alpha)</td>
              </tr>
              <tr>
                <td class="font-mono">device_groups</td>
                <td>
                  <.ui_badge size="xs" variant="ghost">No</.ui_badge>
                </td>
                <td>
                  Existing device groups to add the device to, separated by ; with / between
                  levels (Region West / Site 12; Entrance cameras). Needs permission to assign
                  device groups.
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>

      <.form
        :if={is_nil(@import_result)}
        for={%{}}
        id="import-partition-form"
        phx-change="set_import_partition"
        class="my-4 space-y-1.5"
      >
        <label class="flex items-center justify-between gap-2">
          <span class="text-sm font-medium text-sr-ink">Import into partition</span>
          <span class="text-xs text-sr-muted">Used when a row has no partition column</span>
        </label>
        <input
          type="text"
          name="partition"
          value={@import_partition}
          list="import-partition-slugs"
          class={ui_field_class()}
          placeholder="default"
          autocomplete="off"
          disabled={@importing}
        />
        <datalist id="import-partition-slugs">
          <%= for {name, slug} <- @partition_options do %>
            <option value={slug}>{name}</option>
          <% end %>
        </datalist>
        <p :if={@import_partition_error} class="text-xs text-error">{@import_partition_error}</p>
      </.form>

      <!-- File Upload -->
      <.form
        :if={is_nil(@import_result)}
        for={%{}}
        phx-change="validate_csv"
        phx-submit="preview_csv"
        class="space-y-4"
      >
        <div class="flex flex-col gap-1.5">
          <label class="flex items-center justify-between gap-2">
            <span class="text-sm font-medium text-sr-ink">Upload CSV File</span>
            <span class="text-xs text-sr-muted">Max 10MB</span>
          </label>
          <.live_file_input
            upload={@uploads.csv_file}
            class={
              ui_field_class(
                class:
                  "w-full file:mr-3 file:rounded-sr-control file:border-0 file:bg-sr-subtle file:px-3 file:py-1.5 file:text-sm file:font-semibold file:text-sr-ink"
              )
            }
          />
          <%= for entry <- @uploads.csv_file.entries do %>
            <div class="mt-2 flex items-center gap-2 text-sm">
              <.icon name="hero-document-text" class="size-4 text-sr-brand" />
              <span>{entry.client_name}</span>
              <span class="text-sr-muted">
                ({Float.round(entry.client_size / 1024, 1)} KB)
              </span>
              <%= for err <- upload_errors(@uploads.csv_file, entry) do %>
                <span class="text-error text-xs">{error_to_string(err)}</span>
              <% end %>
            </div>
          <% end %>
        </div>

        <div :if={is_nil(@csv_preview) and is_nil(@import_result)} class="flex justify-end">
          <.ui_button
            type="submit"
            variant="outline"
            size="sm"
            disabled={@uploads.csv_file.entries == []}
          >
            <.icon name="hero-eye" class="size-4" /> Preview
          </.ui_button>
        </div>
      </.form>

      <!-- Live Background Chunked Import Progress -->
      <div
        :if={@importing and is_map(@import_progress)}
        id="import-progress-panel"
        class="mt-4 space-y-2 rounded-lg border border-sr-hairline bg-sr-subtle/40 p-3"
        role="status"
        aria-live="polite"
      >
        <div class="flex flex-wrap items-center justify-between gap-2 text-xs">
          <span class="font-medium text-sr-ink">
            {progress_status_label(@import_progress)}
          </span>
          <span class="font-mono text-sr-muted">
            {@import_progress.processed} / {@import_progress.total} ({@import_progress.percent}%)
          </span>
        </div>
        <div
          class="h-2 w-full overflow-hidden rounded-full bg-sr-subtle"
          role="progressbar"
          aria-valuenow={@import_progress.percent}
          aria-valuemin="0"
          aria-valuemax="100"
        >
          <div
            class="h-full rounded-full bg-sr-brand transition-all duration-200"
            style={"width: #{@import_progress.percent}%"}
          >
          </div>
        </div>
        <div class="flex flex-wrap items-center gap-3 text-xs text-sr-muted">
          <span>Chunk {@import_progress.chunk_index} / {@import_progress.total_chunks}</span>
          <span>Created: {@import_progress.created}</span>
          <span>Updated: {@import_progress.updated}</span>
          <span>Failed: {@import_progress.failed}</span>
        </div>
      </div>

      <!-- Preview Table -->
      <div :if={is_list(@csv_preview) and @csv_preview != []} class="mt-4 space-y-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h4 class="font-medium text-sm">
            Preview ({length(@csv_preview)} device(s))
          </h4>
          <div class="flex flex-wrap items-center gap-2">
            <.ui_badge
              :if={IndexCsvImport.background_import?(@csv_preview)}
              id="import-background-mode-badge"
              size="sm"
              variant="info"
            >
              Background chunked ({chunk_count(@csv_preview)} chunks)
            </.ui_badge>
            <.ui_badge size="sm" variant="success">Ready to import</.ui_badge>
          </div>
        </div>

        <.credential_rule_preview_panel
          :if={is_map(@import_credential_preview)}
          preview={@import_credential_preview}
        />

        <.form
          for={%{}}
          id="import-dry-run-form"
          phx-change="toggle_import_dry_run"
          class="flex items-center gap-2 text-xs text-sr-ink"
        >
          <input
            id="import-dry-run-toggle"
            type="checkbox"
            name="dry_run"
            value="true"
            checked={@import_dry_run}
            disabled={@importing}
            class="checkbox checkbox-xs"
          />
          <label for="import-dry-run-toggle">
            Dry run only (validate rows and preview credential rules without writing to inventory)
          </label>
        </.form>

        <div class="sr-ui-table-shell">
          <table class={ui_table_class(size: "xs")}>
            <thead>
              <tr class="bg-sr-subtle">
                <th>Hostname</th>
                <th>IP</th>
                <th>Vendor / Model</th>
                <th>Zone / Partition</th>
                <th>Type</th>
                <th>Tags</th>
              </tr>
            </thead>
            <tbody>
              <%= for device <- Enum.take(@csv_preview, 20) do %>
                <tr class="hover:bg-sr-subtle/60">
                  <td class="font-mono text-xs">{device.hostname}</td>
                  <td class="font-mono text-xs">{device.ip}</td>
                  <td class="text-xs">{vendor_model_label(device)}</td>
                  <td class="font-mono text-xs">
                    {zone_partition_label(device, @import_partition)}
                  </td>
                  <td class="text-xs">{device.type}</td>
                  <td class="text-xs">{Enum.join(device.tags || [], ", ")}</td>
                </tr>
              <% end %>
              <%= if length(@csv_preview) > 20 do %>
                <tr>
                  <td colspan="6" class="text-center text-xs text-sr-muted py-2">
                    ... and {length(@csv_preview) - 20} more
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      </div>

      <div
        :if={is_nil(@import_result)}
        class="mt-4 flex flex-wrap items-center gap-4 text-xs text-sr-muted"
      >
        <div class="flex items-center gap-1.5">
          <.icon name="hero-arrow-down-tray" class="size-4" />
          <a
            id="download-camera-csv-template"
            href={IndexCsvImport.camera_csv_template_data_uri()}
            class="font-medium text-sr-brand hover:underline"
            download="cameras-template.csv"
          >
            Download Camera CSV template
          </a>
        </div>
        <div class="flex items-center gap-1.5">
          <.icon name="hero-arrow-down-tray" class="size-4" />
          <a
            id="download-device-csv-template"
            href={IndexCsvImport.device_csv_template_data_uri()}
            class="text-sr-brand hover:underline"
            download="devices-template.csv"
          >
            Download Device CSV template
          </a>
        </div>
      </div>

      <!-- Result summary. Shown once the import has finished, and dismissed only
           explicitly: this is the sole account of what the import did, and the
           old success path flashed a count and navigated away. -->
      <div :if={is_map(@import_result)} class="mt-4 space-y-3" role="status" aria-live="polite">
        <div class="flex flex-wrap items-center gap-2">
          <h4 class="font-medium text-sm">Import finished</h4>
          <.ui_badge
            id="import-outcome-badge"
            size="sm"
            variant={outcome_variant(import_outcome_label(@import_result))}
          >
            {import_outcome_label(@import_result)}
          </.ui_badge>
          <.ui_badge
            :if={Map.get(@import_result, :reconcile_enqueued)}
            id="import-reconcile-enqueued-badge"
            size="sm"
            variant="info"
          >
            Credential rule reconcile enqueued
          </.ui_badge>
        </div>

        <p :if={is_binary(@import_result[:summary])} class="text-sm">
          {@import_result.summary}
        </p>

        <div class="grid grid-cols-2 gap-2 sm:grid-cols-4">
          <div class="rounded border border-sr-hairline p-2">
            <div class="text-xs text-sr-muted">Created</div>
            <div class="text-lg font-semibold">{@import_result.created}</div>
          </div>
          <div class="rounded border border-sr-hairline p-2">
            <div class="text-xs text-sr-muted">Updated</div>
            <div class="text-lg font-semibold">{@import_result.updated}</div>
          </div>
          <div class="rounded border border-sr-hairline p-2">
            <div class="text-xs text-sr-muted">Failed</div>
            <div class="text-lg font-semibold">{@import_result.failed}</div>
          </div>
          <div class="rounded border border-sr-hairline p-2">
            <div class="text-xs text-sr-muted">Skipped while reading</div>
            <div class="text-lg font-semibold">{@import_result.skipped_count}</div>
          </div>
        </div>

        <.credential_rule_preview_panel
          :if={is_map(@import_credential_preview)}
          preview={@import_credential_preview}
        />

        <div :if={@import_result.errors != []}>
          <h5 class="text-xs font-medium text-sr-muted mb-1">Failures</h5>
          <ul class="list-disc pl-5 text-sm space-y-0.5">
            <li :for={error <- @import_result.errors}>{error}</li>
          </ul>
        </div>

        <div :if={@import_result[:warnings] not in [nil, []]} id="import-warnings">
          <h5 class="text-xs font-medium text-sr-muted mb-1">Warnings</h5>
          <ul class="list-disc pl-5 text-sm space-y-0.5">
            <li :for={warning <- @import_result.warnings}>{warning}</li>
          </ul>
        </div>

        <div :if={@import_result[:group_errors] not in [nil, []]} id="import-group-errors">
          <h5 class="text-xs font-medium text-sr-muted mb-1">
            {if @import_result[:dry_run],
              do: "Device group validation errors",
              else: "Imported, but device groups not applied"}
          </h5>
          <ul class="list-disc pl-5 text-sm space-y-0.5">
            <li :for={error <- @import_result.group_errors}>{error}</li>
          </ul>
        </div>

        <div :if={@import_result.skipped != []}>
          <h5 class="text-xs font-medium text-sr-muted mb-1">
            Rows skipped while reading the file
          </h5>
          <ul class="list-disc pl-5 text-sm space-y-0.5">
            <li :for={warning <- @import_result.skipped}>{warning}</li>
          </ul>
        </div>
      </div>

      <div class="flex flex-wrap items-center justify-end gap-2 pt-1">
        <.ui_button
          :if={is_map(@import_result)}
          type="button"
          variant="primary"
          phx-click="dismiss_import_result"
        >
          Done
        </.ui_button>
        <.ui_button
          :if={is_nil(@import_result)}
          type="button"
          variant="ghost"
          phx-click="close_import_modal"
          disabled={@importing}
        >
          Cancel
        </.ui_button>
        <.ui_button
          :if={is_list(@csv_preview) and @csv_preview != []}
          type="button"
          variant="primary"
          phx-click="import_csv"
          disabled={@importing}
        >
          <%= if @importing do %>
            <.icon name="hero-arrow-path" class="size-4 animate-spin" /> Importing…
          <% else %>
            <.icon name="hero-arrow-up-tray" class="size-4" />
            {import_action_label(@import_dry_run, length(@csv_preview))}
          <% end %>
        </.ui_button>
        <.ui_button
          :if={is_nil(@csv_preview) and is_nil(@import_result)}
          navigate={~p"/settings/networks"}
          variant="outline"
        >
          <.icon name="hero-signal" class="size-4" /> Use Network Discovery
        </.ui_button>
      </div>
    </.ui_modal>
    """
  end

  attr(:preview, :map, required: true)

  defp credential_rule_preview_panel(assigns) do
    ~H"""
    <div
      :if={@preview.authorized}
      id="import-credential-rule-preview"
      class="rounded-lg border border-sr-hairline bg-sr-subtle/40 p-3 space-y-2"
    >
      <%= if @preview.matched_rules != [] do %>
        <div class="flex flex-wrap items-center justify-between gap-2">
          <div class="flex items-center gap-2 text-xs font-medium text-sr-ink">
            <.icon name="hero-key" class="size-4 text-sr-brand" />
            <span>
              SRQL Credential Rules: {length(@preview.matched_rules)} matching rule(s)
              ({@preview.matched_device_count} / {@preview.total_devices} device(s) covered)
            </span>
          </div>
          <.link
            :if={@preview.unmatched_device_count > 0}
            navigate={@preview.new_rule_path}
            class="text-xs font-medium text-sr-brand hover:underline"
          >
            Create rule for unmatched devices
          </.link>
        </div>
        <ul class="space-y-1 text-xs">
          <li
            :for={rule <- Enum.take(@preview.matched_rules, 5)}
            class="flex flex-wrap items-center justify-between gap-2 rounded bg-sr-surface px-2.5 py-1.5 border border-sr-hairline"
          >
            <div class="min-w-0">
              <span class="font-medium text-sr-ink">{rule.name}</span>
              <span class="text-sr-muted"> · {rule.provider} ({rule.scope_type}: {rule.scope_value})</span>
              <div class="font-mono text-[11px] text-sr-muted truncate">{rule.target_query}</div>
            </div>
            <.ui_badge size="xs" variant="success">{rule.matched_count} matched</.ui_badge>
          </li>
        </ul>
      <% else %>
        <div
          id="import-unmatched-credential-rules"
          class="flex flex-wrap items-start justify-between gap-3"
        >
          <div class="space-y-1 text-xs">
            <div class="flex items-center gap-1.5 font-medium text-sr-ink">
              <.icon name="hero-exclamation-triangle" class="size-4 text-warning" />
              <span>0 matching credential rules</span>
            </div>
            <p class="text-sr-muted">
              No active SRQL credential rules match this batch yet. Create one so edge agents
              automatically discover and collect telemetry from these devices:
            </p>
            <code class="block rounded bg-sr-surface px-2 py-1 font-mono text-[11px] text-sr-ink border border-sr-hairline">
              {@preview.suggested_target_query}
            </code>
          </div>
          <.ui_button
            id="create-matching-credential-rule-link"
            navigate={@preview.new_rule_path}
            variant="outline"
            size="xs"
          >
            <.icon name="hero-plus" class="size-3.5" /> Create Matching Rule
          </.ui_button>
        </div>
      <% end %>
    </div>
    """
  end

  defp import_action_label(true, count), do: "Validate #{count} Device(s) (Dry Run)"
  defp import_action_label(false, count), do: "Import #{count} Device(s)"

  defp progress_status_label(%{status: :queued}), do: "Queued background import job…"
  defp progress_status_label(_progress), do: "Importing devices in background chunks…"

  defp chunk_count(devices) when is_list(devices) do
    length(BulkDeviceImporter.chunk_devices(devices))
  end

  defp vendor_model_label(device) do
    [Map.get(device, :vendor_name), Map.get(device, :model)]
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.join(" / ")
  end

  defp zone_partition_label(device, default_partition) do
    partition = preview_partition(Map.get(device, :partition), default_partition)

    case Map.get(device, :zone) do
      zone when is_binary(zone) and zone != "" -> "#{zone} (#{partition})"
      _ -> partition
    end
  end

  # The badge must not read "success" when rows failed. Counts stay in the tiles;
  # this is only the one-word verdict beside the heading.
  defp import_outcome_label(%{dry_run: true, group_errors: [_ | _]}), do: "Dry run found errors"
  defp import_outcome_label(%{dry_run: true, failed: 0, skipped_count: 0}), do: "Dry run passed"
  defp import_outcome_label(%{dry_run: true}), do: "Dry run found errors"

  defp import_outcome_label(%{failed: failed, skipped_count: skipped}) when failed + skipped > 0,
    do: "Completed with errors"

  defp import_outcome_label(%{group_errors: [_ | _]}), do: "Completed with errors"
  defp import_outcome_label(%{warnings: [_ | _]}), do: "Completed with warnings"
  defp import_outcome_label(_result), do: "Success"

  defp outcome_variant(label) when label in ["Success", "Dry run passed"], do: "success"
  defp outcome_variant(_label), do: "warning"

  defp preview_partition(value, _default) when is_binary(value) and value != "", do: value
  defp preview_partition(_value, default), do: default || "default"

  defp error_to_string(:too_large), do: "File is too large (max 10MB)"
  defp error_to_string(:not_accepted), do: "Invalid file type (only .csv allowed)"
  defp error_to_string(:too_many_files), do: "Only one file allowed"
  defp error_to_string(err), do: inspect(err)
end
