defmodule ServiceRadarWebNGWeb.NcmLive.ExecutionsComponents do
  @moduledoc """
  View components for durable fleet rollout monitoring and per-target
  checkpoint inspection.
  """

  use Phoenix.Component

  import ServiceRadarWebNGWeb.NcmLive.CapabilitiesComponents, only: [transport_badge: 1]
  import ServiceRadarWebNGWeb.UIComponents, only: [ui_table_class: 1]

  alias ServiceRadar.NetworkConfig.Checks.ExecutionKindPermission

  attr :executions, :list, required: true
  attr :selected_execution, :any, required: true
  attr :selected_execution_targets, :any, required: true
  attr :can_run_diag, :boolean, required: true
  attr :can_exec_script, :boolean, required: true
  attr :can_restore, :boolean, required: true

  def executions_panel(assigns) do
    ~H"""
    <div class="space-y-4">
      <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
        <h2 class="mb-3 text-sm font-semibold text-sr-ink">Durable Fleet Rollouts</h2>
        <table class={ui_table_class(size: "sm", class: "w-full")}>
          <thead>
            <tr>
              <th>ID</th>
              <th>Kind</th>
              <th>State</th>
              <th>Target Query</th>
              <th>Canary / Max</th>
              <th>Actions</th>
            </tr>
          </thead>
          <tbody>
            <%= for e <- @executions do %>
              <tr>
                <td class="font-mono text-xs">{String.slice(to_string(e.id), 0, 8)}</td>
                <td>{e.kind}</td>
                <td>{e.state}</td>
                <td class="font-mono text-xs">{e.target_query}</td>
                <td>{e.canary_count} / {e.max_concurrency}</td>
                <td class="space-x-2 text-xs">
                  <button
                    type="button"
                    phx-click="inspect_execution"
                    phx-value-id={e.id}
                    class="text-sr-ink hover:underline"
                  >Targets</button>
                  <%= if e.state == :awaiting_approval && @can_restore do %>
                    <button
                      type="button"
                      phx-click="approve_execution"
                      phx-value-id={e.id}
                      class="text-sr-brand hover:underline"
                    >Approve</button>
                  <% end %>
                  <%= if e.state == :running && can_control_execution?(assigns, e) do %>
                    <button
                      type="button"
                      phx-click="pause_execution"
                      phx-value-id={e.id}
                      class="text-amber-600 hover:underline"
                    >Pause</button>
                  <% end %>
                  <%= if e.state == :paused && can_control_execution?(assigns, e) do %>
                    <button
                      type="button"
                      phx-click="resume_execution"
                      phx-value-id={e.id}
                      class="text-sr-brand hover:underline"
                    >Resume</button>
                  <% end %>
                  <%= if e.state in [:pending, :awaiting_approval, :running, :paused] && can_control_execution?(assigns, e) do %>
                    <button
                      type="button"
                      phx-click="cancel_execution"
                      phx-value-id={e.id}
                      class="text-red-600 hover:underline"
                    >Cancel</button>
                  <% end %>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>

      <%= if @selected_execution do %>
        <div
          id="ncm-execution-targets-monitor"
          class="rounded-sr-panel border border-sr-line bg-sr-surface p-4"
        >
          <h3 class="mb-3 text-sm font-semibold text-sr-ink">
            Per-Target Monitor &mdash; {String.slice(to_string(@selected_execution.id), 0, 8)} ({@selected_execution.kind} / {@selected_execution.state})
          </h3>
          <table class={ui_table_class(size: "sm", class: "w-full")}>
            <thead>
              <tr>
                <th>Device</th>
                <th>Host</th>
                <th>Transport</th>
                <th>Canary</th>
                <th>Phase</th>
                <th>Attempts</th>
                <th>Return ID</th>
                <th>Output / Error</th>
              </tr>
            </thead>
            <tbody id="ncm-execution-targets" phx-update="stream">
              <tr :for={{dom_id, t} <- @selected_execution_targets} id={dom_id}>
                <td class="font-mono text-xs">{t.device_uid}</td>
                <td class="font-mono text-xs">{t.host}</td>
                <td class="space-y-1">
                  <.transport_badge
                    transport_used={Map.get(t, :transport_used)}
                    config_format={Map.get(t, :config_format) || "cli_text"}
                  />
                  <%= if get_in(Map.get(t, :metadata) || %{}, ["transport_reason"]) == "auto_fallback_ssh_needs_probe" do %>
                    <div
                      id={"ncm-target-needs-probe-#{t.id}"}
                      class="inline-flex items-center rounded-full border border-amber-500/40 bg-amber-500/10 px-2 py-0.5 text-[10px] font-medium text-amber-700"
                    >
                      gNMI Candidate &mdash; Needs Probe
                    </div>
                  <% end %>
                </td>
                <td>{if(t.is_canary, do: "Yes", else: "No")}</td>
                <td>{t.state}</td>
                <td>{t.attempt_count}</td>
                <td class="font-mono text-xs">{t.return_id || "-"}</td>
                <td class="max-w-md">
                  <%= if t.last_error do %>
                    <div class="text-xs text-red-600">{t.last_error}</div>
                  <% end %>
                  <%= if t.output_body && t.output_body != "" do %>
                    <pre class="max-h-32 overflow-auto rounded border border-sr-line bg-sr-canvas p-1.5 font-mono text-[11px]">{t.output_body}</pre>
                  <% end %>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      <% end %>
    </div>
    """
  end

  defp can_control_execution?(assigns, execution) do
    case ExecutionKindPermission.required_permissions(
           execution.kind,
           execution.rollback_on_failure == true
         ) do
      perms when is_list(perms) ->
        Enum.all?(perms, fn
          "ncm.diagnostics.run" -> assigns.can_run_diag
          "ncm.scripts.execute" -> assigns.can_exec_script
          "ncm.configs.restore" -> assigns.can_restore
          _ -> false
        end)

      _ ->
        false
    end
  end
end
