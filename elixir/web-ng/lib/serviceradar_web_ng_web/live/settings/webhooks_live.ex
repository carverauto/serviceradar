defmodule ServiceRadarWebNGWeb.Settings.WebhooksLive do
  @moduledoc "Manage GitHub webhook endpoints and inspect sanitized delivery receipts."
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Events.AuditWriter
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Joiner
  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.Plugins.AddonStatus
  alias ServiceRadar.Webhooks.Edge
  alias ServiceRadar.Webhooks.Endpoint
  alias ServiceRadar.Webhooks.GitHub
  alias ServiceRadar.Webhooks.Receipt
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Settings.Shell

  require Ash.Query

  @path "/settings/integrations/webhooks"
  @manage "settings.webhooks.manage"
  @credentials "settings.credentials.manage"
  @history "settings.webhooks.deliveries.view"

  @impl true
  def mount(_, _, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, @manage) or RBAC.can?(scope, "settings.webhooks.view") do
      {:ok,
       assign(socket,
         page_title: "Inbound webhooks",
         current_path: @path,
         endpoints: [],
         assignments: [],
         selected: nil,
         receiver: nil,
         credentials: [],
         receipts: [],
         editing: false,
         manage: RBAC.can?(scope, @manage),
         keys: RBAC.can?(scope, @credentials),
         history: RBAC.can?(scope, @history)
       )}
    else
      {:ok, redirect(socket, to: ~p"/settings/profile")}
    end
  end

  @impl true
  def handle_params(params, _, socket) do
    if connected?(socket) do
      {:noreply, load(socket, params["endpoint"])}
    else
      {:noreply, socket}
    end
  end

  defp load(socket, id) do
    scope = socket.assigns.current_scope
    endpoints = Endpoint |> Ash.Query.sort(name: :asc) |> Ash.read!(scope: scope)
    selected = Enum.find(endpoints, &(&1.id == id))

    credentials =
      if socket.assigns.keys and socket.assigns.manage do
        NetworkCredentialSecret
        |> Ash.Query.filter(
          provider == "github-webhook" and credential_kind == :opaque and source_type == :internal_encrypted
        )
        |> Ash.read!(scope: scope)
        |> Enum.map(&{&1.name, &1.id})
      else
        []
      end

    assignments =
      if socket.assigns.manage and socket.assigns.keys and RBAC.can?(scope, "settings.plugins.manage") do
        AddonAssignment
        |> Ash.Query.filter(enabled and addon_id == "webhook")
        |> Ash.read!(scope: scope)
        |> Enum.map(&{&1.agent_uid, &1.id})
      else
        []
      end

    receipts =
      if selected && socket.assigns.history do
        Receipt
        |> Ash.Query.filter(endpoint_id == ^selected.id)
        |> Ash.Query.sort(received_at: :desc)
        |> Ash.Query.limit(25)
        |> Ash.read!(scope: scope)
      else
        []
      end

    assign(socket,
      endpoints: endpoints,
      assignments: assignments,
      selected: selected,
      receiver: receiver(selected, endpoints, scope),
      credentials: credentials,
      receipts: receipts,
      editing: false
    )
  end

  defp receiver(%{assignment_id: id}, endpoints, scope) when is_binary(id) do
    desired = Edge.revision(Enum.filter(endpoints, &(&1.enabled and &1.assignment_id == id)))

    status =
      with {:ok, %{agent_uid: uid}} <- Ash.get(AddonAssignment, id, scope: scope),
           {:ok, status} <-
             AddonStatus |> Ash.Query.filter(agent_uid == ^uid and addon_id == "webhook") |> Ash.read_one(scope: scope) do
        status
      else
        _ -> nil
      end

    %{desired: desired, status: status}
  end

  defp receiver(_, _, _), do: nil

  defp backlog(%{degradation_reason: "queued records: " <> count}) do
    case Integer.parse(count) do
      {n, _} when n >= 0 -> n
      _ -> "unknown"
    end
  end

  defp backlog(%{state: "running"}), do: 0
  defp backlog(_), do: "unknown"

  @impl true
  def handle_event(event, params, socket) do
    scope = socket.assigns.current_scope

    cond do
      not RBAC.can?(scope, @manage) -> denied(socket)
      event in ["rotate", "finish_rotation", "new"] and not RBAC.can?(scope, @credentials) -> denied(socket)
      event not in ["new", "save"] and is_nil(socket.assigns.selected) -> denied(socket)
      true -> manage(event, params, socket)
    end
  end

  defp denied(socket), do: {:noreply, put_flash(socket, :error, "Permission denied")}

  defp manage("new", _, socket), do: {:noreply, assign(socket, editing: true, selected: nil, receipts: [])}
  defp manage("edit", _, socket), do: {:noreply, assign(socket, editing: true)}

  defp manage("save", %{"hook" => params}, socket) do
    endpoint = socket.assigns.selected

    attrs = %{
      name: params["name"],
      enabled: params["enabled"] == "true",
      organizations: split(params["organizations"]),
      repositories: split(params["repositories"]),
      subscriptions: Map.get(params, "subscriptions", []),
      cidrs: split(params["cidrs"]),
      rate_limit: params["rate_limit"],
      max_bytes: params["max_bytes"]
    }

    scope = socket.assigns.current_scope

    cond do
      not Enum.all?(attrs.cidrs, &valid_cidr?/1) ->
        {:noreply, put_flash(socket, :error, "Enter valid source CIDRs.")}

      endpoint ->
        result(socket, :update, Ash.update(endpoint, attrs, action: :update, scope: scope))

      RBAC.can?(scope, @credentials) and known?(socket, params["credential_id"]) ->
        create(socket, params, Map.put(attrs, :credential_id, params["credential_id"]))

      true ->
        denied(socket)
    end
  end

  defp manage("delete", _, socket) do
    ep = socket.assigns.selected

    case Ash.destroy(ep, scope: socket.assigns.current_scope) do
      :ok -> result(socket, :delete, {:ok, ep})
      error -> result(socket, :delete, error)
    end
  end

  defp manage("rotate", %{"key" => key}, socket) do
    ep = socket.assigns.selected

    if known?(socket, key) and key != ep.credential_id do
      result(socket, :rotate, Ash.update(ep, %{credential_id: key}, action: :rotate, scope: socket.assigns.current_scope))
    else
      {:noreply, put_flash(socket, :error, "Select a different signing credential.")}
    end
  end

  defp manage("finish_rotation", _, socket) do
    result(
      socket,
      :finish_rotation,
      Ash.update(socket.assigns.selected, %{}, action: :finish_rotation, scope: socket.assigns.current_scope)
    )
  end

  defp manage(_, _, socket), do: denied(socket)

  defp create(socket, params, attrs) do
    scope = socket.assigns.current_scope
    assignment = params["assignment_id"]
    base = String.trim_trailing(String.trim(params["external_base"] || ""), "/")
    edge = assignment not in [nil, ""]

    cond do
      edge and
          not (RBAC.can?(scope, "settings.plugins.manage") and
                   Enum.any?(socket.assigns.assignments, &(elem(&1, 1) == assignment))) ->
        denied(socket)

      (edge or base != "") and not valid_base?(base) ->
        {:noreply, put_flash(socket, :error, "Enter the external HTTPS origin for the receiver.")}

      true ->
        attrs = Map.put(attrs, :external_base, base)
        {action, attrs} = if edge, do: {:create_edge, Map.put(attrs, :assignment_id, assignment)}, else: {:create, attrs}
        result(socket, :create, Ash.create(Endpoint, attrs, action: action, scope: scope))
    end
  end

  defp valid_base?(base) do
    case URI.new(base) do
      {:ok, %URI{scheme: "https", host: host, path: nil, userinfo: nil, query: nil, fragment: nil}} ->
        is_binary(host) and host != ""

      _ ->
        false
    end
  end

  defp result(socket, action, {:ok, endpoint}) do
    AuditWriter.write_async(
      actor: socket.assigns.current_scope.user,
      action: action,
      resource_type: "webhook_endpoint",
      resource_id: endpoint.id,
      details: %{enabled: endpoint.enabled, result: "success"}
    )

    path = if action == :delete, do: @path, else: ~p"/settings/integrations/webhooks?endpoint=#{endpoint.id}"
    {:noreply, socket |> put_flash(:info, "Webhook settings saved") |> push_patch(to: path)}
  end

  defp result(socket, action, _) do
    AuditWriter.write_async(
      actor: socket.assigns.current_scope.user,
      action: action,
      resource_type: "webhook_endpoint",
      resource_id: (socket.assigns.selected && socket.assigns.selected.id) || "new",
      details: %{result: "failed"}
    )

    {:noreply, put_flash(socket, :error, "Could not save the webhook. Check your permissions, limits and subscriptions.")}
  end

  defp split(text), do: String.split(String.downcase(text || ""), ~r/[,\s]+/, trim: true)
  defp known?(socket, key), do: Enum.any?(socket.assigns.credentials, fn {_, id} -> id == key end)
  defp valid_cidr?(value), do: Joiner.cidr_contains_ip?(value, hd(String.split(value, "/")))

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
            <div :if={@receiver} class="space-y-1">
              <p :if={@receiver.status}>
                Agent {@receiver.status.state} at {@receiver.status.reported_at} UTC.
                Queued records at last report: {backlog(@receiver.status)}
              </p>
              <p :if={!@receiver.status}>Awaiting agent health report.</p>
              <p :if={@selected.applied_revision}>
                Applied revision {String.slice(@selected.applied_revision, 0, 12)} at {@selected.applied_at} UTC
              </p>
              <p :if={@selected.applied_revision != @receiver.desired} class="text-warning">
                Pending revision {String.slice(@receiver.desired, 0, 12)}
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
              <p :if={@receipts == []}>Waiting for a signed GitHub ping.</p>
              <p
                :for={ping <- Enum.filter(@receipts, &(&1.result == "ping")) |> Enum.take(1)}
                class="text-success"
              >
                Signed GitHub ping verified at {ping.received_at} UTC
              </p>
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
