defmodule ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive do
  @moduledoc """
  Structured editor for filesystem-backed device enrichment rules.
  """
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.Events
  alias ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.Fields
  alias ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.RuleFiles
  alias ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.Rules
  alias ServiceRadarWebNGWeb.Settings.Shell

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    if Rules.can_manage?(scope) do
      rules_dir = Rules.rules_dir()
      files = RuleFiles.list_rule_files(rules_dir)

      socket =
        socket
        |> assign(:page_title, "Device Enrichment Rules")
        |> assign(:current_path, "/settings/networks/device-enrichment")
        |> assign(:rules_dir, rules_dir)
        |> assign(:rule_files, files)
        |> assign(:selected_file, nil)
        |> assign(:selected_file_source, nil)
        |> assign(:selected_file_state, nil)
        |> assign(:selected_file_mtime, nil)
        |> assign(:rules, [])
        |> assign(:show_new_file_modal, false)
        |> assign(:show_import_modal, false)
        |> assign(:show_export_modal, false)
        |> assign(:export_yaml, "")
        |> assign(:show_rule_editor, false)
        |> assign(:show_discard_rule_modal, false)
        |> assign(:editing_index, nil)
        |> assign(:rule_form_dirty, false)
        |> assign(
          :simulation_form,
          to_form(%{"payload" => Fields.default_simulation_payload()}, as: :simulation)
        )
        |> assign(:simulation_result, nil)
        |> assign(:new_file_form, to_form(%{"file_name" => ""}, as: :new_file))
        |> assign(:import_form, to_form(%{"yaml" => ""}, as: :import))
        |> assign(:rule_form, to_form(Fields.default_rule_form(), as: :rule))

      {:ok, socket}
    else
      {:ok,
       socket
       |> put_flash(:error, "Not authorized to manage device enrichment rules")
       |> push_navigate(to: ~p"/settings/profile")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <Shell.settings_chrome
        current_path={@current_path}
        current_scope={@current_scope}
        active_view={@settings_active_view}
        active_category={@settings_active_category}
        breadcrumbs={@settings_breadcrumbs}
        nav_tree={@settings_nav_tree}
        palette={@settings_palette}
        stats={@settings_stats}
      >
        <div class="space-y-2">
          <h1 class="text-2xl font-semibold">Device Enrichment Rules</h1>
          <p class="text-sm opacity-70">
            Typed editor for <code>{@rules_dir}</code>. No raw YAML editing.
          </p>
        </div>

        <div class={ui_alert_class(variant: "info", class: "text-sm")}>
          <div class="flex flex-col md:flex-row md:items-center md:justify-between gap-2 w-full">
            <span>Changes are written to rule files. Use Apply Now to reload core rule cache.</span>
            <.ui_button phx-click="apply_now" id="apply-now" size="xs" variant="primary">
              Apply Now
            </.ui_button>
          </div>
        </div>

        <div class="grid grid-cols-1 lg:grid-cols-3 gap-4">
          <div class="sr-ui-card bg-sr-surface border border-sr-line">
            <div class="sr-ui-card-body">
              <div class="flex items-center justify-between">
                <h2 class="sr-ui-card-title text-base">Rule Files</h2>
                <div class="flex flex-wrap items-center justify-end gap-1.5">
                  <.ui_button
                    phx-click="open_import_yaml"
                    id="open-import-yaml"
                    disabled={is_nil(@selected_file)}
                    size="xs"
                    variant="outline"
                    class="text-[11px] leading-none whitespace-nowrap"
                  >
                    Import YAML
                  </.ui_button>
                  <.ui_button
                    phx-click="open_export_yaml"
                    id="open-export-yaml"
                    disabled={is_nil(@selected_file)}
                    size="xs"
                    variant="outline"
                    class="text-[11px] leading-none whitespace-nowrap"
                  >
                    Export YAML
                  </.ui_button>
                  <.ui_button
                    phx-click="open_new_file"
                    id="open-new-file"
                    size="xs"
                    variant="primary"
                    class="text-[11px] leading-none whitespace-nowrap"
                  >
                    New File
                  </.ui_button>
                </div>
              </div>
              <div class="space-y-2">
                <%= for file <- @rule_files do %>
                  <div class="flex items-center gap-2">
                    <.ui_button
                      type="button"
                      size="sm"
                      class="flex-1 justify-start"
                      variant={if(@selected_file == file.name, do: "primary", else: "ghost")}
                      active={@selected_file == file.name}
                      phx-click="select_file"
                      phx-value-file={file.name}
                    >
                      <span>{file.name}</span>
                      <.ui_badge
                        :if={file.source == :builtin}
                        size="xs"
                        variant="ghost"
                        class="ml-auto"
                      >
                        built-in
                      </.ui_badge>
                      <.ui_badge
                        :if={file.source == :override and file.state == :inactive}
                        size="xs"
                        variant="warning"
                        class="ml-auto"
                      >
                        inactive
                      </.ui_badge>
                    </.ui_button>
                    <.ui_button
                      :if={file.source == :override and file.state == :active}
                      phx-click="deactivate_file"
                      phx-value-file={file.name}
                      size="xs"
                      variant="outline"
                    >
                      Deactivate
                    </.ui_button>
                    <.ui_button
                      :if={file.source == :override and file.state == :inactive}
                      phx-click="activate_file"
                      phx-value-file={file.name}
                      size="xs"
                      variant="outline"
                    >
                      Activate
                    </.ui_button>
                    <.ui_button
                      :if={file.source == :override}
                      phx-click="delete_file"
                      phx-value-file={file.name}
                      data-confirm={"Delete #{file.name}?"}
                      size="xs"
                      variant="outline"
                    >
                      Delete
                    </.ui_button>
                  </div>
                <% end %>
                <p :if={@rule_files == []} class="text-sm opacity-60">No rule files found.</p>
              </div>
            </div>
          </div>

          <div class="sr-ui-card bg-sr-surface border border-sr-line lg:col-span-2">
            <div class="sr-ui-card-body gap-4">
              <div class="flex flex-wrap items-center justify-between gap-2">
                <h2 class="sr-ui-card-title text-base">
                  <%= if @selected_file do %>
                    Rules in {@selected_file}
                  <% else %>
                    Select a rule file
                  <% end %>
                </h2>
                <div class="flex flex-wrap items-center justify-end gap-1.5">
                  <.ui_badge
                    :if={@selected_file_source == :builtin}
                    size="sm"
                    variant="info"
                  >
                    Built-in rules
                  </.ui_badge>
                  <.ui_badge
                    :if={@selected_file_source == :override and @selected_file_state == :inactive}
                    size="sm"
                    variant="warning"
                  >
                    Inactive file
                  </.ui_badge>
                  <.ui_button
                    :if={@selected_file}
                    phx-click="reload_file"
                    id="reload-file"
                    size="xs"
                    variant="ghost"
                    class="text-[11px] leading-none whitespace-nowrap"
                  >
                    Reload
                  </.ui_button>
                  <.ui_button
                    phx-click="new_rule"
                    disabled={
                      is_nil(@selected_file) or @selected_file_source != :override or
                        @selected_file_state != :active
                    }
                    id="new-rule"
                    size="xs"
                    variant="outline"
                    class="text-[11px] leading-none whitespace-nowrap"
                  >
                    New Rule
                  </.ui_button>
                </div>
              </div>

              <div
                :if={@selected_file && @rules == []}
                class={ui_alert_class(variant: "info", class: "text-sm")}
              >
                <span>No rules yet in this file.</span>
              </div>

              <div :if={@rules != []}>
                <table class={ui_table_class(size: "sm", zebra: true, class: "w-full")}>
                  <thead>
                    <tr>
                      <th>ID</th>
                      <th>Type</th>
                      <th>Vendor</th>
                      <th>Priority</th>
                      <th>Enabled</th>
                      <th></th>
                    </tr>
                  </thead>
                  <tbody>
                    <%= for {rule, idx} <- Enum.with_index(@rules) do %>
                      <tr id={"rule-row-#{idx}"}>
                        <td class="font-mono text-xs">{Map.get(rule, "id")}</td>
                        <td>{get_in(rule, ["set", "type"]) || "-"}</td>
                        <td>{get_in(rule, ["set", "vendor_name"]) || "-"}</td>
                        <td>{Map.get(rule, "priority", 0)}</td>
                        <td>
                          <.ui_badge
                            size="sm"
                            variant={if(Map.get(rule, "enabled", true), do: "success", else: "ghost")}
                          >
                            {if Map.get(rule, "enabled", true), do: "enabled", else: "disabled"}
                          </.ui_badge>
                        </td>
                        <td class="w-[15rem] align-top">
                          <div class="grid grid-cols-3 gap-1.5">
                            <.ui_button
                              phx-click="edit_rule"
                              phx-value-index={idx}
                              size="xs"
                              variant="neutral"
                              class="w-full text-[11px] leading-none whitespace-nowrap"
                            >
                              Edit
                            </.ui_button>
                            <.ui_button
                              phx-click="duplicate_rule"
                              phx-value-index={idx}
                              size="xs"
                              variant="outline"
                              class="w-full text-[11px] leading-none whitespace-nowrap"
                            >
                              Duplicate
                            </.ui_button>
                            <.ui_button
                              phx-click="delete_rule"
                              phx-value-index={idx}
                              size="xs"
                              variant="outline"
                              class="w-full text-[11px] leading-none whitespace-nowrap"
                            >
                              Delete
                            </.ui_button>
                            <.ui_button
                              phx-click="move_rule_up"
                              phx-value-index={idx}
                              disabled={idx == 0}
                              size="xs"
                              variant="outline"
                              class="w-full text-[11px] leading-none whitespace-nowrap"
                            >
                              ↑ Up
                            </.ui_button>
                            <.ui_button
                              phx-click="move_rule_down"
                              phx-value-index={idx}
                              disabled={idx == length(@rules) - 1}
                              size="xs"
                              variant="outline"
                              class="w-full text-[11px] leading-none whitespace-nowrap"
                            >
                              ↓ Down
                            </.ui_button>
                          </div>
                        </td>
                      </tr>
                    <% end %>
                  </tbody>
                </table>
              </div>
            </div>
          </div>
        </div>

        <div class="sr-ui-card bg-sr-surface border border-sr-line">
          <div class="sr-ui-card-body">
            <h2 class="sr-ui-card-title text-base">Simulation</h2>
            <p class="text-sm opacity-70">
              Paste a mapper/sync-style payload JSON to preview classification output.
            </p>

            <.form for={@simulation_form} phx-submit="simulate" id="simulation-form" class="space-y-3">
              <textarea
                name="simulation[payload]"
                class={ui_field_class(mono: true, class: "w-full min-h-[220px] py-2.5")}
              >{@simulation_form[:payload].value}</textarea>
              <.ui_button type="submit" size="sm" variant="primary">Run Simulation</.ui_button>
            </.form>

            <div
              :if={@simulation_result}
              class="bg-sr-subtle rounded-sr-surface p-3 text-sm space-y-2"
            >
              <div>
                <span class="font-semibold">Rule:</span> {@simulation_result.classification.rule_id ||
                  "none"}
              </div>
              <div>
                <span class="font-semibold">Source:</span> {@simulation_result.classification.source ||
                  "none"}
              </div>
              <div>
                <span class="font-semibold">Confidence:</span> {@simulation_result.classification.confidence ||
                  "-"}
              </div>
              <div>
                <span class="font-semibold">Vendor:</span> {@simulation_result.classification.vendor_name ||
                  "-"}
              </div>
              <div>
                <span class="font-semibold">Type:</span> {@simulation_result.classification.type ||
                  "-"}
              </div>
              <div>
                <span class="font-semibold">Type ID:</span> {@simulation_result.classification.type_id ||
                  "-"}
              </div>
              <div>
                <span class="font-semibold">Model:</span> {@simulation_result.classification.model ||
                  "-"}
              </div>
              <div>
                <span class="font-semibold">Reason:</span> {@simulation_result.classification.reason ||
                  "-"}
              </div>
            </div>
          </div>
        </div>

        <.ui_modal id="new-rule-file-modal" open={@show_new_file_modal} on_cancel="cancel_new_file">
          <:title>Create Rule File</:title>
          <.form
            for={@new_file_form}
            phx-submit="create_file"
            class="space-y-3"
            id="new-rule-file-form"
          >
            <.input
              field={@new_file_form[:file_name]}
              type="text"
              label="File Name"
              placeholder="custom-overrides.yaml"
            />
            <p class="text-xs text-sr-muted">File name must end in <code>.yaml</code>.</p>
            <div class="flex justify-end gap-2 pt-1">
              <.ui_button type="button" phx-click="cancel_new_file" size="sm" variant="neutral">
                Cancel
              </.ui_button>
              <.ui_button type="submit" size="sm" variant="primary">Create</.ui_button>
            </div>
          </.form>
        </.ui_modal>

        <.ui_modal
          id="import-yaml-modal"
          open={@show_import_modal}
          size="2xl"
          on_cancel="cancel_import_yaml"
        >
          <:title>Import YAML</:title>
          <p class="text-sm text-sr-muted">
            Replace rules in <code class="text-sr-ink">{@selected_file}</code> with validated YAML.
          </p>

          <.form
            for={@import_form}
            phx-submit="import_yaml"
            id="import-yaml-form"
            class="space-y-3"
          >
            <textarea
              name="import[yaml]"
              class={ui_field_class(mono: true, class: "w-full min-h-[320px] py-2.5")}
              placeholder="rules: ..."
            >{@import_form[:yaml].value}</textarea>
            <div class="flex justify-end gap-2 pt-1">
              <.ui_button type="button" phx-click="cancel_import_yaml" size="sm" variant="neutral">
                Cancel
              </.ui_button>
              <.ui_button type="submit" size="sm" variant="primary">Import</.ui_button>
            </div>
          </.form>
        </.ui_modal>

        <.ui_modal
          id="export-yaml-modal"
          open={@show_export_modal}
          size="2xl"
          on_cancel="close_export_yaml"
        >
          <:title>Export YAML</:title>
          <p class="text-sm text-sr-muted">
            Current contents of <code class="text-sr-ink">{@selected_file}</code>.
          </p>
          <textarea
            id="export-yaml-content"
            class={ui_field_class(mono: true, class: "w-full min-h-[320px] py-2.5")}
            readonly
          >{@export_yaml}</textarea>
          <:actions>
            <.ui_button
              type="button"
              phx-click="download_export_yaml"
              id="download-export-yaml"
              size="sm"
              variant="outline"
            >
              Download .yaml
            </.ui_button>
            <.ui_button type="button" phx-click="close_export_yaml" size="sm" variant="primary">
              Close
            </.ui_button>
          </:actions>
        </.ui_modal>

        <Fields.editor
          show_rule_editor={@show_rule_editor}
          show_discard_rule_modal={@show_discard_rule_modal}
          editing_index={@editing_index}
          rule_form={@rule_form}
          prefixes={if @show_rule_editor, do: Fields.oid_prefixes(@rule_form), else: %{}}
        />
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  @impl true
  defdelegate handle_event(event, params, socket), to: Events
end
