defmodule ServiceRadarWebNGWeb.NcmLive.Index do
  @moduledoc """
  Fleet and per-device Network Configuration Management (NCM) workspace.

  Routes:
  - `/ncm` and `/ncm/:tab` (tabs: `backups`, `changes`, `search`, `compare`,
    `scripts`, `diagnostics`, `executions`, `compliance`)
  - `/devices/:uid/configs` (per-device Config Backups/Diff/Stanzas view)

  Delegates all authorization, queries, diffs, searches, and executions to
  `ServiceRadarWebNG.Ncm`. Enforces explicit RBAC (`ncm.configs.view`,
  `ncm.diagnostics.run`, `ncm.scripts.execute`, `ncm.configs.restore`).
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNG.Ncm
  alias ServiceRadarWebNG.RBAC

  @tabs [
    {"backups", "Config Backups"},
    {"changes", "Recent Changes"},
    {"search", "Config Search"},
    {"compare", "Compare / Diff"},
    {"scripts", "Command Scripts"},
    {"diagnostics", "Diagnostics"},
    {"executions", "Rollouts"},
    {"compliance", "Compliance"}
  ]
  @valid_tabs Enum.map(@tabs, &elem(&1, 0))

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Network Config Management")
     |> assign(:tabs, @tabs)
     |> assign(:active_tab, "backups")
     |> assign(:device_uid, nil)
     |> assign(:loading, true)
     |> assign(:error, nil)
     |> assign(:revisions, [])
     |> assign(:captures, [])
     |> assign(:stanzas, [])
     |> assign(:selected_revision, nil)
     |> assign(:diff_result, nil)
     |> assign(:search_results, [])
     |> assign(:scripts, [])
     |> assign(:diagnostics, [])
     |> assign(:executions, [])
     |> assign(:compliance_packs, [])
     |> assign(:compliance_results, [])
     |> assign(:can_run_diag, false)
     |> assign(:can_exec_script, false)
     |> assign(:can_restore, false)
     |> assign(:search_form, to_form(%{"q" => "", "target" => "stanzas", "mode" => "fts"}, as: :search))
     |> assign(:diff_form, to_form(%{"from" => "", "to" => "", "stanza_key" => ""}, as: :diff))
     |> assign(
       :script_form,
       to_form(
         %{"name" => "", "vendor_syntaxes" => "cisco_ios", "cli_template" => "", "variables_json" => "[]"},
         as: :script
       )
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      device_uid = params["uid"] || params["device_uid"]
      tab = normalize_tab(params["tab"] || if(device_uid, do: "backups", else: "backups"))

      socket =
        socket
        |> assign(:device_uid, device_uid)
        |> assign(:active_tab, tab)
        |> assign(:can_run_diag, RBAC.can?(scope, "ncm.diagnostics.run"))
        |> assign(:can_exec_script, RBAC.can?(scope, "ncm.scripts.execute"))
        |> assign(:can_restore, RBAC.can?(scope, "ncm.configs.restore"))
        |> assign(:error, nil)

      if connected?(socket) do
        {:noreply, load_tab_async(socket, tab)}
      else
        {:noreply, assign(socket, :loading, true)}
      end
    else
      {:noreply,
       socket
       |> put_flash(:error, "Requires ncm.configs.view permission")
       |> push_navigate(to: ~p"/dashboard")}
    end
  end

  @impl true
  def handle_event("search_configs", %{"search" => params}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      q = params["q"] || ""
      target = if params["target"] == "revisions", do: :revisions, else: :stanzas
      mode = if params["mode"] == "regex", do: :regex, else: :fts

      case Ncm.search_configs(scope, q, target: target, mode: mode, device_uid: socket.assigns.device_uid) do
        {:ok, rows} ->
          {:noreply,
           socket
           |> assign(:search_form, to_form(params, as: :search))
           |> assign(:search_results, rows)
           |> assign(:error, nil)}

        {:error, reason} ->
          {:noreply, assign(socket, :error, inspect(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized")}
    end
  end

  def handle_event("run_diff", %{"diff" => %{"from" => from_id, "to" => to_id} = params}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      case Ncm.diff_revisions(scope, from_id, to_id, stanza_key: params["stanza_key"]) do
        {:ok, result} ->
          {:noreply,
           socket
           |> assign(:diff_form, to_form(params, as: :diff))
           |> assign(:diff_result, result)
           |> assign(:error, nil)}

        {:error, reason} ->
          {:noreply, assign(socket, :error, inspect(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized")}
    end
  end

  def handle_event("backup_now", %{"device_uid" => device_uid}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.diagnostics.run") do
      case Ncm.trigger_capture(scope, device_uid, %{}) do
        {:ok, _exec, _targets} ->
          {:noreply,
           socket
           |> put_flash(:info, "Queued Chasm backup for #{device_uid}")
           |> load_tab_async("executions")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Backup failed: #{inspect(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.diagnostics.run permission")}
    end
  end

  def handle_event("save_script", %{"script" => params}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.scripts.execute") do
      vars =
        case Jason.decode(params["variables_json"] || "[]") do
          {:ok, list} when is_list(list) -> list
          _ -> []
        end

      syntaxes =
        (params["vendor_syntaxes"] || "cisco_ios")
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)

      attrs = %{
        name: params["name"],
        cli_template: params["cli_template"],
        vendor_syntaxes: syntaxes,
        variables: vars
      }

      case Ncm.create_script(scope, attrs) do
        {:ok, _script} ->
          {:noreply,
           socket
           |> put_flash(:info, "Command script saved")
           |> load_tab_async("scripts")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to save script: #{inspect(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.scripts.execute permission")}
    end
  end

  def handle_event("select_revision", %{"id" => rev_id}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      with {:ok, rev} <- Ncm.get_revision(scope, rev_id),
           {:ok, stanzas} <- Ncm.list_stanzas(scope, rev_id) do
        {:noreply,
         socket
         |> assign(:selected_revision, rev)
         |> assign(:stanzas, stanzas)}
      else
        _ -> {:noreply, put_flash(socket, :error, "Unable to load revision")}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized")}
    end
  end

  def handle_event("approve_execution", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.restore") do
      case Ncm.approve_execution(scope, id) do
        {:ok, _} -> {:noreply, socket |> put_flash(:info, "Rollout approved") |> load_tab_async("executions")}
        {:error, reason} -> {:noreply, put_flash(socket, :error, inspect(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.configs.restore permission")}
    end
  end

  def handle_event("cancel_execution", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.scripts.execute") do
      case Ncm.cancel_execution(scope, id) do
        {:ok, _} -> {:noreply, socket |> put_flash(:info, "Rollout cancelled") |> load_tab_async("executions")}
        {:error, reason} -> {:noreply, put_flash(socket, :error, inspect(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.scripts.execute permission")}
    end
  end

  @impl true
  def handle_async({:ncm_load, tab}, {:ok, data}, socket) do
    socket =
      socket
      |> assign(:loading, false)
      |> apply_loaded(tab, data)

    {:noreply, socket}
  end

  def handle_async({:ncm_load, _tab}, {:exit, reason}, socket) do
    {:noreply, socket |> assign(:loading, false) |> assign(:error, inspect(reason))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-7xl space-y-6 px-4 py-6 sm:px-6 lg:px-8">
        <div class="flex flex-wrap items-center justify-between gap-4 border-b border-sr-line pb-4">
          <div>
            <h1 class="text-xl font-semibold text-sr-ink">
              <%= if @device_uid do %>
                Config Backups &mdash; {@device_uid}
              <% else %>
                Network Config Management
              <% end %>
            </h1>
            <p class="mt-1 text-sm text-sr-muted">
              Verbatim Chasm backups, stanza explorer, BM25 fleet search, parameterized Command Scripts, durable rollouts, and compliance packs.
            </p>
          </div>
          <%= if @device_uid && @can_run_diag do %>
            <button
              id="ncm-backup-now"
              type="button"
              phx-click="backup_now"
              phx-value-device_uid={@device_uid}
              class="inline-flex items-center gap-2 rounded-sr-control bg-sr-brand px-3.5 py-2 text-sm font-medium text-white shadow-sr-button hover:opacity-90"
            >
              <.icon name="hero-arrow-path" class="h-4 w-4" /> Backup Now
            </button>
          <% end %>
        </div>

        <nav class="flex flex-wrap gap-2" aria-label="NCM sections">
          <%= for {slug, label} <- @tabs do %>
            <.link
              navigate={
                if(@device_uid,
                  do: ~p"/ncm/#{slug}?device_uid=#{@device_uid}",
                  else: ~p"/ncm/#{slug}"
                )
              }
              class={[
                "rounded-sr-control px-3 py-1.5 text-sm font-medium transition-colors",
                if(@active_tab == slug,
                  do: "bg-sr-brand text-white",
                  else: "border border-sr-line bg-sr-surface text-sr-ink hover:bg-sr-canvas"
                )
              ]}
            >
              {label}
            </.link>
          <% end %>
        </nav>

        <%= if @error do %>
          <div
            id="ncm-error"
            class="rounded-sr-control border border-red-400/40 bg-red-500/10 px-4 py-3 text-sm text-red-700"
          >
            {@error}
          </div>
        <% end %>

        <%= cond do %>
          <% @active_tab == "backups" -> %>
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
                        <th></th>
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
                          <td>
                            <button
                              type="button"
                              phx-click="select_revision"
                              phx-value-id={rev.id}
                              class="text-xs font-medium text-sr-brand hover:underline"
                            >
                              Inspect
                            </button>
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
                  <div class="space-y-2 text-xs">
                    <%= for stanza <- @stanzas do %>
                      <div class="rounded-sr-control border border-sr-line bg-sr-canvas p-2">
                        <div class="flex items-center justify-between font-medium text-sr-ink">
                          <span>{stanza.stanza_kind}: {stanza.stanza_key}</span>
                          <span class="text-sr-muted">L{stanza.line_start}-{stanza.line_end}</span>
                        </div>
                        <pre class="mt-1 overflow-x-auto font-mono text-[11px] text-sr-muted">{stanza.body}</pre>
                      </div>
                    <% end %>
                  </div>
                <% else %>
                  <p class="text-sm text-sr-muted">Select a revision to inspect verbatim stanzas.</p>
                <% end %>
              </div>
            </div>
          <% @active_tab == "changes" -> %>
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
          <% @active_tab == "search" -> %>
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
                <.input
                  field={@search_form[:mode]}
                  type="select"
                  options={[{"BM25 / Full-Text", "fts"}, {"Regex", "regex"}]}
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
          <% @active_tab == "compare" -> %>
            <div class="space-y-4">
              <.form
                for={@diff_form}
                id="ncm-diff-form"
                phx-submit="run_diff"
                class="flex flex-wrap gap-3 rounded-sr-panel border border-sr-line bg-sr-surface p-4"
              >
                <.input field={@diff_form[:from]} type="text" placeholder="From revision UUID" />
                <.input field={@diff_form[:to]} type="text" placeholder="To revision UUID" />
                <.input field={@diff_form[:stanza_key]} type="text" placeholder="Optional stanza key" />
                <button
                  type="submit"
                  class="rounded-sr-control bg-sr-brand px-4 py-2 text-sm font-medium text-white"
                >Compare</button>
              </.form>
              <%= if @diff_result do %>
                <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
                  <div class="mb-2 text-xs text-sr-muted">
                    +{@diff_result["lines_added"]} / -{@diff_result["lines_removed"]}
                  </div>
                  <pre class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-canvas p-3 font-mono text-xs">{@diff_result["unified_patch"]}</pre>
                </div>
              <% end %>
            </div>
          <% @active_tab == "scripts" -> %>
            <div class="grid gap-4 lg:grid-cols-2">
              <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
                <h2 class="mb-3 text-sm font-semibold text-sr-ink">Command Scripts (C_SEQUENCE)</h2>
                <div class="space-y-2">
                  <%= for s <- @scripts do %>
                    <div class="rounded-sr-control border border-sr-line bg-sr-canvas p-3">
                      <div class="font-medium text-sr-ink">{s.name}</div>
                      <pre class="mt-1 font-mono text-xs text-sr-muted">{s.cli_template}</pre>
                    </div>
                  <% end %>
                </div>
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
          <% @active_tab == "diagnostics" -> %>
            <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
              <h2 class="mb-3 text-sm font-semibold text-sr-ink">Read-Only Diagnostics</h2>
              <div class="space-y-2">
                <%= for d <- @diagnostics do %>
                  <div class="rounded-sr-control border border-sr-line bg-sr-canvas p-3">
                    <div class="font-medium text-sr-ink">{d.name}</div>
                    <pre class="mt-1 font-mono text-xs text-sr-muted">{d.cli_template}</pre>
                  </div>
                <% end %>
              </div>
            </div>
          <% @active_tab == "executions" -> %>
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
                        <%= if e.state == :awaiting_approval && @can_restore do %>
                          <button
                            type="button"
                            phx-click="approve_execution"
                            phx-value-id={e.id}
                            class="text-sr-brand hover:underline"
                          >Approve</button>
                        <% end %>
                        <%= if e.state in [:pending, :awaiting_approval, :running, :paused] && @can_exec_script do %>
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
          <% @active_tab == "compliance" -> %>
            <div class="grid gap-4 lg:grid-cols-2">
              <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
                <h2 class="mb-3 text-sm font-semibold text-sr-ink">Policy Packs</h2>
                <div class="space-y-2">
                  <%= for p <- @compliance_packs do %>
                    <div class="rounded-sr-control border border-sr-line bg-sr-canvas p-3">
                      <div class="font-medium text-sr-ink">{Map.get(p, :name)}</div>
                      <p class="text-xs text-sr-muted">{Map.get(p, :description)}</p>
                    </div>
                  <% end %>
                </div>
              </div>
              <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
                <h2 class="mb-3 text-sm font-semibold text-sr-ink">Recent Verdicts</h2>
                <table class={ui_table_class(size: "sm", class: "w-full")}>
                  <thead>
                    <tr>
                      <th>Device</th>
                      <th>Pack</th>
                      <th>Status</th>
                      <th>Pass / Fail</th>
                    </tr>
                  </thead>
                  <tbody>
                    <%= for r <- @compliance_results do %>
                      <tr>
                        <td class="font-mono text-xs">{r.device_uid}</td>
                        <td>{r.pack_name}</td>
                        <td>{r.status}</td>
                        <td>{r.passed_count} / {r.failed_count}</td>
                      </tr>
                    <% end %>
                  </tbody>
                </table>
              </div>
            </div>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  defp normalize_tab(tab) when tab in @valid_tabs, do: tab
  defp normalize_tab(_), do: "backups"

  defp load_tab_async(socket, tab) do
    scope = socket.assigns.current_scope
    device_uid = socket.assigns.device_uid

    socket
    |> assign(:loading, true)
    |> start_async({:ncm_load, tab}, fn ->
      case tab do
        "backups" -> Ncm.list_revisions(scope, device_uid: device_uid)
        "changes" -> Ncm.list_captures(scope, device_uid: device_uid)
        "scripts" -> Ncm.list_scripts(scope)
        "diagnostics" -> Ncm.list_diagnostics(scope)
        "executions" -> Ncm.list_executions(scope)
        "compliance" -> {Ncm.list_compliance_packs(scope), Ncm.list_compliance_results(scope, device_uid: device_uid)}
        _ -> {:ok, []}
      end
    end)
  end

  defp apply_loaded(socket, "backups", {:ok, rows}), do: assign(socket, :revisions, rows)
  defp apply_loaded(socket, "changes", {:ok, rows}), do: assign(socket, :captures, rows)
  defp apply_loaded(socket, "scripts", {:ok, rows}), do: assign(socket, :scripts, rows)
  defp apply_loaded(socket, "diagnostics", {:ok, rows}), do: assign(socket, :diagnostics, rows)
  defp apply_loaded(socket, "executions", {:ok, rows}), do: assign(socket, :executions, rows)

  defp apply_loaded(socket, "compliance", {{:ok, packs}, {:ok, results}}) do
    socket
    |> assign(:compliance_packs, packs)
    |> assign(:compliance_results, results)
  end

  defp apply_loaded(socket, _tab, {:error, reason}), do: assign(socket, :error, inspect(reason))
  defp apply_loaded(socket, _tab, _), do: socket
end
