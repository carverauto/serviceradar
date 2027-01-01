defmodule ServiceRadarWebNGWeb.NcmLive.BackupsComponents do
  @moduledoc """
  View components for verbatim config backups, stanza explorer, chronological
  change captures, and BM25/tsvector fleet config search.
  """

  use Phoenix.Component

  import ServiceRadarWebNGWeb.CoreComponents, only: [input: 1]
  import ServiceRadarWebNGWeb.UIComponents, only: [ui_table_class: 1]

  attr :revisions, :list, required: true
  attr :selected_revision, :any, required: true
  attr :stanzas, :any, required: true
  attr :can_restore, :boolean, required: true

  def backups_panel(assigns) do
    ~H"""
    <div class="grid gap-4 lg:grid-cols-3">
      <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4 lg:col-span-2">
        <h2 class="mb-3 text-sm font-semibold text-sr-ink">Verbatim Revisions</h2>
        <div class="overflow-x-auto">
          <table class={ui_table_class(size: "sm", class: "w-full")}>
            <thead>
              <tr>
                <th>Device</th>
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
                  <td>{rev.config_kind}</td>
                  <td>{rev.vendor_syntax}</td>
                  <td>{rev.stanza_count}</td>
                  <td class="font-mono text-xs">{String.slice(rev.content_hash, 0, 12)}</td>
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
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
      </div>

      <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
        <h2 class="mb-3 text-sm font-semibold text-sr-ink">Stanza Explorer</h2>
        <%= if @selected_revision do %>
          <div id="ncm-stanzas" phx-update="stream" class="space-y-2 text-xs">
            <div class="hidden only:block text-sm text-sr-muted">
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
              <pre class="mt-1 overflow-x-auto font-mono text-[11px] text-sr-muted">{stanza.body}</pre>
            </div>
          </div>
        <% else %>
          <p class="text-sm text-sr-muted">Select a revision to inspect verbatim stanzas.</p>
        <% end %>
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
