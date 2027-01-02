defmodule ServiceRadarWebNGWeb.NcmLive.YangEditorComponents do
  @moduledoc """
  Structured interactive YANG gNMI operation (`update | replace | delete`) and
  diagnostic path list editors for `NcmLive`.
  """

  use Phoenix.Component

  attr :rows, :list, required: true

  def yang_operations_editor(assigns) do
    ~H"""
    <div
      id="ncm-yang-op-editor"
      class="space-y-2 rounded-sr-control border border-sr-line bg-sr-canvas p-3"
    >
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs font-semibold text-sr-ink">Structured YANG Operations</span>
        <button
          id="ncm-add-yang-op"
          type="button"
          phx-click="add_gnmi_op"
          class="rounded-sr-control border border-sr-line bg-sr-surface px-2.5 py-1 text-xs font-medium text-sr-ink hover:bg-sr-canvas"
        >
          + Add Operation
        </button>
      </div>
      <%= if @rows == [] do %>
        <p class="text-xs text-sr-muted">No structured gNMI operations added yet.</p>
      <% else %>
        <div class="space-y-2">
          <%= for {row, idx} <- Enum.with_index(@rows) do %>
            <div
              id={"ncm-yang-op-row-#{idx}"}
              class="space-y-2 rounded-sr-control border border-sr-line bg-sr-surface p-2.5"
            >
              <div class="grid grid-cols-12 gap-2">
                <div class="col-span-3">
                  <label class="block text-[11px] font-medium text-sr-muted">Op</label>
                  <select
                    name={"script[gnmi_ops][#{idx}][op]"}
                    class="mt-0.5 w-full rounded-sr-control border border-sr-line bg-sr-canvas px-2 py-1 text-xs text-sr-ink"
                  >
                    <%= for op <- ~w(update replace delete) do %>
                      <option value={op} selected={Map.get(row, "op", "update") == op}>{op}</option>
                    <% end %>
                  </select>
                </div>
                <div class="col-span-4">
                  <label class="block text-[11px] font-medium text-sr-muted">Origin</label>
                  <input
                    type="text"
                    name={"script[gnmi_ops][#{idx}][origin]"}
                    value={Map.get(row, "origin", "openconfig")}
                    placeholder="openconfig"
                    class="mt-0.5 w-full rounded-sr-control border border-sr-line bg-sr-canvas px-2 py-1 font-mono text-xs text-sr-ink"
                  />
                </div>
                <div class="col-span-4">
                  <label class="block text-[11px] font-medium text-sr-muted">YANG Path</label>
                  <input
                    type="text"
                    name={"script[gnmi_ops][#{idx}][path]"}
                    value={Map.get(row, "path", "")}
                    placeholder="/interfaces/interface[name=$iface]/config"
                    class="mt-0.5 w-full rounded-sr-control border border-sr-line bg-sr-canvas px-2 py-1 font-mono text-xs text-sr-ink"
                  />
                </div>
                <div class="col-span-1 flex items-end justify-end">
                  <button
                    type="button"
                    phx-click="remove_gnmi_op"
                    phx-value-index={idx}
                    class="rounded-sr-control border border-red-400/40 px-2 py-1 text-xs text-red-700 hover:bg-red-500/10"
                    title="Remove operation"
                  >
                    &times;
                  </button>
                </div>
              </div>
              <%= if Map.get(row, "op", "update") != "delete" do %>
                <div>
                  <label class="block text-[11px] font-medium text-sr-muted">Value Template JSON</label>
                  <input
                    type="text"
                    name={"script[gnmi_ops][#{idx}][value_template]"}
                    value={Map.get(row, "value_template", "{}")}
                    placeholder={~s({"description": "$desc", "mtu": "$mtu"})}
                    class="mt-0.5 w-full rounded-sr-control border border-sr-line bg-sr-canvas px-2 py-1 font-mono text-xs text-sr-ink"
                  />
                </div>
              <% end %>
            </div>
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end

  attr :paths, :list, required: true

  def yang_paths_editor(assigns) do
    ~H"""
    <div
      id="ncm-yang-path-editor"
      class="space-y-2 rounded-sr-control border border-sr-line bg-sr-canvas p-3"
    >
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs font-semibold text-sr-ink">Structured YANG Paths</span>
        <button
          id="ncm-add-yang-path"
          type="button"
          phx-click="add_gnmi_diag_path"
          class="rounded-sr-control border border-sr-line bg-sr-surface px-2.5 py-1 text-xs font-medium text-sr-ink hover:bg-sr-canvas"
        >
          + Add Path
        </button>
      </div>
      <%= if @paths == [] do %>
        <p class="text-xs text-sr-muted">No diagnostic YANG paths added yet.</p>
      <% else %>
        <div class="space-y-1.5">
          <%= for {path, idx} <- Enum.with_index(@paths) do %>
            <div id={"ncm-yang-path-row-#{idx}"} class="flex items-center gap-2">
              <input
                type="text"
                name={"diagnostic[gnmi_path_rows][#{idx}]"}
                value={path}
                placeholder="/interfaces/interface[name=$iface]/state"
                class="w-full rounded-sr-control border border-sr-line bg-sr-surface px-2 py-1 font-mono text-xs text-sr-ink"
              />
              <button
                type="button"
                phx-click="remove_gnmi_diag_path"
                phx-value-index={idx}
                class="rounded-sr-control border border-red-400/40 px-2 py-1 text-xs text-red-700 hover:bg-red-500/10"
                title="Remove path"
              >
                &times;
              </button>
            </div>
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end
end
