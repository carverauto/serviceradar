defmodule ServiceRadarWebNGWeb.Settings.WebhooksLive do
  @moduledoc "Manage GitHub webhook endpoints and inspect sanitized delivery receipts."
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Webhooks.Endpoint
  alias ServiceRadar.Webhooks.GitHub
  alias ServiceRadarWebNG.Webhooks
  alias ServiceRadarWebNGWeb.Settings.Shell

  @path "/settings/integrations/webhooks"

  @impl true
  def mount(_, _, socket) do
    scope = socket.assigns.current_scope

    if Webhooks.can_view?(scope) do
      {:ok,
       assign(socket,
         page_title: "Inbound webhooks",
         current_path: @path,
         endpoints: [],
         assignments: [],
         selected: nil,
         health: nil,
         credentials: [],
         receipts: [],
         required: nil,
         editing: false,
         manage: Webhooks.can_manage?(scope),
         keys: Webhooks.can_manage_keys?(scope),
         history: Webhooks.can_view_history?(scope)
       )}
    else
      {:ok, redirect(socket, to: ~p"/settings/profile")}
    end
  end

  @impl true
  def handle_params(params, _, socket) do
    if connected?(socket) do
      {:noreply, socket |> assign(required: required(params["subscription"])) |> load(params["endpoint"])}
    else
      {:noreply, socket}
    end
  end

  defp required(event) do
    if event in GitHub.events(), do: event
  end

  defp load(socket, id) do
    scope = socket.assigns.current_scope
    {:ok, endpoints} = Webhooks.list_endpoints(scope)
    selected = Enum.find(endpoints, &(&1.id == id))

    receipts =
      case selected && Webhooks.list_receipts(scope, selected) do
        {:ok, receipts} -> receipts
        _ -> []
      end

    assign(socket,
      endpoints: endpoints,
      assignments: Webhooks.assignment_options(scope),
      selected: selected,
      health: selected && Webhooks.health(scope, selected),
      credentials: Webhooks.credential_options(scope),
      receipts: receipts,
      editing: false
    )
  end

  @impl true
  def handle_event(event, params, socket) do
    scope = socket.assigns.current_scope

    cond do
      event == "new" and not Webhooks.can_manage_keys?(scope) -> denied(socket)
      event == "edit" and (not Webhooks.can_manage?(scope) or is_nil(socket.assigns.selected)) -> denied(socket)
      true -> manage(event, params, socket)
    end
  end

  defp denied(socket), do: {:noreply, put_flash(socket, :error, "Permission denied")}

  defp manage("new", _, socket), do: {:noreply, assign(socket, editing: true, selected: nil, receipts: [])}
  defp manage("edit", _, socket), do: {:noreply, assign(socket, editing: true)}

  defp manage("save", %{"hook" => params}, socket) do
    scope = socket.assigns.current_scope
    params = Map.put_new(params, "subscriptions", [])

    case socket.assigns.selected do
      nil -> result(socket, :create, Webhooks.create_endpoint(scope, params))
      endpoint -> result(socket, :update, Webhooks.update_endpoint(scope, endpoint, params))
    end
  end

  defp manage("delete", _, socket) do
    result(socket, :delete, Webhooks.delete_endpoint(socket.assigns.current_scope, socket.assigns.selected))
  end

  defp manage("rotate", %{"key" => key}, socket) do
    result(socket, :rotate, Webhooks.rotate(socket.assigns.current_scope, socket.assigns.selected, key))
  end

  defp manage("finish_rotation", _, socket) do
    result(socket, :finish_rotation, Webhooks.finish_rotation(socket.assigns.current_scope, socket.assigns.selected))
  end

  defp manage(_, _, socket), do: denied(socket)

  defp result(socket, action, {:ok, endpoint}) do
    path = if action == :delete, do: @path, else: ~p"/settings/integrations/webhooks?endpoint=#{endpoint.id}"
    {:noreply, socket |> put_flash(:info, "Webhook settings saved") |> push_patch(to: path)}
  end

  defp result(socket, _, {:error, :forbidden}), do: denied(socket)
  defp result(socket, _, {:error, {:invalid, message}}), do: {:noreply, put_flash(socket, :error, message)}

  defp result(socket, _, _) do
    {:noreply, put_flash(socket, :error, "Could not save the webhook. Check your permissions, limits and subscriptions.")}
  end

  defp hook_url(ep) do
    base = ep.external_base || String.replace_prefix(ServiceRadarWebNGWeb.Endpoint.url(), "http://", "https://")
    base <> "/api/webhooks/v1/" <> ep.id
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
        <section class="space-y-5">
          <div class="flex flex-wrap items-center justify-between gap-3">
            <h1 class="text-xl font-semibold">Inbound webhooks</h1>
            <button :if={@manage and @keys} class="btn btn-primary btn-sm" phx-click="new">New GitHub endpoint</button>
          </div>
          <p class="text-sm">
            Receive signed GitHub events. The
            <.link navigate={~p"/settings/catalog"} class="link">GitHub Alerts pack</.link>
            includes paused deployment and workflow rules for all endpoints.
          </p>
          <div :if={@required} class="alert alert-info text-sm">
            <span>
              This rule needs endpoints subscribed to <code>{@required}</code>.
              <span :if={missing(@endpoints, @required) != []}>
                Missing on: {Enum.map_join(missing(@endpoints, @required), ", ", & &1.name)}
              </span>
              <span :if={@endpoints != [] and missing(@endpoints, @required) == []}>
                Every endpoint includes it.
              </span>
            </span>
          </div>
          <p :if={@manage and not @keys}>
            Creating endpoints and rotating keys also requires credential management permission.
          </p>
          <nav class="flex flex-wrap gap-2">
            <.link
              :for={ep <- @endpoints}
              patch={~p"/settings/integrations/webhooks?endpoint=#{ep.id}"}
              class={["btn btn-sm", @selected && @selected.id == ep.id && "btn-active"]}
            >
              {ep.name}
              <span class="badge badge-sm">{if ep.enabled, do: "Enabled", else: "Disabled"}</span>
            </.link>
          </nav>
          <.editor
            :if={@editing}
            endpoint={@selected}
            credentials={@credentials}
            assignments={@assignments}
          />
          <div :if={@selected && !@editing} class="space-y-4 rounded-box border border-base-300 p-5">
            <h2 class="font-semibold">{@selected.name}</h2>
            <p :if={@health.pinged_at} class="text-success">
              Signed GitHub ping verified at {@health.pinged_at} UTC
            </p>
            <p :if={!@health.pinged_at}>Waiting for a signed GitHub ping.</p>
            <div :if={@health.receiver} class="space-y-1">
              <p :if={@health.receiver.state == :revoked} class="text-warning">
                Agent assignment disabled or not approved for record relay. The receiver is being removed from the agent.
              </p>
              <p :if={@health.receiver.status}>
                Agent {@health.receiver.status.state} at {@health.receiver.status.reported_at} UTC.
                Queued records at last report: {@health.receiver.backlog || "unknown"}
              </p>
              <p :if={@health.receiver.state == :assigned and !@health.receiver.status}>
                Awaiting agent health report.
              </p>
              <p :if={@selected.applied_revision}>
                Applied revision {String.slice(@selected.applied_revision, 0, 12)} at {@selected.applied_at} UTC
              </p>
              <p
                :if={
                  @health.receiver.desired && @selected.applied_revision != @health.receiver.desired
                }
                class="text-warning"
              >
                Pending revision {String.slice(@health.receiver.desired, 0, 12)}
              </p>
            </div>
            <p :if={@selected.assignment_id}>
              Agent receiver. Local acceptance means queued for relay. History shows deliveries received by the hub.
            </p>
            <p>
              Set the GitHub payload URL, choose <code>application/json</code>, enter the matching signing secret and enable SSL verification.
            </p>
            <input
              class="input w-full font-mono text-sm"
              aria-label="Payload URL"
              readonly
              value={hook_url(@selected)}
            />
            <p>Subscribed to {Enum.join(@selected.subscriptions, ", ")}</p>
            <p>
              Organizations: {Enum.join(@selected.organizations, ", ") |> default_all()} · Repositories: {Enum.join(
                @selected.repositories,
                ", "
              )
              |> default_all()}
            </p>
            <p>
              Sources: {Enum.join(@selected.cidrs, ", ") |> default_all()} · {@selected.rate_limit} requests/min · {@selected.max_bytes} bytes maximum
            </p>
            <div :if={@manage} class="flex gap-2">
              <button class="btn btn-sm" phx-click="edit">Edit endpoint</button>
              <button
                class="btn btn-sm btn-outline btn-error"
                phx-click="delete"
                data-confirm="Delete this endpoint and its delivery history?"
              >Delete</button>
            </div>
            <form :if={@manage and @keys} phx-submit="rotate" class="flex flex-wrap items-end gap-2">
              <.input
                type="select"
                name="key"
                label="Signing credential"
                options={@credentials}
                value={@selected.credential_id}
              />
              <button class="btn btn-sm" data-confirm="Allow both keys for 15 minutes?">Rotate key</button>
            </form>
            <button
              :if={@manage and @keys and not is_nil(@selected.retiring_id)}
              class="btn btn-sm"
              phx-click="finish_rotation"
            >Release previous key (expires {@selected.retire_at})</button>
            <div :if={@history} class="overflow-x-auto">
              <h3 class="font-semibold">Recent deliveries</h3>
              <.link class="link" patch={~p"/settings/integrations/webhooks?endpoint=#{@selected.id}"}>Refresh</.link>
              <p :if={@receipts == []}>No deliveries in the last 8 days.</p>
              <table class="table table-sm">
                <thead>
                  <tr>
                    <th>Received (UTC)</th><th>Event</th><th>Delivery</th><th>Result</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={r <- @receipts}>
                    <td>{r.received_at}</td><td>{r.event_type}</td><td class="font-mono">
                      {r.delivery_id}
                    </td><td>
                      {r.result}
                      <.link
                        :if={r.result == "accepted"}
                        class="link"
                        navigate={~p"/events/#{event_id(r)}"}
                      >View event</.link>
                      <span :if={r.result == "unavailable"}>Redeliver from GitHub when ingestion recovers.</span>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </div>
        </section>
      </Shell.settings_chrome>
    </Layouts.app>
    """
  end

  defp missing(endpoints, event), do: Enum.reject(endpoints, &(event in &1.subscriptions))

  defp default_all(""), do: "All"
  defp default_all(value), do: value
  defp event_id(r), do: GitHub.event_id(r.endpoint_id, r.delivery_id)

  defp editor(assigns) do
    assigns = assign(assigns, :ep, assigns.endpoint || %Endpoint{subscriptions: ~w(deployment_status workflow_run)})

    ~H"""
    <form phx-submit="save" class="grid gap-4 rounded-box border border-base-300 p-5">
      <.input type="text" name="hook[name]" value={@ep.name} label="Endpoint name" required />
      <div :if={!@endpoint}>
        <.input
          type="select"
          name="hook[assignment_id]"
          value=""
          label="Receiver"
          options={[{"Central", ""} | @assignments]}
        />
        <.input
          type="text"
          name="hook[external_base]"
          value=""
          label="External HTTPS origin (required for agent receivers)"
          placeholder="https://hooks.example.com"
        />
        <.input
          type="select"
          name="hook[credential_id]"
          value={nil}
          prompt="Choose a signing credential"
          label="GitHub HMAC-SHA256"
          options={@credentials}
          required
        />
        <.link class="link text-sm" navigate={~p"/settings/networks/credentials"}>Create a GitHub webhook credential</.link>
      </div>
      <fieldset class="flex flex-wrap gap-4">
        <legend>GitHub subscriptions</legend>
        <label :for={event <- GitHub.events()}><input
          class="checkbox checkbox-sm"
          type="checkbox"
          name="hook[subscriptions][]"
          value={event}
          checked={event in @ep.subscriptions}
        /> {event}</label>
      </fieldset>
      <p class="text-sm">Separate entries with commas. Empty lists allow all signed sources.</p>
      <.input
        type="text"
        name="hook[organizations]"
        label="Organizations"
        value={Enum.join(@ep.organizations || [], ", ")}
      />
      <.input
        type="text"
        name="hook[repositories]"
        label="Repositories (owner/name)"
        value={Enum.join(@ep.repositories || [], ", ")}
      />
      <.input
        type="text"
        name="hook[cidrs]"
        label="Allowed source CIDRs"
        value={Enum.join(@ep.cidrs || [], ", ")}
      />
      <.input
        type="number"
        name="hook[rate_limit]"
        min="1"
        max="10000"
        value={@ep.rate_limit || 120}
        label="Requests per minute"
        required
      />
      <.input
        type="number"
        name="hook[max_bytes]"
        min="1"
        max="4194304"
        value={@ep.max_bytes || 1_048_576}
        label="Maximum bytes"
        required
      />
      <.input
        type="checkbox"
        name="hook[enabled]"
        label="Enable endpoint"
        value={@ep.enabled || false}
      />
      <div>
        <button class="btn btn-primary">Save endpoint</button>
        <.link patch={~p"/settings/integrations/webhooks"} class="btn btn-ghost">Cancel</.link>
      </div>
    </form>
    """
  end
end
