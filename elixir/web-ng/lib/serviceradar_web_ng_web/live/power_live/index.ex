defmodule ServiceRadarWebNGWeb.PowerLive.Index do
  @moduledoc """
  Datacenter Power Topology, 3-Phase UPS/PDU Telemetry & kWh/kW Power Billing LiveView.

  Delegates topology reads, 3-phase telemetry overviews, 12-period power billing
  comparisons, PDF retrieval, and email dispatch to `ServiceRadar.Accounting.PowerService`
  and `ServiceRadar.Accounting.StatementDispatch`.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Accounting.PowerService
  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadarWebNGWeb.PowerLive.Components
  alias ServiceRadarWebNGWeb.PowerLive.Data
  alias ServiceRadarWebNGWeb.PowerLive.DeviceComponents

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns[:current_scope]
    can_view? = Data.has_permission?(scope, "accounting.view")
    can_send? = Data.has_permission?(scope, "accounting.statements.send")

    socket =
      socket
      |> assign(:page_title, "Datacenter Power")
      |> assign(:current_path, "/power")
      |> assign(:srql, %{enabled: false, page_path: "/power"})
      |> assign(:can_view?, can_view?)
      |> assign(:can_send?, can_send?)
      |> assign(:edges, [])
      |> assign(:accounts, [])
      |> assign(:selected_account, nil)
      |> assign(:comparison, nil)
      |> assign(:periods, [])
      |> assign(:selected_device_uid, nil)
      |> assign(:device_power, nil)
      |> assign(:inspect_device_form, to_form(%{"uid" => ""}, as: :device_power))
      |> assign(:load_error, nil)
      |> assign(:telemetry_error, nil)
      |> assign(:email_modal_period, nil)
      |> assign(:email_form, to_form(%{"recipients" => "", "notes" => ""}, as: :statement))

    socket =
      if connected?(socket) and can_view? do
        Data.load_data(socket)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    requested_uid =
      params
      |> Map.get("uid", Map.get(params, "device_uid"))
      |> Data.normalize_uid()

    socket =
      cond do
        is_nil(requested_uid) ->
          socket

        not socket.assigns.can_view? ->
          assign(socket, :selected_device_uid, requested_uid)

        connected?(socket) ->
          Data.load_device_power(socket, requested_uid)

        true ->
          socket
          |> assign(:selected_device_uid, requested_uid)
          |> assign(:inspect_device_form, to_form(%{"uid" => requested_uid}, as: :device_power))
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("select_account", %{"id" => id}, socket) do
    if socket.assigns.can_view? do
      actor = Data.actor_from(socket)

      case PowerService.get_billing_account(id, actor: actor) do
        {:ok, account} ->
          {:noreply,
           socket
           |> assign(:selected_account, account)
           |> Data.load_account_comparison(account.id, actor)}

        {:error, :not_found} ->
          {:noreply, put_flash(socket, :error, "Power billing account not found.")}

        {:error, reason} ->
          {:noreply, assign(socket, :load_error, "Unable to load power account: #{inspect(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized to view power billing accounts.")}
    end
  end

  @impl true
  def handle_event("inspect_device", %{"uid" => uid}, socket) do
    if socket.assigns.can_view? do
      case Data.normalize_uid(uid) do
        nil ->
          {:noreply, put_flash(socket, :error, "Enter a device UID to inspect.")}

        clean_uid ->
          {:noreply, Data.load_device_power(socket, clean_uid)}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized to inspect power telemetry.")}
    end
  end

  @impl true
  def handle_event("inspect_device_form", %{"device_power" => %{"uid" => uid}}, socket) do
    handle_event("inspect_device", %{"uid" => uid}, socket)
  end

  @impl true
  def handle_event("open_email_modal", %{"period_id" => period_id}, socket) do
    if socket.assigns.can_send? do
      period = Enum.find(socket.assigns.periods, &(&1.id == period_id))

      default_recipients =
        case socket.assigns.selected_account do
          %{recipient_emails: emails} when is_list(emails) -> Enum.join(emails, ", ")
          _ -> ""
        end

      {:noreply,
       socket
       |> assign(:email_modal_period, period)
       |> assign(
         :email_form,
         to_form(%{"recipients" => default_recipients, "notes" => ""}, as: :statement)
       )}
    else
      {:noreply, put_flash(socket, :error, "Not authorized to email usage statements.")}
    end
  end

  @impl true
  def handle_event("close_email_modal", _params, socket) do
    {:noreply, assign(socket, :email_modal_period, nil)}
  end

  @impl true
  def handle_event("send_statement_email", %{"statement" => params}, socket) do
    with true <- socket.assigns.can_send?,
         %{} = period <- socket.assigns.email_modal_period,
         recipients = Data.parse_recipients(Map.get(params, "recipients", "")),
         notes = Map.get(params, "notes", ""),
         {:ok, _audit} <-
           StatementDispatch.send_statement_email(period, recipients,
             actor: Data.actor_from(socket),
             notes: notes
           ) do
      {:noreply,
       socket
       |> assign(:email_modal_period, nil)
       |> Data.load_data()
       |> put_flash(:info, "Power usage statement dispatched.")}
    else
      false ->
        {:noreply, put_flash(socket, :error, "Not authorized to email usage statements.")}

      nil ->
        {:noreply, put_flash(socket, :error, "No power billing period selected.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Unable to send statement: #{inspect(reason)}")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} srql={@srql}>
      <div class="mx-auto max-w-7xl space-y-6 p-6">
        <div class="flex flex-wrap items-center justify-between gap-4 border-b border-sr-line pb-4">
          <div>
            <h1 class="text-2xl font-semibold text-sr-ink">
              Datacenter Power &amp; 3-Phase UPS/PDU Accounting
            </h1>
            <p class="mt-1 text-sm text-sr-muted">
              Utility meter &rarr; UPS &rarr; ATS &rarr; busway &rarr; RPP &rarr; PDU &rarr; rack outlet topology and kWh/kW billing.
            </p>
          </div>
          <.link
            navigate={~p"/accounting"}
            class="inline-flex items-center gap-2 rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1.5 text-sm font-medium text-sr-ink hover:bg-sr-surface-alt"
          >
            <.icon name="hero-chart-bar" class="h-4 w-4 text-sr-brand" /> Traffic Accounting
          </.link>
        </div>

        <%= if @load_error do %>
          <div
            id="power-load-error"
            class="rounded-lg border border-red-500/40 bg-red-500/10 p-4 text-sm text-red-700"
          >
            {@load_error}
          </div>
        <% end %>

        <%= if @telemetry_error do %>
          <div
            id="power-telemetry-error"
            class="rounded-lg border border-amber-500/40 bg-amber-500/10 p-4 text-sm text-amber-800"
          >
            {@telemetry_error}
          </div>
        <% end %>

        <%= if not @can_view? do %>
          <div
            id="power-unauthorized"
            class="rounded-lg border border-sr-line bg-sr-surface p-6 text-sm text-sr-muted"
          >
            You do not have <code class="font-mono">accounting.view</code> permission.
          </div>
        <% else %>
          <div class="grid grid-cols-1 gap-6 lg:grid-cols-2">
            <Components.topology_panel edges={@edges} />
            <Components.billing_accounts_panel
              accounts={@accounts}
              selected_account={@selected_account}
            />
          </div>

          <Components.periods_panel
            selected_account={@selected_account}
            comparison={@comparison}
            periods={@periods}
            can_send?={@can_send?}
          />

          <DeviceComponents.device_inspector_panel
            edges={@edges}
            accounts={@accounts}
            selected_device_uid={@selected_device_uid}
            inspect_device_form={@inspect_device_form}
          />

          <%= if @device_power do %>
            <DeviceComponents.device_overview_panel
              device_uid={@selected_device_uid}
              overview={@device_power}
            />
          <% end %>

          <%= if @email_modal_period do %>
            <Components.email_modal period={@email_modal_period} form={@email_form} />
          <% end %>
        <% end %>
      </div>
    </Layouts.app>
    """
  end
end
