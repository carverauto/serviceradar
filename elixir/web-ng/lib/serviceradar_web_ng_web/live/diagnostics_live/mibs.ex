defmodule ServiceRadarWebNGWeb.DiagnosticsLive.Mibs do
  @moduledoc """
  MIB Browser LiveView at `/diagnostics/mibs`.

  Gated on `snmp.mibs.view`; notification severity overrides require
  `settings.snmp_mibs.manage`. All reads and mutations go through the shared
  `ServiceRadar.SNMP.MibLibrary` facade.
  """

  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.UIComponents

  alias ServiceRadar.SNMP.MibLibrary
  alias ServiceRadar.SNMP.Mibs.MibSeverityOverride
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DiagnosticsLive.MibWalkEvents
  alias ServiceRadarWebNGWeb.DiagnosticsLive.MibWalkPanel

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    can_view? = RBAC.can?(scope, "snmp.mibs.view")
    can_manage? = RBAC.can?(scope, "settings.snmp_mibs.manage")
    can_walk? = RBAC.can?(scope, "snmp.walk.run")

    {:ok,
     socket
     |> assign(:page_title, "MIB Browser")
     |> assign(:can_view?, can_view?)
     |> assign(:can_manage?, can_manage?)
     |> assign(:can_walk?, can_walk?)
     |> assign(:walk, MibWalkEvents.initial_state())
     |> assign(:context_device_uid, nil)
     |> assign(:search_query, "")
     |> assign(:tree_nodes, [])
     |> assign(:expanded_oids, MapSet.new())
     |> assign(:children_by_parent, %{})
     |> assign(:search_results, %{objects: [], modules: []})
     |> assign(:selected_oid, nil)
     |> assign(:selected_object, nil)
     |> assign(:catalog_status, nil)
     |> assign(:error, nil)
     |> assign(:severity_form, to_form(%{"severity" => "informational", "reason" => ""}, as: :severity))
     |> assign(:allowed_severities, MibSeverityOverride.allowed_severities())}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    if connected?(socket) and socket.assigns.can_view? do
      socket = load_initial_data(socket)
      device_uid = normalize_param(params["device_uid"])
      prev_device_uid = socket.assigns[:context_device_uid]

      socket =
        if is_binary(device_uid) do
          socket
          |> assign(:context_device_uid, device_uid)
          |> maybe_preselect_walk_device(device_uid, prev_device_uid)
        else
          socket
        end

      socket =
        case normalize_param(params["oid"]) do
          oid when is_binary(oid) -> select_object(socket, oid)
          _ -> socket
        end

      socket =
        if params["walk"] in ["1", "true"] and socket.assigns.can_walk? do
          MibWalkEvents.open_panel(socket)
        else
          socket
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("search", %{"query" => query}, socket) do
    trimmed = String.trim(query || "")

    if trimmed == "" do
      {:noreply,
       socket
       |> assign(:search_query, "")
       |> assign(:search_results, %{objects: [], modules: []})
       |> assign(:error, nil)}
    else
      case library_module().search(socket.assigns.current_scope, trimmed, limit: 50) do
        {:ok, results} ->
          {:noreply,
           socket
           |> assign(:search_query, trimmed)
           |> assign(:search_results, results)
           |> assign(:error, nil)}

        {:error, reason} ->
          {:noreply, assign(socket, :error, format_error(reason))}
      end
    end
  end

  def handle_event("toggle_node", %{"oid" => oid}, socket) do
    expanded = socket.assigns.expanded_oids

    if MapSet.member?(expanded, oid) do
      {:noreply, assign(socket, :expanded_oids, MapSet.delete(expanded, oid))}
    else
      children =
        case library_module().tree_children(socket.assigns.current_scope, oid, limit: 100) do
          {:ok, list} -> list
          {:error, _} -> []
        end

      {:noreply,
       socket
       |> assign(:expanded_oids, MapSet.put(expanded, oid))
       |> assign(:children_by_parent, Map.put(socket.assigns.children_by_parent, oid, children))}
    end
  end

  def handle_event("select_oid", %{"oid" => oid}, socket) do
    params =
      case context_device_uid(socket) do
        uid when is_binary(uid) -> %{oid: oid, device_uid: uid}
        nil -> %{oid: oid}
      end

    {:noreply, push_patch(socket, to: ~p"/diagnostics/mibs?#{params}")}
  end

  def handle_event("set_severity", %{"severity" => params}, socket) do
    if socket.assigns.can_manage? and is_map(socket.assigns.selected_object) do
      obj = socket.assigns.selected_object
      severity = params["severity"] || ""
      reason = params["reason"]

      opts = [
        module_name: obj[:module_name] || "",
        notification_name: obj[:name] || "",
        reason: if(reason in [nil, ""], do: nil, else: reason)
      ]

      case library_module().set_severity_override(socket.assigns.current_scope, obj.oid, severity, opts) do
        {:ok, _override} ->
          {:noreply,
           socket
           |> put_flash(:info, "Notification severity updated to #{severity}.")
           |> select_object(obj.oid)}

        {:error, err} ->
          {:noreply, put_flash(socket, :error, "Failed to update severity: #{format_error(err)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Insufficient permissions to override severity.")}
    end
  end

  def handle_event("clear_severity", _params, socket) do
    if socket.assigns.can_manage? and is_map(socket.assigns.selected_object) do
      oid = socket.assigns.selected_object.oid

      case library_module().clear_severity_override(socket.assigns.current_scope, oid) do
        :ok ->
          {:noreply,
           socket
           |> put_flash(:info, "Severity override cleared.")
           |> select_object(oid)}

        {:error, err} ->
          {:noreply, put_flash(socket, :error, "Failed to clear severity override: #{format_error(err)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Insufficient permissions to clear severity override.")}
    end
  end

  @walk_events ~w(toggle_walk_panel walk_search_devices walk_select_device walk_clear_device walk_update_form walk_set_oid walk_run walk_filter_results walk_toggle_raw_oids)

  def handle_event(event, params, socket) when event in @walk_events do
    if socket.assigns.can_walk? do
      socket = MibWalkEvents.dispatch_event(event, params, socket)

      socket =
        if event == "walk_clear_device" do
          assign(socket, :context_device_uid, nil)
        else
          socket
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:load_walk_devices, query}, socket) do
    if socket.assigns.can_walk? do
      {:noreply, MibWalkEvents.finish_loading_devices(socket, query)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:poll_snmp_walk, command_id}, socket) do
    if socket.assigns.can_walk? do
      {:noreply, MibWalkEvents.poll_command(socket, command_id)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:command_result, %{command_type: "snmp.walk"} = msg}, socket) do
    if socket.assigns.can_walk?,
      do: {:noreply, MibWalkEvents.handle_command_result(socket, msg)},
      else: {:noreply, socket}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign_new(:can_walk?, fn -> false end)
      |> assign_new(:walk, fn -> MibWalkPanel.initial_state() end)

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div
        id="mib-browser-page"
        class="mx-auto flex w-full max-w-7xl flex-col gap-5 px-4 py-6 sm:px-6"
      >
        <header class="flex flex-wrap items-center justify-between gap-3 border-b border-sr-line pb-4">
          <div>
            <h1 class="text-xl font-semibold tracking-tight text-sr-ink">SNMP MIB Browser</h1>
            <p class="text-sm text-sr-muted">
              Browse compiled MIB trees, inspect OID metadata, and manage notification severities.
            </p>
          </div>
          <div class="flex flex-wrap items-center gap-2">
            <.ui_badge :if={is_map(@catalog_status) && @catalog_status.shipped} variant="outline">
              Shipped: {@catalog_status.shipped.entry_count} OIDs
            </.ui_badge>
            <.ui_badge :if={is_map(@catalog_status) && @catalog_status.operator} variant="info">
              Operator: {@catalog_status.operator.entry_count} OIDs
            </.ui_badge>
            <.ui_button
              :if={@can_walk?}
              id="mib-walk-toggle-btn"
              type="button"
              variant={if(@walk.open?, do: "soft", else: "primary")}
              size="sm"
              phx-click="toggle_walk_panel"
              phx-disable-with={if(@walk.open?, do: "Hiding…", else: "Opening…")}
            >
              {if(@walk.open?, do: "Hide Walk", else: "Walk Device")}
            </.ui_button>
            <.link
              :if={@can_manage?}
              id="mib-uploads-link"
              navigate={~p"/settings/snmp/mibs"}
              class="inline-flex items-center rounded-sr-control border border-sr-line px-3 py-1.5 text-sm font-medium text-sr-ink hover:bg-sr-subtle/40"
            >
              Manage Uploads
            </.link>
          </div>
        </header>

        <div :if={not @can_view?} id="mib-browser-forbidden" class={ui_alert_class(variant: "error")}>
          <p>You do not have permission to view SNMP MIBs (<code>snmp.mibs.view</code> required).</p>
        </div>

        <div :if={@can_view?} class="space-y-4">
          <div :if={@error} id="mib-browser-error" class={ui_alert_class(variant: "error")}>
            <p>{@error}</p>
          </div>

          <MibWalkPanel.panel
            :if={@can_walk? and @walk.open?}
            walk={@walk}
            selected_oid={@selected_oid}
            selected_object={@selected_object}
          />

          <div class="grid grid-cols-1 gap-4 lg:grid-cols-[20rem_minmax(0,1fr)]">
            <aside class="flex flex-col gap-3 rounded-sr-surface border border-sr-line bg-sr-surface p-3 shadow-sr-surface">
              <form id="mib-search-form" phx-change="search" phx-submit="search" class="space-y-2">
                <.input
                  id="mib-search-input"
                  name="query"
                  value={@search_query}
                  placeholder="Search name, module, or OID..."
                  phx-debounce="250"
                />
              </form>

              <div
                :if={@search_query != ""}
                id="mib-search-results"
                class="space-y-2 overflow-y-auto max-h-[32rem]"
              >
                <p class="text-xs font-medium uppercase tracking-wide text-sr-muted">
                  Search results ({length(@search_results.objects)} objects, {length(
                    @search_results.modules
                  )} modules)
                </p>
                <button
                  :for={obj <- @search_results.objects}
                  id={"mib-result-#{String.replace(obj.oid, ".", "-")}"}
                  type="button"
                  phx-click="select_oid"
                  phx-value-oid={obj.oid}
                  class={[
                    "flex w-full flex-col rounded-sr-control border px-2.5 py-2 text-left transition-colors",
                    if(@selected_oid == obj.oid,
                      do: "border-sr-brand bg-sr-brand/10",
                      else: "border-transparent hover:bg-sr-subtle/40"
                    )
                  ]}
                >
                  <span class="font-mono text-xs font-medium text-sr-ink">{obj.name}</span>
                  <span class="font-mono text-[11px] text-sr-muted">{obj.module_name} · {obj.oid}</span>
                </button>
                <p :if={@search_results.objects == []} class="text-xs text-sr-muted">
                  No matching objects found.
                </p>
              </div>

              <div
                :if={@search_query == ""}
                id="mib-tree-root"
                class="space-y-1 overflow-y-auto max-h-[32rem]"
              >
                <p class="text-xs font-medium uppercase tracking-wide text-sr-muted">OID Tree</p>
                <p :if={@tree_nodes == []} class="text-xs text-sr-muted">
                  No MIB catalog nodes imported yet.
                </p>
                <.tree_node
                  :for={node <- @tree_nodes}
                  node={node}
                  depth={0}
                  expanded_oids={@expanded_oids}
                  children_by_parent={@children_by_parent}
                  selected_oid={@selected_oid}
                />
              </div>
            </aside>

            <section
              id="mib-object-detail"
              class="rounded-sr-surface border border-sr-line bg-sr-surface p-5 shadow-sr-surface"
            >
              <div :if={is_nil(@selected_object)} class="py-12 text-center text-sm text-sr-muted">
                Select an object from the tree or search to inspect its metadata.
              </div>

              <div :if={is_map(@selected_object)} class="space-y-5">
                <div class="flex flex-wrap items-start justify-between gap-3 border-b border-sr-line pb-4">
                  <div class="space-y-1">
                    <div class="flex flex-wrap items-center gap-2">
                      <.ui_badge variant="outline">{@selected_object[:kind] || "node"}</.ui_badge>
                      <span class="font-mono text-xs text-sr-muted">{@selected_object[:module_name]}</span>
                    </div>
                    <h2 class="text-lg font-semibold text-sr-ink">
                      {@selected_object[:name] || @selected_object[:oid]}
                    </h2>
                    <code class="font-mono text-xs text-sr-muted">{@selected_object[:oid]}</code>
                  </div>
                  <.ui_badge :if={@selected_object[:severity]} variant="info">
                    Severity: {@selected_object[:severity]}
                  </.ui_badge>
                </div>

                <p :if={@selected_object[:description] not in [nil, ""]} class="text-sm text-sr-ink">
                  {@selected_object[:description]}
                </p>

                <dl class="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-3 text-sm">
                  <div :if={@selected_object[:syntax] not in [nil, ""]}>
                    <dt class="text-xs uppercase tracking-wide text-sr-muted">Syntax</dt>
                    <dd class="font-mono text-sr-ink">{@selected_object[:syntax]}</dd>
                  </div>
                  <div :if={@selected_object[:access] not in [nil, ""]}>
                    <dt class="text-xs uppercase tracking-wide text-sr-muted">Access</dt>
                    <dd class="font-mono text-sr-ink">{@selected_object[:access]}</dd>
                  </div>
                  <div :if={@selected_object[:status] not in [nil, ""]}>
                    <dt class="text-xs uppercase tracking-wide text-sr-muted">Status</dt>
                    <dd class="font-mono text-sr-ink">{@selected_object[:status]}</dd>
                  </div>
                  <div :if={@selected_object[:units] not in [nil, ""]}>
                    <dt class="text-xs uppercase tracking-wide text-sr-muted">Units</dt>
                    <dd class="font-mono text-sr-ink">{@selected_object[:units]}</dd>
                  </div>
                  <div :if={@selected_object[:display_hint] not in [nil, ""]}>
                    <dt class="text-xs uppercase tracking-wide text-sr-muted">Display Hint</dt>
                    <dd class="font-mono text-sr-ink">{@selected_object[:display_hint]}</dd>
                  </div>
                </dl>

                <div :if={map_size(@selected_object[:enumerations] || %{}) > 0} class="space-y-2">
                  <h3 class="text-xs font-medium uppercase tracking-wide text-sr-muted">
                    Enumerations
                  </h3>
                  <div class="overflow-x-auto rounded-sr-control border border-sr-line">
                    <table class="min-w-full divide-y divide-sr-line text-sm">
                      <tbody class="divide-y divide-sr-line">
                        <tr :for={{val, label} <- @selected_object[:enumerations]}>
                          <td class="px-3 py-1.5 font-mono text-xs text-sr-muted">{val}</td>
                          <td class="px-3 py-1.5 font-mono text-xs text-sr-ink">{label}</td>
                        </tr>
                      </tbody>
                    </table>
                  </div>
                </div>

                <div
                  :if={@can_manage? and @selected_object[:kind] == "notification"}
                  class="space-y-3 border-t border-sr-line pt-4"
                >
                  <h3 class="text-sm font-semibold text-sr-ink">Severity Override</h3>
                  <.form
                    for={@severity_form}
                    id="mib-severity-form"
                    phx-submit="set_severity"
                    class="flex flex-wrap items-end gap-3"
                  >
                    <div class="min-w-40">
                      <.input
                        field={@severity_form[:severity]}
                        type="select"
                        label="Severity"
                        options={Enum.map(@allowed_severities, &{String.capitalize(&1), &1})}
                      />
                    </div>
                    <div class="min-w-60 flex-1">
                      <.input field={@severity_form[:reason]} type="text" label="Reason (optional)" />
                    </div>
                    <.ui_button id="mib-severity-save" type="submit" variant="primary" size="sm">
                      Save Override
                    </.ui_button>
                    <.ui_button
                      :if={@selected_object[:severity_overridden]}
                      id="mib-severity-clear"
                      type="button"
                      variant="outline"
                      size="sm"
                      phx-click="clear_severity"
                    >
                      Reset to Default
                    </.ui_button>
                  </.form>
                </div>
              </div>
            </section>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  attr :node, :map, required: true
  attr :depth, :integer, required: true
  attr :expanded_oids, :any, required: true
  attr :children_by_parent, :map, required: true
  attr :selected_oid, :string, default: nil

  defp tree_node(assigns) do
    expanded? = MapSet.member?(assigns.expanded_oids, assigns.node.oid)
    children = Map.get(assigns.children_by_parent, assigns.node.oid, [])
    assigns = assigns |> assign(:expanded?, expanded?) |> assign(:children, children)

    ~H"""
    <div style={"padding-left: #{@depth * 12}px"}>
      <div class="flex items-center gap-1">
        <button
          type="button"
          phx-click="toggle_node"
          phx-value-oid={@node.oid}
          class="inline-flex size-5 items-center justify-center rounded text-xs text-sr-muted hover:bg-sr-subtle/50"
          aria-label="Toggle children"
        >
          {if(@expanded?, do: "▾", else: "▸")}
        </button>
        <button
          type="button"
          phx-click="select_oid"
          phx-value-oid={@node.oid}
          class={[
            "flex-1 truncate rounded px-1.5 py-1 text-left font-mono text-xs",
            if(@selected_oid == @node.oid,
              do: "bg-sr-brand/10 font-semibold text-sr-brand",
              else: "text-sr-ink hover:bg-sr-subtle/40"
            )
          ]}
        >
          {@node.name}
        </button>
      </div>
      <%= if @expanded? do %>
        <.tree_node
          :for={child <- @children}
          node={child}
          depth={@depth + 1}
          expanded_oids={@expanded_oids}
          children_by_parent={@children_by_parent}
          selected_oid={@selected_oid}
        />
      <% end %>
    </div>
    """
  end

  defp load_initial_data(socket) do
    scope = socket.assigns.current_scope

    status =
      case library_module().catalog_status(scope) do
        {:ok, s} -> s
        _ -> nil
      end

    tree_nodes =
      case library_module().tree_children(scope, nil, limit: 100) do
        {:ok, nodes} -> nodes
        _ -> []
      end

    socket
    |> assign(:catalog_status, status)
    |> assign(:tree_nodes, tree_nodes)
  end

  defp select_object(socket, oid) do
    case library_module().get_object(socket.assigns.current_scope, oid) do
      {:ok, obj} ->
        form =
          to_form(
            %{
              "severity" => obj[:severity] || "informational",
              "reason" => obj[:severity_override_reason] || ""
            },
            as: :severity
          )

        socket
        |> assign(:selected_oid, obj.oid)
        |> assign(:selected_object, obj)
        |> assign(:severity_form, form)
        |> assign(:error, nil)
        |> MibWalkEvents.sync_selected_oid(obj.oid)

      {:error, :not_found} ->
        socket
        |> assign(:selected_oid, oid)
        |> assign(:selected_object, nil)
        |> assign(:error, "OID #{oid} not found in active catalogs.")

      {:error, reason} ->
        assign(socket, :error, format_error(reason))
    end
  end

  defp maybe_preselect_walk_device(socket, device_uid, prev_device_uid) do
    walk = socket.assigns.walk
    selected = walk.selected_device

    already_selected? = is_map(selected) and Map.get(selected, :uid) == device_uid
    same_context? = prev_device_uid == device_uid and not is_nil(selected)

    if socket.assigns.can_walk? and not already_selected? and not same_context? do
      MibWalkEvents.preselect_device(socket, device_uid)
    else
      socket
    end
  end

  defp context_device_uid(socket) do
    normalize_param(socket.assigns[:context_device_uid])
  end

  defp normalize_param(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_param(_), do: nil

  defp library_module do
    Application.get_env(:serviceradar_web_ng, :snmp_mib_library_module, MibLibrary)
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end
