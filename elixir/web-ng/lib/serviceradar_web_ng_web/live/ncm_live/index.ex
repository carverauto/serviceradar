defmodule ServiceRadarWebNGWeb.NcmLive.Index do
  @moduledoc """
  Fleet and per-device Network Configuration Management (NCM) workspace.

  Routes:
  - `/ncm` and `/ncm/:tab` (tabs: `backups`, `changes`, `search`, `compare`,
    `scripts`, `diagnostics`, `executions`, `compliance`)
  - `/devices/:uid/configs` (per-device Config Backups/Diff/Stanzas view)

  Delegates authorization and domain actions to `ServiceRadarWebNG.Ncm`, form
  helpers to `NcmLive.Forms`, event handling to `NcmLive.Events`, and tab UIs
  to focused component modules.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadarWebNG.Ncm
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.NcmLive.BackupsComponents
  alias ServiceRadarWebNGWeb.NcmLive.ComplianceComponents
  alias ServiceRadarWebNGWeb.NcmLive.CredentialComponents
  alias ServiceRadarWebNGWeb.NcmLive.DiffComponents
  alias ServiceRadarWebNGWeb.NcmLive.Events
  alias ServiceRadarWebNGWeb.NcmLive.ExecutionsComponents
  alias ServiceRadarWebNGWeb.NcmLive.Forms
  alias ServiceRadarWebNGWeb.NcmLive.ProfilesComponents
  alias ServiceRadarWebNGWeb.NcmLive.ScriptsComponents

  @tabs [
    {"backups", "Config Backups"},
    {"changes", "Recent Changes"},
    {"search", "Config Search"},
    {"compare", "Compare / Diff"},
    {"profiles", "Profiles"},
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
     |> stream(:stanzas, [])
     |> assign(:selected_revision, nil)
     |> assign(:gnmi_capabilities, nil)
     |> assign(:script_preview, nil)
     |> assign(:diagnostic_preview, nil)
     |> assign(:preview_variables_json, "{}")
     |> assign(:diff_result, nil)
     |> assign(:diff_mode, "unified")
     |> assign(:search_results, [])
     |> stream(:scripts, [])
     |> assign(:script_options, [])
     |> stream(:diagnostics, [])
     |> assign(:diagnostic_options, [])
     |> assign(:executions, [])
     |> assign(:selected_execution, nil)
     |> stream(:selected_execution_targets, [])
     |> stream(:compliance_packs, [])
     |> assign(:compliance_results, [])
     |> assign(:profiles, [])
     |> assign(:can_run_diag, false)
     |> assign(:can_exec_script, false)
     |> assign(:can_restore, false)
     |> assign(:can_manage_credentials, false)
     |> assign(:effective_credential, nil)
     |> assign(:show_override_form, false)
     |> Forms.assign_initial_forms()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.configs.view") do
      device_uid = params["uid"] || params["device_uid"]
      device_changed? = device_uid != socket.assigns.device_uid
      tab = normalize_tab(params["tab"] || "backups")

      default_target_query =
        if is_binary(device_uid) and device_uid != "", do: "in:devices uid:#{device_uid}", else: ""

      socket =
        socket
        |> assign(:device_uid, device_uid)
        |> then(fn s ->
          if device_changed?, do: assign(s, :effective_credential, nil), else: s
        end)
        |> assign(:active_tab, tab)
        |> assign(:can_run_diag, RBAC.can?(scope, "ncm.diagnostics.run"))
        |> assign(:can_exec_script, RBAC.can?(scope, "ncm.scripts.execute"))
        |> assign(:can_restore, RBAC.can?(scope, "ncm.configs.restore"))
        |> assign(:can_manage_credentials, RBAC.can?(scope, "settings.credentials.manage"))
        |> assign(:error, nil)
        |> assign(
          :launch_script_form,
          to_form(
            Map.put(
              socket.assigns.launch_script_form.params,
              "target_query",
              default_target_query
            ),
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
        {:noreply, Events.load_tab_async(socket, tab)}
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
  def handle_event("search_configs", %{"search" => params}, socket), do: Events.handle_search(params, socket)

  def handle_event("run_diff", %{"diff" => params}, socket), do: Events.handle_diff(params, socket)

  def handle_event("set_diff_mode", %{"mode" => mode}, socket) when mode in ["unified", "side_by_side", "semantic"] do
    socket = assign(socket, :diff_mode, mode)
    params = socket.assigns.diff_form.params || %{}

    if is_binary(params["from"]) and params["from"] != "" and is_binary(params["to"]) and params["to"] != "" do
      Events.handle_diff(params, socket)
    else
      {:noreply, socket}
    end
  end

  def handle_event("update_preview_variables", %{"preview" => %{"variables_json" => raw}}, socket) do
    {:noreply,
     socket
     |> assign(:preview_variables_json, raw || "{}")
     |> assign(:script_preview, nil)
     |> assign(:diagnostic_preview, nil)}
  end

  def handle_event("update_preview_variables", %{"launch_script" => %{"variables_json" => raw}}, socket) do
    {:noreply,
     socket
     |> assign(:preview_variables_json, raw || "{}")
     |> assign(:script_preview, nil)}
  end

  def handle_event("update_preview_variables", %{"launch_diagnostic" => %{"variables_json" => raw}}, socket) do
    {:noreply,
     socket
     |> assign(:preview_variables_json, raw || "{}")
     |> assign(:diagnostic_preview, nil)}
  end

  def handle_event("preview_script", %{"id" => id} = params, socket), do: Events.handle_preview_script(id, params, socket)

  def handle_event("preview_diagnostic", %{"id" => id} = params, socket),
    do: Events.handle_preview_diagnostic(id, params, socket)

  def handle_event("probe_capabilities", %{"device_uid" => device_uid}, socket),
    do: Events.handle_probe_capabilities(device_uid, socket)

  def handle_event("toggle_gnmi_write", %{"device_uid" => device_uid, "enabled" => enabled}, socket),
    do: Events.handle_toggle_gnmi_write(device_uid, enabled, socket)

  def handle_event("add_gnmi_op", _params, socket),
    do: {:noreply, assign(socket, :gnmi_op_rows, socket.assigns.gnmi_op_rows ++ [Forms.default_gnmi_op_row()])}

  def handle_event("remove_gnmi_op", %{"index" => idx_str}, socket) do
    idx = Forms.parse_int(idx_str, -1)
    rows = if idx >= 0, do: List.delete_at(socket.assigns.gnmi_op_rows, idx), else: socket.assigns.gnmi_op_rows
    {:noreply, assign(socket, :gnmi_op_rows, rows)}
  end

  def handle_event("sync_script_form", %{"script" => params}, socket) do
    rows =
      case params["gnmi_ops"] do
        raw when is_map(raw) -> Forms.extract_indexed_rows(raw)
        _ -> socket.assigns.gnmi_op_rows
      end

    {:noreply, socket |> assign(:script_form, to_form(params, as: :script)) |> assign(:gnmi_op_rows, rows)}
  end

  def handle_event("add_gnmi_diag_path", _params, socket),
    do: {:noreply, assign(socket, :gnmi_diag_paths, socket.assigns.gnmi_diag_paths ++ ["/system/config"])}

  def handle_event("remove_gnmi_diag_path", %{"index" => idx_str}, socket) do
    idx = Forms.parse_int(idx_str, -1)
    paths = if idx >= 0, do: List.delete_at(socket.assigns.gnmi_diag_paths, idx), else: socket.assigns.gnmi_diag_paths
    {:noreply, assign(socket, :gnmi_diag_paths, paths)}
  end

  def handle_event("sync_diagnostic_form", %{"diagnostic" => params}, socket) do
    paths =
      case params["gnmi_path_rows"] do
        raw when is_map(raw) -> Forms.extract_indexed_rows(raw)
        _ -> socket.assigns.gnmi_diag_paths
      end

    {:noreply, socket |> assign(:diagnostic_form, to_form(params, as: :diagnostic)) |> assign(:gnmi_diag_paths, paths)}
  end

  def handle_event("backup_now", %{"device_uid" => device_uid}, socket), do: Events.handle_backup_now(device_uid, socket)

  def handle_event("restore_revision", %{"id" => rev_id, "device_uid" => device_uid}, socket),
    do: Events.handle_restore(rev_id, device_uid, socket)

  def handle_event("save_profile", %{"profile" => params}, socket), do: Events.handle_save_profile(params, socket)

  def handle_event("toggle_supersede_external_ncm", %{"id" => id, "enabled" => enabled}, socket),
    do: Events.handle_toggle_supersede_external_ncm(id, enabled, socket)

  def handle_event("save_script", %{"script" => params}, socket), do: Events.handle_save_script(params, socket)

  def handle_event("launch_script", %{"launch_script" => params}, socket), do: Events.handle_launch_script(params, socket)

  def handle_event("save_diagnostic", %{"diagnostic" => params}, socket),
    do: Events.handle_save_diagnostic(params, socket)

  def handle_event("launch_diagnostic", %{"launch_diagnostic" => params}, socket),
    do: Events.handle_launch_diagnostic(params, socket)

  def handle_event("select_revision", %{"id" => rev_id}, socket), do: Events.handle_select_revision(rev_id, socket)

  def handle_event("inspect_execution", %{"id" => id}, socket), do: Events.handle_inspect_execution(id, socket)

  def handle_event("approve_execution", %{"id" => id}, socket) do
    if RBAC.can?(socket.assigns.current_scope, "ncm.configs.restore") do
      Events.run_execution_action(socket, id, "Rollout approved", &Ncm.approve_execution/2)
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.configs.restore permission")}
    end
  end

  def handle_event("pause_execution", %{"id" => id}, socket),
    do: Events.run_execution_action(socket, id, "Rollout paused", &Ncm.pause_execution/2)

  def handle_event("resume_execution", %{"id" => id}, socket),
    do: Events.run_execution_action(socket, id, "Rollout resumed", &Ncm.resume_execution/2)

  def handle_event("cancel_execution", %{"id" => id}, socket),
    do: Events.run_execution_action(socket, id, "Rollout cancelled", &Ncm.cancel_execution/2)

  def handle_event("test_access", %{"device_uid" => device_uid}, socket),
    do: Events.handle_test_access(device_uid, socket)

  def handle_event("toggle_credential_override", _params, socket),
    do: {:noreply, assign(socket, :show_override_form, not socket.assigns.show_override_form)}

  def handle_event("save_credential_override", %{"credential_override" => params}, socket),
    do: Events.handle_save_credential_override(params, socket)

  @impl true
  def handle_async(:ncm_effective_credential, {:ok, {:ok, summary}}, socket),
    do: {:noreply, assign(socket, :effective_credential, summary)}

  def handle_async(:ncm_effective_credential, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, :effective_credential, {:error, reason})}

  def handle_async(:ncm_effective_credential, {:exit, reason}, socket),
    do: {:noreply, assign(socket, :effective_credential, {:error, reason})}

  def handle_async({:ncm_load, tab}, {:ok, data}, socket),
    do: {:noreply, socket |> assign(:loading, false) |> Events.apply_loaded(tab, data)}

  def handle_async({:ncm_load, _tab}, {:exit, reason}, socket),
    do: {:noreply, socket |> assign(:loading, false) |> assign(:error, inspect(reason))}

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

        <%= if @device_uid do %>
          <CredentialComponents.effective_credential_panel
            device_uid={@device_uid}
            effective_credential={@effective_credential}
            can_run_diag={@can_run_diag}
            can_manage_credentials={@can_manage_credentials}
            show_override_form={@show_override_form}
            override_form={@credential_override_form}
          />
        <% end %>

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

        <%= case @active_tab do %>
          <% "backups" -> %>
            <BackupsComponents.backups_panel
              revisions={@revisions}
              selected_revision={@selected_revision}
              stanzas={@streams.stanzas}
              can_restore={@can_restore}
              can_run_diag={@can_run_diag}
              device_uid={@device_uid}
              capabilities={@gnmi_capabilities}
            />
          <% "changes" -> %>
            <BackupsComponents.changes_panel captures={@captures} />
          <% "search" -> %>
            <BackupsComponents.search_panel
              search_form={@search_form}
              search_results={@search_results}
            />
          <% "compare" -> %>
            <DiffComponents.compare_panel
              diff_form={@diff_form}
              revisions={@revisions}
              diff_result={@diff_result}
              diff_mode={@diff_mode}
            />
          <% "profiles" -> %>
            <ProfilesComponents.profiles_panel
              profiles={@profiles}
              profile_form={@profile_form}
              vendor_options={@vendor_options}
              can_manage={@can_exec_script}
            />
          <% "scripts" -> %>
            <ScriptsComponents.scripts_panel
              scripts={@streams.scripts}
              script_options={@script_options}
              vendor_options={@vendor_options}
              can_exec_script={@can_exec_script}
              script_form={@script_form}
              launch_script_form={@launch_script_form}
              script_preview={@script_preview}
              preview_variables_json={@preview_variables_json}
              gnmi_op_rows={@gnmi_op_rows}
            />
          <% "diagnostics" -> %>
            <ScriptsComponents.diagnostics_panel
              diagnostics={@streams.diagnostics}
              diagnostic_options={@diagnostic_options}
              vendor_options={@vendor_options}
              can_run_diag={@can_run_diag}
              diagnostic_form={@diagnostic_form}
              launch_diagnostic_form={@launch_diagnostic_form}
              diagnostic_preview={@diagnostic_preview}
              preview_variables_json={@preview_variables_json}
              gnmi_diag_paths={@gnmi_diag_paths}
            />
          <% "executions" -> %>
            <ExecutionsComponents.executions_panel
              executions={@executions}
              selected_execution={@selected_execution}
              selected_execution_targets={@streams.selected_execution_targets}
              can_run_diag={@can_run_diag}
              can_exec_script={@can_exec_script}
              can_restore={@can_restore}
            />
          <% "compliance" -> %>
            <ComplianceComponents.compliance_panel
              compliance_packs={@streams.compliance_packs}
              compliance_results={@compliance_results}
            />
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  defp normalize_tab(tab) when tab in @valid_tabs, do: tab
  defp normalize_tab(_), do: "backups"
end
