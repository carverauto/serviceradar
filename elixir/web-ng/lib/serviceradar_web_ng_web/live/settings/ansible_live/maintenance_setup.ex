defmodule ServiceRadarWebNGWeb.Settings.AnsibleLive.MaintenanceSetup do
  @moduledoc false
  use Phoenix.LiveComponent

  alias ServiceRadar.Automation.Ansible.AwxBindingReview
  alias ServiceRadar.Automation.Ansible.MaintenanceApproval
  alias ServiceRadarWebNG.RBAC

  @impl true
  def update(assigns, socket) do
    sites =
      if MaintenanceApproval.enabled?() and Enum.all?(MaintenanceApproval.permissions(), &RBAC.can?(assigns.scope, &1)),
        do: Enum.filter(assigns.templates, &Map.get(&1, :maintenance?, false)),
        else: []

    socket = if socket.assigns[:sites] == sites, do: socket, else: reset(socket)
    {:ok, assign(socket, scope: assigns.scope, sites: sites, id: assigns.id)}
  end

  defp reset(socket), do: assign(socket, stage: :idle, error: nil, review: nil, ids: [], token: make_ref())

  @impl true
  def handle_event("review", params, %{assigns: %{stage: :idle}} = socket) do
    ids = params["sites"]
    %{scope: scope, sites: sites, token: token} = socket.assigns
    chosen = Enum.filter(sites, &(is_list(ids) and &1.playbook_id in ids))

    if is_list(ids) and length(ids) in 1..10 and length(chosen) == length(ids) and
         Enum.uniq_by(chosen, & &1.inventory_id) == chosen do
      {:noreply,
       socket
       |> assign(stage: :preparing, ids: ids, error: nil)
       |> start_async({:prepare, token}, fn -> AwxBindingReview.prepare_maintenance(scope, ids) end)}
    else
      {:noreply, assign(socket, error: "Choose one template per site for up to ten sites.")}
    end
  end

  def handle_event("approve", _, %{assigns: %{stage: :review} = a} = socket) do
    %{scope: scope, ids: ids, review: %{digest: digest}, token: token} = a

    {:noreply,
     socket
     |> assign(stage: :saving)
     |> start_async({:save, token}, fn -> AwxBindingReview.approve_maintenance(scope, ids, digest) end)}
  end

  def handle_event("back", _, %{assigns: %{stage: :review}} = socket), do: {:noreply, reset(socket)}
  def handle_event(_, _, socket), do: {:noreply, socket}

  @impl true
  def handle_async({:prepare, token}, {:ok, {:ok, review}}, %{assigns: %{token: token, stage: :preparing}} = socket),
    do: {:noreply, assign(socket, stage: :review, review: review)}

  def handle_async({:save, token}, {:ok, {:ok, _}}, %{assigns: %{token: token, stage: :saving}} = socket),
    do: {:noreply, socket |> reset() |> assign(stage: :saved)}

  def handle_async({_, token}, _, %{assigns: %{token: token}} = socket),
    do:
      {:noreply,
       socket
       |> reset()
       |> assign(
         error:
           "Couldn’t verify the setup. Check the AWX connection, catalog and approved device addresses, then review again."
       )}

  def handle_async(_, _, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <section
        :if={@sites != []}
        class="space-y-3 rounded-xl border border-base-300 p-5"
        aria-live="polite"
      >
        <h3 class="font-semibold">Upgrade Linux packages</h3>
        <p :if={@error} role="alert" class="text-error">{@error}</p>
        <form :if={@stage == :idle} phx-submit="review" phx-target={@myself} class="space-y-3">
          <p>
            Choose one template per site. ServiceRadar will check AWX and show you the devices and accounts before you approve.
          </p>
          <label :for={site <- @sites} class="flex items-center gap-2">
            <input
              type="checkbox"
              name="sites[]"
              value={site.playbook_id}
              class="checkbox checkbox-sm"
            />
            {site.name}
          </label>
          <button class="btn btn-primary btn-sm">Review setup</button>
        </form>
        <p :if={@stage == :preparing}>Checking each site with AWX…</p>
        <div :if={@stage == :review} class="space-y-3">
          <p>
            Allow authorized operators to check or install APT and RPM updates without rebooting. Approval runs no jobs.
          </p>
          <div :for={row <- @review.rows}>
            <% snapshot = row.attrs["reviewed_launch_snapshot"] %>
            <strong>{snapshot["inventory"]["name"]}</strong>
            · {row.controller} · {hd(snapshot["credentials"])["name"]}
            <details>
              <summary class="cursor-pointer">
                {length(row.names)} eligible devices · {snapshot["template"]["name"]}
              </summary>
              <ul>
                <li :for={host <- row.names}>{host.name} ({host.address})</li>
              </ul>
              <p>Execution image {snapshot["execution_environment"]["image_reference"]}</p>
              <p>Revision {snapshot["project"]["scm_revision"]}</p>
            </details>
          </div>
          <p>
            Replaces the selected templates’ approvals until revoked. Changes to the devices or verified setup require a new review.
          </p>
          <button phx-click="back" phx-target={@myself} class="btn btn-ghost btn-sm">Back</button>
          <button phx-click="approve" phx-target={@myself} class="btn btn-primary btn-sm">Approve once</button>
        </div>
        <p :if={@stage == :saving}>Verifying and saving approval…</p>
        <p :if={@stage == :saved} role="status">
          Setup approved. No jobs started.
          <a class="link" href="/settings/ansible?tab=bindings">Reload approval history</a>
        </p>
      </section>
    </div>
    """
  end
end
