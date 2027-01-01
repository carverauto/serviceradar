defmodule ServiceRadarWebNGWeb.NcmLive.ScriptsComponents do
  @moduledoc """
  View components for parameterized Command Script (`C_SEQUENCE`) and read-only
  Diagnostic libraries, authoring forms, and launch forms.
  """

  use Phoenix.Component

  import ServiceRadarWebNGWeb.CoreComponents, only: [input: 1]

  attr :scripts, :any, required: true
  attr :script_options, :list, required: true
  attr :vendor_options, :list, required: true
  attr :can_exec_script, :boolean, required: true
  attr :script_form, :any, required: true
  attr :launch_script_form, :any, required: true

  def scripts_panel(assigns) do
    ~H"""
    <div class="grid gap-4 lg:grid-cols-2">
      <div class="space-y-4">
        <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
          <h2 class="mb-3 text-sm font-semibold text-sr-ink">Command Scripts (C_SEQUENCE)</h2>
          <div id="ncm-scripts-list" phx-update="stream" class="space-y-2">
            <div class="hidden only:block text-sm text-sr-muted">No command scripts yet.</div>
            <div
              :for={{dom_id, s} <- @scripts}
              id={dom_id}
              class="rounded-sr-control border border-sr-line bg-sr-canvas p-3"
            >
              <div class="font-medium text-sr-ink">{s.name}</div>
              <pre class="mt-1 font-mono text-xs text-sr-muted">{s.cli_template}</pre>
            </div>
          </div>
        </div>
        <%= if @can_exec_script && @script_options != [] do %>
          <.form
            for={@launch_script_form}
            id="ncm-launch-script-form"
            phx-submit="launch_script"
            class="space-y-3 rounded-sr-panel border border-sr-line bg-sr-surface p-4"
          >
            <h2 class="text-sm font-semibold text-sr-ink">Launch Command Script Rollout</h2>
            <.input
              field={@launch_script_form[:script_id]}
              type="select"
              label="Script"
              options={@script_options}
            />
            <.input
              field={@launch_script_form[:target_query]}
              type="text"
              label="Target SRQL Query"
            />
            <.input
              field={@launch_script_form[:vendor_syntax]}
              type="select"
              label="Vendor Syntax"
              options={@vendor_options}
            />
            <.input
              field={@launch_script_form[:variables_json]}
              type="textarea"
              label="Runtime Variables JSON"
            />
            <div class="grid grid-cols-2 gap-3">
              <.input
                field={@launch_script_form[:canary_count]}
                type="number"
                label="Canary Count"
              />
              <.input
                field={@launch_script_form[:max_concurrency]}
                type="number"
                label="Max Concurrency"
              />
            </div>
            <button
              type="submit"
              class="rounded-sr-control bg-sr-brand px-4 py-2 text-sm font-medium text-white"
            >Launch Script</button>
          </.form>
        <% end %>
      </div>
      <%= if @can_exec_script do %>
        <.form
          for={@script_form}
          id="ncm-script-form"
          phx-submit="save_script"
          class="space-y-3 rounded-sr-panel border border-sr-line bg-sr-surface p-4"
        >
          <h2 class="text-sm font-semibold text-sr-ink">New Command Script</h2>
          <.input field={@script_form[:name]} type="text" label="Name" />
          <.input
            field={@script_form[:vendor_syntaxes]}
            type="text"
            label="Vendors (comma-separated)"
          />
          <.input
            field={@script_form[:cli_template]}
            type="textarea"
            label="CLI Template ($var syntax)"
          />
          <.input
            field={@script_form[:variables_json]}
            type="textarea"
            label="Variables JSON"
          />
          <button
            type="submit"
            class="rounded-sr-control bg-sr-brand px-4 py-2 text-sm font-medium text-white"
          >Save Script</button>
        </.form>
      <% end %>
    </div>
    """
  end

  attr :diagnostics, :any, required: true
  attr :diagnostic_options, :list, required: true
  attr :vendor_options, :list, required: true
  attr :can_run_diag, :boolean, required: true
  attr :diagnostic_form, :any, required: true
  attr :launch_diagnostic_form, :any, required: true

  def diagnostics_panel(assigns) do
    ~H"""
    <div class="grid gap-4 lg:grid-cols-2">
      <div class="space-y-4">
        <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
          <h2 class="mb-3 text-sm font-semibold text-sr-ink">Read-Only Diagnostics</h2>
          <div id="ncm-diagnostics-list" phx-update="stream" class="space-y-2">
            <div class="hidden only:block text-sm text-sr-muted">No diagnostics yet.</div>
            <div
              :for={{dom_id, d} <- @diagnostics}
              id={dom_id}
              class="rounded-sr-control border border-sr-line bg-sr-canvas p-3"
            >
              <div class="font-medium text-sr-ink">{d.name}</div>
              <pre class="mt-1 font-mono text-xs text-sr-muted">{d.cli_template}</pre>
            </div>
          </div>
        </div>
        <%= if @can_run_diag && @diagnostic_options != [] do %>
          <.form
            for={@launch_diagnostic_form}
            id="ncm-launch-diagnostic-form"
            phx-submit="launch_diagnostic"
            class="space-y-3 rounded-sr-panel border border-sr-line bg-sr-surface p-4"
          >
            <h2 class="text-sm font-semibold text-sr-ink">Run Diagnostic</h2>
            <.input
              field={@launch_diagnostic_form[:diagnostic_id]}
              type="select"
              label="Diagnostic"
              options={@diagnostic_options}
            />
            <.input
              field={@launch_diagnostic_form[:target_query]}
              type="text"
              label="Target SRQL Query"
            />
            <.input
              field={@launch_diagnostic_form[:vendor_syntax]}
              type="select"
              label="Vendor Syntax"
              options={@vendor_options}
            />
            <.input
              field={@launch_diagnostic_form[:variables_json]}
              type="textarea"
              label="Runtime Variables JSON"
            />
            <button
              type="submit"
              class="rounded-sr-control bg-sr-brand px-4 py-2 text-sm font-medium text-white"
            >Run Diagnostic</button>
          </.form>
        <% end %>
      </div>
      <%= if @can_run_diag do %>
        <.form
          for={@diagnostic_form}
          id="ncm-diagnostic-form"
          phx-submit="save_diagnostic"
          class="space-y-3 rounded-sr-panel border border-sr-line bg-sr-surface p-4"
        >
          <h2 class="text-sm font-semibold text-sr-ink">New Read-Only Diagnostic</h2>
          <.input field={@diagnostic_form[:name]} type="text" label="Name" />
          <.input
            field={@diagnostic_form[:vendor_syntaxes]}
            type="text"
            label="Vendors (comma-separated)"
          />
          <.input
            field={@diagnostic_form[:cli_template]}
            type="textarea"
            label="Show Command Template"
          />
          <.input
            field={@diagnostic_form[:variables_json]}
            type="textarea"
            label="Variables JSON"
          />
          <button
            type="submit"
            class="rounded-sr-control bg-sr-brand px-4 py-2 text-sm font-medium text-white"
          >Save Diagnostic</button>
        </.form>
      <% end %>
    </div>
    """
  end
end
