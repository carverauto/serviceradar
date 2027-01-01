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

  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Checks.ExecutionKindPermission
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
    vendor_options = Enum.map(ChasmCompiler.supported_vendors(), &{&1, &1})

    {:ok,
     socket
     |> assign(:page_title, "Network Config Management")
     |> assign(:tabs, @tabs)
     |> assign(:vendor_options, vendor_options)
     |> assign(:active_tab, "backups")
     |> assign(:device_uid, nil)
     |> assign(:loading, true)
     |> assign(:error, nil)
     |> assign(:revisions, [])
     |> assign(:captures, [])
     |> assign(:stanzas, [])
     |> assign(:selected_revision, nil)
     |> assign(:diff_result, nil)
     |> assign(:diff_mode, "unified")
     |> assign(:search_results, [])
     |> assign(:scripts, [])
     |> assign(:diagnostics, [])
     |> assign(:executions, [])
     |> assign(:selected_execution, nil)
     |> assign(:selected_execution_targets, [])
     |> assign(:compliance_packs, [])
     |> assign(:compliance_results, [])
     |> assign(:can_run_diag, false)
     |> assign(:can_exec_script, false)
     |> assign(:can_restore, false)
     |> assign(:search_form, to_form(%{"q" => "", "target" => "stanzas"}, as: :search))
     |> assign(
       :diff_form,
       to_form(
         %{"from" => "", "to" => "", "stanza_kind" => "", "parent_stanza_key" => "", "stanza_key" => ""},
         as: :diff
       )
     )
     |> assign(
       :script_form,
       to_form(
         %{"name" => "", "vendor_syntaxes" => "cisco_ios", "cli_template" => "", "variables_json" => "[]"},
         as: :script
       )
     )
     |> assign(
       :launch_script_form,
       to_form(
         %{
           "script_id" => "",
           "target_query" => "",
           "vendor_syntax" => "cisco_ios",
           "variables_json" => "{}",
           "canary_count" => "1",
           "max_concurrency" => "4"
         },
         as: :launch_script
       )
     )
     |> assign(
       :diagnostic_form,
       to_form(
         %{"name" => "", "vendor_syntaxes" => "cisco_ios", "cli_template" => "", "variables_json" => "[]"},
         as: :diagnostic
       )
     )
     |> assign(
       :launch_diagnostic_form,
       to_form(
         %{
           "diagnostic_id" => "",
           "target_query" => "",
           "vendor_syntax" => "cisco_ios",
           "variables_json" => "{}"
         },
         as: :launch_diagnostic
       )
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      device_uid = params["uid"] || params["device_uid"]
      tab = normalize_tab(params["tab"] || "backups")

      default_target_query =
        if is_binary(device_uid) and device_uid != "", do: "in:devices uid:#{device_uid}", else: ""

      socket =
        socket
        |> assign(:device_uid, device_uid)
        |> assign(:active_tab, tab)
        |> assign(:can_run_diag, RBAC.can?(scope, "ncm.diagnostics.run"))
        |> assign(:can_exec_script, RBAC.can?(scope, "ncm.scripts.execute"))
        |> assign(:can_restore, RBAC.can?(scope, "ncm.configs.restore"))
        |> assign(:error, nil)
        |> assign(
          :launch_script_form,
          to_form(
            Map.put(socket.assigns.launch_script_form.params, "target_query", default_target_query),
            as: :launch_script
          )
        )
        |> assign(
          :launch_diagnostic_form,
          to_form(
            Map.put(
              socket.assigns.launch_diagnostic_form.params,
              "target_query",
              default_target_query
            ),
            as: :launch_diagnostic
          )
        )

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

      case Ncm.search_configs(scope, q, target: target, device_uid: socket.assigns.device_uid) do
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
      opts = [
        stanza_kind: params["stanza_kind"],
        parent_stanza_key: params["parent_stanza_key"],
        stanza_key: params["stanza_key"]
      ]

      case Ncm.diff_revisions(scope, from_id, to_id, opts) do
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

  def handle_event("set_diff_mode", %{"mode" => mode}, socket) when mode in ["unified", "side_by_side"] do
    {:noreply, assign(socket, :diff_mode, mode)}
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

  def handle_event("restore_revision", %{"id" => rev_id, "device_uid" => device_uid}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.restore") do
      case Ncm.restore_revision(scope, rev_id, device_uid) do
        {:ok, exec, _targets} ->
          {:noreply,
           socket
           |> put_flash(:info, "Queued literal restore rollout #{String.slice(to_string(exec.id), 0, 8)}")
           |> assign(:active_tab, "executions")
           |> load_tab_async("executions")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Restore failed: #{inspect(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.configs.restore permission")}
    end
  end

  def handle_event("save_script", %{"script" => params}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.scripts.execute") do
      with {:ok, vars} <- decode_variables_list(params["variables_json"]),
           syntaxes = parse_syntaxes(params["vendor_syntaxes"]),
           attrs = %{
             name: params["name"],
             cli_template: params["cli_template"],
             vendor_syntaxes: syntaxes,
             variables: vars
           },
           {:ok, _script} <- Ncm.create_script(scope, attrs) do
        {:noreply,
         socket
         |> put_flash(:info, "Command script saved")
         |> load_tab_async("scripts")}
      else
        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to save script: #{format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.scripts.execute permission")}
    end
  end

  def handle_event("launch_script", %{"launch_script" => params}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.scripts.execute") do
      with {:ok, target_query} <- require_target_query(params["target_query"], socket.assigns.device_uid),
           {:ok, vars} <- decode_variables_map(params["variables_json"]),
           {:ok, exec, _targets} <-
             Ncm.launch_execution(
               scope,
               %{
                 kind: :script,
                 script_id: params["script_id"],
                 target_query: target_query,
                 vendor_syntax: params["vendor_syntax"],
                 variables: vars,
                 canary_count: parse_int(params["canary_count"], 1),
                 max_concurrency: parse_int(params["max_concurrency"], 4)
               },
               []
             ) do
        {:noreply,
         socket
         |> put_flash(:info, "Launched script rollout #{String.slice(to_string(exec.id), 0, 8)}")
         |> assign(:active_tab, "executions")
         |> load_tab_async("executions")}
      else
        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Script launch failed: #{format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.scripts.execute permission")}
    end
  end

  def handle_event("save_diagnostic", %{"diagnostic" => params}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.diagnostics.run") do
      with {:ok, vars} <- decode_variables_list(params["variables_json"]),
           syntaxes = parse_syntaxes(params["vendor_syntaxes"]),
           attrs = %{
             name: params["name"],
             cli_template: params["cli_template"],
             vendor_syntaxes: syntaxes,
             variables: vars
           },
           {:ok, _diag} <- Ncm.create_diagnostic(scope, attrs) do
        {:noreply,
         socket
         |> put_flash(:info, "Diagnostic saved")
         |> load_tab_async("diagnostics")}
      else
        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to save diagnostic: #{format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.diagnostics.run permission")}
    end
  end

  def handle_event("launch_diagnostic", %{"launch_diagnostic" => params}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.diagnostics.run") do
      with {:ok, target_query} <- require_target_query(params["target_query"], socket.assigns.device_uid),
           {:ok, vars} <- decode_variables_map(params["variables_json"]),
           {:ok, exec, _targets} <-
             Ncm.launch_execution(
               scope,
               %{
                 kind: :diagnostic,
                 diagnostic_id: params["diagnostic_id"],
                 target_query: target_query,
                 vendor_syntax: params["vendor_syntax"],
                 variables: vars,
                 canary_count: 0,
                 max_concurrency: 4
               },
               []
             ) do
        {:noreply,
         socket
         |> put_flash(:info, "Launched diagnostic #{String.slice(to_string(exec.id), 0, 8)}")
         |> assign(:active_tab, "executions")
         |> load_tab_async("executions")}
      else
        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Diagnostic launch failed: #{format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.diagnostics.run permission")}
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

  def handle_event("inspect_execution", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      case Ncm.get_execution(scope, id) do
        {:ok, %{execution: exec, targets: targets}} ->
          {:noreply,
           socket
           |> assign(:selected_execution, exec)
           |> assign(:selected_execution_targets, targets)}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, format_error(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized")}
    end
  end

  def handle_event("approve_execution", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.restore") do
      case Ncm.approve_execution(scope, id) do
        {:ok, _} ->
          {:noreply,
           socket
           |> put_flash(:info, "Rollout approved")
           |> maybe_refresh_selected_execution(id)
           |> load_tab_async("executions")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, format_error(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.configs.restore permission")}
    end
  end

  def handle_event("pause_execution", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case Ncm.pause_execution(scope, id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Rollout paused")
         |> maybe_refresh_selected_execution(id)
         |> load_tab_async("executions")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, format_error(reason))}
    end
  end

  def handle_event("resume_execution", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case Ncm.resume_execution(scope, id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Rollout resumed")
         |> maybe_refresh_selected_execution(id)
         |> load_tab_async("executions")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, format_error(reason))}
    end
  end

  def handle_event("cancel_execution", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case Ncm.cancel_execution(scope, id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, "Rollout cancelled")
         |> maybe_refresh_selected_execution(id)
         |> load_tab_async("executions")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, format_error(reason))}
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
                  <div class="space-y-2 text-xs">
                    <%= for stanza <- @stanzas do %>
                      <div class="rounded-sr-control border border-sr-line bg-sr-canvas p-2">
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
                class="grid gap-3 rounded-sr-panel border border-sr-line bg-sr-surface p-4 md:grid-cols-3"
              >
                <.input
                  field={@diff_form[:from]}
                  type="select"
                  label="From Revision"
                  options={revision_picker_options(@revisions)}
                />
                <.input
                  field={@diff_form[:to]}
                  type="select"
                  label="To Revision"
                  options={revision_picker_options(@revisions)}
                />
                <.input
                  field={@diff_form[:stanza_kind]}
                  type="text"
                  label="Stanza Kind (optional)"
                  placeholder="e.g. address_family"
                />
                <.input
                  field={@diff_form[:parent_stanza_key]}
                  type="text"
                  label="Parent Stanza Key (optional)"
                  placeholder="e.g. router_bgp:64496"
                />
                <.input
                  field={@diff_form[:stanza_key]}
                  type="text"
                  label="Stanza Key (optional)"
                  placeholder="e.g. ipv4 unicast"
                />
                <div class="flex items-end">
                  <button
                    type="submit"
                    class="rounded-sr-control bg-sr-brand px-4 py-2 text-sm font-medium text-white"
                  >Compare</button>
                </div>
              </.form>
              <%= if @diff_result do %>
                <div class="space-y-4 rounded-sr-panel border border-sr-line bg-sr-surface p-4">
                  <div class="flex flex-wrap items-center justify-between gap-3">
                    <div class="text-xs font-medium text-sr-muted">
                      +{@diff_result["lines_added"]} / -{@diff_result["lines_removed"]}
                    </div>
                    <div class="flex items-center gap-2">
                      <button
                        id="ncm-diff-unified"
                        type="button"
                        phx-click="set_diff_mode"
                        phx-value-mode="unified"
                        class={[
                          "rounded-sr-control px-2.5 py-1 text-xs font-medium",
                          if(@diff_mode == "unified",
                            do: "bg-sr-brand text-white",
                            else: "border border-sr-line bg-sr-canvas text-sr-ink"
                          )
                        ]}
                      >
                        Unified
                      </button>
                      <button
                        id="ncm-diff-side-by-side"
                        type="button"
                        phx-click="set_diff_mode"
                        phx-value-mode="side_by_side"
                        class={[
                          "rounded-sr-control px-2.5 py-1 text-xs font-medium",
                          if(@diff_mode == "side_by_side",
                            do: "bg-sr-brand text-white",
                            else: "border border-sr-line bg-sr-canvas text-sr-ink"
                          )
                        ]}
                      >
                        Side by Side
                      </button>
                      <button
                        id="ncm-copy-patch"
                        type="button"
                        phx-hook=".NcmCopyPatch"
                        data-patch={@diff_result["unified_patch"] || ""}
                        class="inline-flex items-center gap-1 rounded-sr-control border border-sr-line bg-sr-canvas px-2.5 py-1 text-xs font-medium text-sr-ink hover:bg-sr-surface"
                      >
                        <.icon name="hero-clipboard-document" class="h-3.5 w-3.5" />
                        <span data-copy-label>Copy Patch</span>
                      </button>
                    </div>
                  </div>
                  <%= if @diff_mode == "side_by_side" do %>
                    <div class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-canvas font-mono text-xs">
                      <%= for hunk <- @diff_result["hunks"] || [] do %>
                        <div class="border-b border-sr-line bg-sr-surface px-3 py-1 text-[11px] text-sr-muted">
                          @@ -{hunk["old_start"]},{hunk["old_count"]} +{hunk["new_start"]},{hunk[
                            "new_count"
                          ]} @@
                        </div>
                        <div class="grid grid-cols-2 divide-x divide-sr-line">
                          <div>
                            <%= for line <- hunk["lines"] || [] do %>
                              <div class={[
                                "flex gap-2 px-2 py-0.5 whitespace-pre",
                                line["kind"] == "removed" && "bg-red-500/10 text-red-800",
                                line["kind"] == "added" && "text-sr-muted/40"
                              ]}>
                                <span class="w-8 select-none text-right text-sr-muted">{line[
                                  "old_line"
                                ] || ""}</span>
                                <span class="flex-1">{if(line["kind"] == "added",
                                  do: "",
                                  else: line["text"]
                                )}</span>
                              </div>
                            <% end %>
                          </div>
                          <div>
                            <%= for line <- hunk["lines"] || [] do %>
                              <div class={[
                                "flex gap-2 px-2 py-0.5 whitespace-pre",
                                line["kind"] == "added" && "bg-emerald-500/10 text-emerald-800",
                                line["kind"] == "removed" && "text-sr-muted/40"
                              ]}>
                                <span class="w-8 select-none text-right text-sr-muted">{line[
                                  "new_line"
                                ] || ""}</span>
                                <span class="flex-1">{if(line["kind"] == "removed",
                                  do: "",
                                  else: line["text"]
                                )}</span>
                              </div>
                            <% end %>
                          </div>
                        </div>
                      <% end %>
                    </div>
                  <% else %>
                    <div class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-canvas font-mono text-xs">
                      <%= for hunk <- @diff_result["hunks"] || [] do %>
                        <div class="border-b border-sr-line bg-sr-surface px-3 py-1 text-[11px] text-sr-muted">
                          @@ -{hunk["old_start"]},{hunk["old_count"]} +{hunk["new_start"]},{hunk[
                            "new_count"
                          ]} @@
                        </div>
                        <%= for line <- hunk["lines"] || [] do %>
                          <div class={[
                            "flex gap-3 px-3 py-0.5 whitespace-pre",
                            line["kind"] == "added" && "bg-emerald-500/10 text-emerald-800",
                            line["kind"] == "removed" && "bg-red-500/10 text-red-800"
                          ]}>
                            <span class="w-10 select-none text-right text-sr-muted">{line["old_line"] ||
                              ""}</span>
                            <span class="w-10 select-none text-right text-sr-muted">{line["new_line"] ||
                              ""}</span>
                            <span class="flex-1">
                              <%= if (line["word_spans"] || []) != [] do %>
                                <%= for span <- line["word_spans"] do %>
                                  <span class={[
                                    span["kind"] == "added" &&
                                      "rounded bg-emerald-500/25 font-semibold",
                                    span["kind"] == "removed" && "rounded bg-red-500/25 font-semibold"
                                  ]}>{span["text"]}</span>
                                <% end %>
                              <% else %>
                                {line["text"]}
                              <% end %>
                            </span>
                          </div>
                        <% end %>
                      <% end %>
                    </div>
                  <% end %>
                  <details class="text-xs">
                    <summary class="cursor-pointer font-medium text-sr-ink">Unified Patch</summary>
                    <pre class="mt-2 overflow-x-auto rounded-sr-control border border-sr-line bg-sr-canvas p-3 font-mono text-xs">{@diff_result["unified_patch"]}</pre>
                  </details>
                </div>
                <script :type={Phoenix.LiveView.ColocatedHook} name=".NcmCopyPatch">
                  export default {
                    mounted() {
                      this.onClick = async () => {
                        const patch = this.el.dataset.patch || ""
                        const label = this.el.querySelector("[data-copy-label]")
                        try {
                          await navigator.clipboard.writeText(patch)
                          if (label) {
                            const prev = label.textContent
                            label.textContent = "Copied"
                            setTimeout(() => { label.textContent = prev }, 1500)
                          }
                        } catch (_) {
                          if (label) label.textContent = "Copy failed"
                        }
                      }
                      this.el.addEventListener("click", this.onClick)
                    },
                    destroyed() {
                      if (this.onClick) this.el.removeEventListener("click", this.onClick)
                    }
                  }
                </script>
              <% end %>
            </div>
          <% @active_tab == "scripts" -> %>
            <div class="grid gap-4 lg:grid-cols-2">
              <div class="space-y-4">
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
                <%= if @can_exec_script && @scripts != [] do %>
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
                      options={Enum.map(@scripts, &{&1.name, &1.id})}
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
          <% @active_tab == "diagnostics" -> %>
            <div class="grid gap-4 lg:grid-cols-2">
              <div class="space-y-4">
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
                <%= if @can_run_diag && @diagnostics != [] do %>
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
                      options={Enum.map(@diagnostics, &{&1.name, &1.id})}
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
          <% @active_tab == "executions" -> %>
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
                        <th>Canary</th>
                        <th>Phase</th>
                        <th>Attempts</th>
                        <th>Return ID</th>
                        <th>Output / Error</th>
                      </tr>
                    </thead>
                    <tbody>
                      <%= for t <- @selected_execution_targets do %>
                        <tr>
                          <td class="font-mono text-xs">{t.device_uid}</td>
                          <td class="font-mono text-xs">{t.host}</td>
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
                      <% end %>
                    </tbody>
                  </table>
                </div>
              <% end %>
            </div>
          <% @active_tab == "compliance" -> %>
            <div class="grid gap-4 lg:grid-cols-2">
              <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
                <h2 class="mb-3 text-sm font-semibold text-sr-ink">Policy Packs</h2>
                <div class="space-y-2">
                  <%= for p <- @compliance_packs do %>
                    <div class="rounded-sr-control border border-sr-line bg-sr-canvas p-3">
                      <div class="font-medium text-sr-ink">{p.name}</div>
                      <p class="text-xs text-sr-muted">{p.description}</p>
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
        "compare" -> Ncm.list_revisions(scope, device_uid: device_uid)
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
  defp apply_loaded(socket, "compare", {:ok, rows}), do: assign(socket, :revisions, rows)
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

  defp revision_picker_options(revisions) do
    [
      {"Select a revision...", ""}
      | Enum.map(revisions, fn r ->
          {"#{r.device_uid} (#{r.config_kind} / #{String.slice(r.content_hash, 0, 8)})", r.id}
        end)
    ]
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

  defp maybe_refresh_selected_execution(
         %{assigns: %{selected_execution: %{id: selected_id}, current_scope: scope}} = socket,
         id
       ) do
    if to_string(selected_id) == to_string(id) do
      case Ncm.get_execution(scope, id) do
        {:ok, %{execution: exec, targets: targets}} ->
          socket
          |> assign(:selected_execution, exec)
          |> assign(:selected_execution_targets, targets)

        _ ->
          socket
      end
    else
      socket
    end
  end

  defp maybe_refresh_selected_execution(socket, _id), do: socket

  defp decode_variables_list(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      {:ok, []}
    else
      case Jason.decode(trimmed) do
        {:ok, list} when is_list(list) ->
          if Enum.all?(list, &is_map/1) do
            {:ok, list}
          else
            {:error, "variables JSON must be an array of objects"}
          end

        {:ok, _} ->
          {:error, "variables JSON must be a JSON array"}

        {:error, _err} ->
          {:error, "invalid variables JSON"}
      end
    end
  end

  defp decode_variables_list(_), do: {:error, "invalid variables JSON"}

  defp decode_variables_map(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      {:ok, %{}}
    else
      case Jason.decode(trimmed) do
        {:ok, map} when is_map(map) -> {:ok, map}
        {:ok, _} -> {:error, "runtime variables JSON must be an object"}
        {:error, _err} -> {:error, "invalid runtime variables JSON"}
      end
    end
  end

  defp decode_variables_map(_), do: {:error, "invalid runtime variables JSON"}

  defp parse_syntaxes(raw) when is_binary(raw) do
    raw
    |> String.split(",", trim: true)
    |> Enum.map(&ChasmCompiler.normalize_vendor/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp parse_syntaxes(_), do: []

  defp require_target_query(query, device_uid) do
    trimmed = String.trim(query || "")

    cond do
      trimmed != "" -> {:ok, trimmed}
      is_binary(device_uid) and device_uid != "" -> {:ok, "in:devices uid:#{device_uid}"}
      true -> {:error, "explicit target_query is required for fleet operations"}
    end
  end

  defp parse_int(val, default) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp parse_int(val, _default) when is_integer(val), do: val
  defp parse_int(_, default), do: default

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end
