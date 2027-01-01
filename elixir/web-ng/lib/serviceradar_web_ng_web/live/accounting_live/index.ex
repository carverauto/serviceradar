defmodule ServiceRadarWebNGWeb.AccountingLive.Index do
  @moduledoc """
  Traffic Accounting & 95th-Percentile Billing LiveView.

  Delegates all reads, calculations, PDF retrieval, and email dispatch to
  the shared `ServiceRadar.Accounting` domain services under `accounting.view`,
  `accounting.manage`, and `accounting.statements.send` RBAC checks.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadar.Accounting.TrafficService
  alias ServiceRadarWebNGWeb.AccountingLive.BackboneComponents
  alias ServiceRadarWebNGWeb.AccountingLive.Components
  alias ServiceRadarWebNGWeb.AccountingLive.Data

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns[:current_scope]
    can_view? = Data.has_permission?(scope, "accounting.view")
    can_manage? = Data.has_permission?(scope, "accounting.manage")
    can_send? = Data.has_permission?(scope, "accounting.statements.send")

    socket =
      socket
      |> assign(:page_title, "Traffic Accounting")
      |> assign(:current_path, "/accounting")
      |> assign(:srql, %{enabled: false, page_path: "/accounting"})
      |> assign(:can_view?, can_view?)
      |> assign(:can_manage?, can_manage?)
      |> assign(:can_send?, can_send?)
      |> assign(:accounts, [])
      |> assign(:selected_account, nil)
      |> assign(:comparison, nil)
      |> assign(:periods, [])
      |> assign(:backbone_groups, [])
      |> assign(:selected_group, nil)
      |> assign(:backbone_series, nil)
      |> assign(:selected_interface, nil)
      |> assign(:dual_axis, nil)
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
  def handle_event("select_account", %{"id" => id}, socket) do
    if socket.assigns.can_view? do
      actor = Data.actor_from(socket)

      case TrafficService.get_account(id, actor: actor) do
        {:ok, account} ->
          socket =
            socket
            |> assign(:selected_account, account)
            |> Data.load_account_comparison(account.id, actor)
            |> Data.maybe_load_first_interface(account)

          {:noreply, socket}

        {:error, :not_found} ->
          {:noreply, put_flash(socket, :error, "Billing account not found.")}

        {:error, reason} ->
          {:noreply, assign(socket, :load_error, "Unable to load billing account: #{inspect(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized to view billing accounts.")}
    end
  end

  @impl true
  def handle_event("select_backbone_group", %{"id" => id}, socket) do
    if socket.assigns.can_view? do
      group = Enum.find(socket.assigns.backbone_groups, &(&1.id == id))

      if group do
        {:noreply,
         Data.load_backbone_series(
           assign(socket, :selected_group, group),
           Data.actor_from(socket)
         )}
      else
        {:noreply, put_flash(socket, :error, "Backbone group not found.")}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized to view backbone analytics.")}
    end
  end

  @impl true
  def handle_event("select_interface", %{"device_uid" => device_uid, "uid" => uid}, socket) do
    if socket.assigns.can_view? do
      {:noreply, Data.load_dual_axis(socket, device_uid, uid)}
    else
      {:noreply, put_flash(socket, :error, "Not authorized to view interface analytics.")}
    end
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
       |> put_flash(:info, "Usage statement dispatched.")}
    else
      false ->
        {:noreply, put_flash(socket, :error, "Not authorized to email usage statements.")}

      nil ->
        {:noreply, put_flash(socket, :error, "No billing period selected.")}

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
              Traffic Accounting &amp; 95th-Percentile Billing
            </h1>
            <p class="mt-1 text-sm text-sr-muted">
              Exact discrete nearest-rank 95th-percentile over aligned 5-minute UTC port buckets.
            </p>
          </div>
          <div class="flex items-center gap-2">
            <.link
              navigate={~p"/power"}
              class="inline-flex items-center gap-2 rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1.5 text-sm font-medium text-sr-ink hover:bg-sr-surface-alt"
            >
              <.icon name="hero-bolt" class="h-4 w-4 text-sr-brand" /> Datacenter Power
            </.link>
          </div>
        </div>

        <%= if @load_error do %>
          <div
            id="accounting-load-error"
            class="rounded-lg border border-red-500/40 bg-red-500/10 p-4 text-sm text-red-700"
          >
            {@load_error}
          </div>
        <% end %>

        <%= if @telemetry_error do %>
          <div
            id="accounting-telemetry-error"
            class="rounded-lg border border-amber-500/40 bg-amber-500/10 p-4 text-sm text-amber-800"
          >
            {@telemetry_error}
          </div>
        <% end %>

        <%= if not @can_view? do %>
          <div
            id="accounting-unauthorized"
            class="rounded-lg border border-sr-line bg-sr-surface p-6 text-sm text-sr-muted"
          >
            You do not have <code class="font-mono">accounting.view</code> permission.
          </div>
        <% else %>
          <div class="grid grid-cols-1 gap-6 lg:grid-cols-3">
            <Components.accounts_panel accounts={@accounts} selected_account={@selected_account} />
            <Components.periods_panel
              selected_account={@selected_account}
              comparison={@comparison}
              periods={@periods}
              can_send?={@can_send?}
            />
          </div>

          <BackboneComponents.backbone_panel
            backbone_groups={@backbone_groups}
            selected_group={@selected_group}
            backbone_series={@backbone_series}
          />

          <Components.dual_axis_panel
            selected_account={@selected_account}
            selected_group={@selected_group}
            selected_interface={@selected_interface}
            dual_axis={@dual_axis}
          />

          <%= if @email_modal_period do %>
            <Components.email_modal period={@email_modal_period} form={@email_form} />
          <% end %>
        <% end %>
      </div>
    </Layouts.app>
    """
  end
end
