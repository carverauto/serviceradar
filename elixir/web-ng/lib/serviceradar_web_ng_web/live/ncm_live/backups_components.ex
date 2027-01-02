defmodule ServiceRadarWebNGWeb.NcmLive.BackupsComponents do
  @moduledoc """
  View components for verbatim config backups, stanza explorer, chronological
  change captures, and BM25/tsvector fleet config search.
  """

  use Phoenix.Component

  import ServiceRadarWebNGWeb.CoreComponents, only: [input: 1]

  import ServiceRadarWebNGWeb.NcmLive.CapabilitiesComponents,
    only: [capabilities_panel: 1, transport_badge: 1, yang_tree_viewer: 1]

  import ServiceRadarWebNGWeb.UIComponents, only: [ui_table_class: 1]

  attr :revisions, :list, required: true
  attr :selected_revision, :any, required: true
  attr :stanzas, :any, required: true
  attr :can_restore, :boolean, required: true
  attr :can_run_diag, :boolean, default: false
  attr :device_uid, :any, default: nil
  attr :capabilities, :any, default: nil
  attr :revision_filter_form, :any, default: nil

  def backups_panel(assigns) do
    assigns =
      assigns
      |> assign(
        :effective_device_uid,
        assigns.device_uid || (is_map(assigns.selected_revision) && Map.get(assigns.selected_revision, :device_uid))
      )
      |> assign(
        :effective_filter_form,
        assigns.revision_filter_form ||
          to_form(
            %{
              "transport_used" => "",
              "secrets_masked" => "",
              "external_revision_id" => "",
              "sort_by" => "retrieved_at",
              "sort_dir" => "desc"
            },
            as: :revision_filters
          )
      )

    ~H"""
    <div class="space-y-4">
      <%= if @effective_device_uid do %>
        <.capabilities_panel
          device_uid={@effective_device_uid}
          yang_models={
            (@selected_revision && @selected_revision.yang_models) ||
              Enum.find_value(@revisions, [], fn r ->
                if is_list(Map.get(r, :yang_models)) and r.yang_models != [], do: r.yang_models
              end)
          }
          capabilities={@capabilities}
          can_run_diag={@can_run_diag}
          can_restore={@can_restore}
        />
      <% end %>
      <div class="grid gap-4 lg:grid-cols-3">
        <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4 lg:col-span-2">
          <div class="mb-3 flex flex-wrap items-center justify-between gap-2">
            <h2 class="text-sm font-semibold text-sr-ink">Verbatim Revisions</h2>
          </div>
          <.form
            for={@effective_filter_form}
            id="ncm-revision-filter-form"
            phx-change="filter_revisions"
            phx-submit="filter_revisions"
            class="mb-3 grid gap-2 rounded-sr-control border border-sr-line bg-sr-canvas p-2.5 sm:grid-cols-5"
          >
            <.input
              field={@effective_filter_form[:transport_used]}
              type="select"
              label="Transport"
              options={[
                {"All Transports", ""},
                {"SSH", "ssh"},
                {"Telnet", "telnet"},
                {"gNMI", "gnmi"},
                {"External NCM", "external_ncm"},
                {"Unknown", "unknown"}
              ]}
            />
            <.input
              field={@effective_filter_form[:secrets_masked]}
              type="select"
              label="Secrets"
              options={[{"All", ""}, {"Masked Only", "true"}, {"Unmasked Only", "false"}]}
            />
            <.input
              field={@effective_filter_form[:external_revision_id]}
              type="text"
              label="External Rev ID"
              placeholder="e.g. 998123"
            />
            <.input
              field={@effective_filter_form[:sort_by]}
              type="select"
              label="Sort By"
              options={[
                {"Retrieved At", "retrieved_at"},
                {"Transport", "transport_used"},
                {"Secrets Masked", "secrets_masked"},
                {"External Rev ID", "external_revision_id"}
              ]}
            />
            <.input
              field={@effective_filter_form[:sort_dir]}
              type="select"
              label="Order"
              options={[{"Descending", "desc"}, {"Ascending", "asc"}]}
            />
          </.form>
          <div class="overflow-x-auto">
            <table class={ui_table_class(size: "sm", class: "w-full")}>
              <thead>
                <tr>
                  <th>Device</th>
                  <th>Transport</th>
                  <th>Kind</th>
                  <th>Vendor</th>
                  <th>Stanzas</th>
                  <th>Hash</th>
                  <th>Actions</th>
                </tr>
              </thead>
              <tbody>
                <%= for rev <- @revisions do %>
                  <tr>
                    <td class="font-mono text-xs">{rev.device_uid}</td>
                    <td>
                      <div class="flex flex-wrap items-center gap-1">
                        <.transport_badge
                          transport_used={rev.transport_used}
                          config_format={rev.config_format}
                          source={Map.get(rev, :source)}
                        />
                        <%= if Map.get(rev, :secrets_masked) == true do %>
                          <span
                            data-badge="secrets-masked"
                            title="Secrets in this external revision are masked and cannot be restored to a device."
                            class="inline-flex items-center rounded-full border border-amber-500/40 bg-amber-500/10 px-2 py-0.5 text-[11px] font-medium text-amber-700 whitespace-nowrap"
                          >
                            Secrets Masked
                          </span>
                        <% end %>
                      </div>
                    </td>
                    <td>{rev.config_kind}</td>
                    <td>{rev.vendor_syntax}</td>
                    <td>{rev.stanza_count}</td>
                    <td class="font-mono text-xs">
                      {String.slice(rev.content_hash, 0, 12)}
                      <%= if ext_id = Map.get(rev, :external_revision_id) do %>
                        <div class="text-[10px] text-sr-muted" title="External NCM revision ID">
                          ext: {ext_id}
                        </div>
                      <% end %>
                    </td>
                    <td class="space-x-2 text-xs">
                      <button
                        type="button"
                        phx-click="select_revision"
                        phx-value-id={rev.id}
                        class="font-medium text-sr-brand hover:underline"
                      >
                        Inspect
                      </button>
                      <%= if @can_restore do %>
                        <%= if Map.get(rev, :secrets_masked) == true do %>
                          <button
                            type="button"
                            disabled
                            title="Cannot restore a revision whose secrets are masked. Capture an unmasked revision before restoring."
                            class="cursor-not-allowed font-medium text-sr-muted opacity-60"
                          >
                            Restore
                          </button>
                        <% else %>
                          <button
                            type="button"
                            phx-click="restore_revision"
                            phx-value-id={rev.id}
                            phx-value-device_uid={rev.device_uid}
                            class="font-medium text-amber-600 hover:underline"
                          >
                            Restore
                          </button>
                        <% end %>
                      <% end %>
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        </div>

        <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
          <h2 class="mb-3 text-sm font-semibold text-sr-ink">Stanza / YANG Explorer</h2>
          <%= if @selected_revision do %>
            <div
              id="ncm-selected-revision-provenance"
              class="mb-3 space-y-2 rounded-sr-control border border-sr-line bg-sr-canvas p-2.5 text-xs"
            >
              <div class="flex flex-wrap items-center gap-1.5">
                <.transport_badge
                  transport_used={Map.get(@selected_revision, :transport_used)}
                  config_format={Map.get(@selected_revision, :config_format) || "cli_text"}
                  source={Map.get(@selected_revision, :source)}
                />
                <%= if Map.get(@selected_revision, :secrets_masked) == true do %>
                  <span
                    data-detail-badge="secrets-masked"
                    class="inline-flex items-center rounded-full border border-amber-500/40 bg-amber-500/10 px-2 py-0.5 text-[11px] font-medium text-amber-700"
                  >
                    Secrets Masked
                  </span>
                <% end %>
              </div>
              <div class="flex flex-wrap gap-x-3 gap-y-1 text-[11px] text-sr-muted">
                <span>
                  Source:
                  <strong class="font-mono text-sr-ink">{Map.get(@selected_revision, :source)}</strong>
                </span>
                <%= if ext_id = Map.get(@selected_revision, :external_revision_id) do %>
                  <span>
                    External Rev ID: <strong class="font-mono text-sr-ink">{ext_id}</strong>
                  </span>
                <% end %>
              </div>
              <%= if Map.get(@selected_revision, :secrets_masked) == true do %>
                <p class="rounded-sr-control border border-amber-500/30 bg-amber-500/10 px-2 py-1 text-[11px] text-amber-800">
                  Secrets are masked in this external revision. Restore is disabled until an unmasked revision is captured.
                </p>
              <% end %>
            </div>
            <div id="ncm-stanzas" phx-update="stream" class="space-y-2 text-xs">
              <div id="ncm-stanzas-empty" class="hidden only:block text-sm text-sr-muted">
                No stanzas parsed for this revision.
              </div>
              <div
                :for={{dom_id, stanza} <- @stanzas}
                id={dom_id}
                class="rounded-sr-control border border-sr-line bg-sr-canvas p-2"
              >
                <div class="flex items-center justify-between font-medium text-sr-ink">
                  <span>
                    {stanza.stanza_kind}: {stanza.stanza_key}
                    <%= if stanza.parent_stanza_key do %>
                      <span class="text-sr-muted">({stanza.parent_stanza_key})</span>
                    <% end %>
                  </span>
                  <span class="text-sr-muted">L{stanza.line_start}-{stanza.line_end}</span>
                </div>
                <%= if stanza.yang_path do %>
                  <div class="mt-0.5 font-mono text-[10px] text-emerald-700">{stanza.yang_path}</div>
                <% end %>
                <%= if stanza.config_format in ["yang_json_ietf", "yang_json"] do %>
                  <div class="mt-1">
                    <.yang_tree_viewer json_text={stanza.body} label="YANG JSON Subtree" />
                  </div>
                <% else %>
                  <pre class="mt-1 overflow-x-auto font-mono text-[11px] text-sr-muted">{stanza.body}</pre>
                <% end %>
              </div>
            </div>
          <% else %>
            <p class="text-sm text-sr-muted">Select a revision to inspect verbatim stanzas.</p>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  attr :captures, :list, required: true

  def changes_panel(assigns) do
    ~H"""
    <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
      <h2 class="mb-3 text-sm font-semibold text-sr-ink">Chronological Captures & Changes</h2>
      <table class={ui_table_class(size: "sm", class: "w-full")}>
        <thead>
          <tr>
            <th>Captured At</th>
            <th>Device</th>
            <th>Transport</th>
            <th>Kind</th>
            <th>Source</th>
            <th>Changed</th>
            <th>+/- Lines</th>
          </tr>
        </thead>
        <tbody>
          <%= for c <- @captures do %>
            <tr>
              <td class="text-xs">{c.captured_at}</td>
              <td class="font-mono text-xs">{c.device_uid}</td>
              <td>
                <.transport_badge
                  transport_used={Map.get(c, :transport_used)}
                  config_format={Map.get(c, :config_format) || "cli_text"}
                  source={Map.get(c, :source)}
                />
              </td>
              <td>{c.config_kind}</td>
              <td>{c.source}</td>
              <td>{if(c.changed, do: "Yes", else: "No")}</td>
              <td class="font-mono text-xs">+{c.lines_added} / -{c.lines_removed}</td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    """
  end

  attr :search_form, :any, required: true
  attr :search_results, :list, required: true

  def search_panel(assigns) do
    ~H"""
    <div class="space-y-4">
      <.form
        for={@search_form}
        id="ncm-search-form"
        phx-submit="search_configs"
        class="flex flex-wrap gap-3 rounded-sr-panel border border-sr-line bg-sr-surface p-4"
      >
        <.input
          field={@search_form[:q]}
          type="text"
          placeholder="Search verbatim configs (e.g. ip http server, 192.0.2.0/24)"
        />
        <.input
          field={@search_form[:target]}
          type="select"
          options={[{"Stanzas", "stanzas"}, {"Full Revisions", "revisions"}]}
        />
        <button
          type="submit"
          class="rounded-sr-control bg-sr-brand px-4 py-2 text-sm font-medium text-white"
        >Search</button>
      </.form>
      <div class="space-y-2">
        <%= for row <- @search_results do %>
          <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-3">
            <div class="flex items-center justify-between text-xs text-sr-muted">
              <span class="font-mono font-medium text-sr-ink">{row.device_uid}</span>
              <span>Score: {row.score}</span>
            </div>
            <pre class="mt-2 overflow-x-auto font-mono text-xs text-sr-ink">{row.snippet}</pre>
          </div>
        <% end %>
      </div>
    </div>
    """
  end
end
