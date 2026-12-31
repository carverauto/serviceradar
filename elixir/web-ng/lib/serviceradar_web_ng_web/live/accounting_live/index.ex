defmodule ServiceRadarWebNGWeb.AccountingLive.Index do
  @moduledoc """
  Traffic Accounting & 95th-Percentile Billing LiveView.

  Delegates all mutations, calculations, PDF retrieval, and email dispatch to
  the shared `ServiceRadar.Accounting` domain services under `accounting.view`,
  `accounting.manage`, and `accounting.statements.send` RBAC checks.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadar.Accounting.TrafficService
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns[:current_scope]
    can_view? = has_permission?(scope, "accounting.view")
    can_manage? = has_permission?(scope, "accounting.manage")
    can_send? = has_permission?(scope, "accounting.statements.send")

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
      |> assign(:periods, [])
      |> assign(:backbone_groups, [])
      |> assign(:email_modal_period, nil)
      |> assign(:email_form, to_form(%{"recipients" => "", "notes" => ""}, as: :statement))

    socket =
      if connected?(socket) and can_view? do
        load_data(socket)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("select_account", %{"id" => id}, socket) do
    if socket.assigns.can_view? do
      actor = actor_from(socket)

      case TrafficService.get_account(id, actor: actor) do
        {:ok, account} ->
          periods = load_periods(account.id, actor)
          {:noreply, socket |> assign(:selected_account, account) |> assign(:periods, periods)}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "Billing account not found.")}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized to view billing accounts.")}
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
       |> assign(:email_form, to_form(%{"recipients" => default_recipients, "notes" => ""}, as: :statement))}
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
         recipients = parse_recipients(Map.get(params, "recipients", "")),
         notes = Map.get(params, "notes", ""),
         {:ok, _audit} <-
           StatementDispatch.send_statement_email(period, recipients,
             actor: actor_from(socket),
             notes: notes
           ) do
      {:noreply,
       socket
       |> assign(:email_modal_period, nil)
       |> load_data()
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

        <%= if not @can_view? do %>
          <div
            id="accounting-unauthorized"
            class="rounded-lg border border-sr-line bg-sr-surface p-6 text-sm text-sr-muted"
          >
            You do not have <code class="font-mono">accounting.view</code> permission.
          </div>
        <% else %>
          <div class="grid grid-cols-1 gap-6 lg:grid-cols-3">
            <section
              id="billing-accounts-panel"
              class="rounded-lg border border-sr-line bg-sr-surface p-4 lg:col-span-1"
            >
              <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                Billing Accounts
              </h2>
              <div class="mt-3 space-y-2">
                <%= if @accounts == [] do %>
                  <p class="text-sm text-sr-muted">
                    No billing accounts yet. Create one via <code class="font-mono">POST /api/v1/billing/accounts</code>.
                  </p>
                <% else %>
                  <%= for account <- @accounts do %>
                    <button
                      id={"billing-account-#{account.id}"}
                      type="button"
                      phx-click="select_account"
                      phx-value-id={account.id}
                      class={[
                        "w-full rounded-md border px-3 py-2 text-left transition",
                        if(@selected_account && @selected_account.id == account.id,
                          do: "border-sr-brand bg-sr-brand/10",
                          else: "border-sr-line bg-sr-surface hover:border-sr-brand/50"
                        )
                      ]}
                    >
                      <div class="flex items-center justify-between gap-2">
                        <span class="font-medium text-sr-ink">{account.name}</span>
                        <span class="rounded px-1.5 py-0.5 text-xs font-mono text-sr-muted border border-sr-line">
                          {account.calculation_method}
                        </span>
                      </div>
                      <div class="mt-1 text-xs text-sr-muted">
                        {account.customer_name} &middot; CDR {format_bps(account.commitment_bps)}
                      </div>
                    </button>
                  <% end %>
                <% end %>
              </div>
            </section>

            <section
              id="billing-periods-panel"
              class="rounded-lg border border-sr-line bg-sr-surface p-4 lg:col-span-2"
            >
              <div class="flex items-center justify-between">
                <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                  12-Period Statement History
                  <%= if @selected_account do %>
                    &middot; <span class="text-sr-ink">{@selected_account.name}</span>
                  <% end %>
                </h2>
              </div>

              <%= if @periods == [] do %>
                <p class="mt-4 text-sm text-sr-muted">
                  No billing periods recorded for this account yet.
                </p>
              <% else %>
                <div class="mt-3 overflow-x-auto">
                  <table class="w-full text-left text-sm">
                    <thead class="border-b border-sr-line text-xs uppercase text-sr-muted">
                      <tr>
                        <th class="py-2 pr-3">Period</th>
                        <th class="py-2 pr-3">95th Billable</th>
                        <th class="py-2 pr-3">CDR</th>
                        <th class="py-2 pr-3">Overage</th>
                        <th class="py-2 pr-3">Buckets</th>
                        <th class="py-2 text-right">Statement</th>
                      </tr>
                    </thead>
                    <tbody class="divide-y divide-sr-line">
                      <%= for period <- @periods do %>
                        <tr id={"billing-period-#{period.id}"}>
                          <td class="py-2 pr-3 font-mono text-xs text-sr-ink">
                            {Date.to_iso8601(DateTime.to_date(period.period_start))}
                          </td>
                          <td class="py-2 pr-3 font-medium text-sr-ink">
                            {format_bps(period.p95_billable_bps)}
                          </td>
                          <td class="py-2 pr-3 text-sr-muted">
                            {format_bps(period.commitment_bps)}
                          </td>
                          <td class="py-2 pr-3">
                            <%= if period.overage_bps > 0 do %>
                              <span class="rounded bg-red-500/15 px-2 py-0.5 text-xs font-medium text-red-600">
                                +{format_bps(period.overage_bps)}
                              </span>
                            <% else %>
                              <span class="rounded bg-emerald-500/15 px-2 py-0.5 text-xs font-medium text-emerald-600">
                                Within CDR
                              </span>
                            <% end %>
                          </td>
                          <td class="py-2 pr-3 font-mono text-xs text-sr-muted">
                            {period.observed_bucket_count}/{period.expected_bucket_count}
                            <%= if period.incomplete_bucket_count > 0 do %>
                              <span class="text-amber-600">({period.incomplete_bucket_count} inc)</span>
                            <% end %>
                          </td>
                          <td class="py-2 text-right">
                            <%= if period.status == "closed" do %>
                              <div class="inline-flex items-center gap-2">
                                <a
                                  href={"/api/v1/billing/periods/#{period.id}/statement.pdf"}
                                  class="rounded border border-sr-line px-2 py-1 text-xs font-medium text-sr-ink hover:border-sr-brand"
                                >
                                  PDF
                                </a>
                                <%= if @can_send? do %>
                                  <button
                                    type="button"
                                    phx-click="open_email_modal"
                                    phx-value-period_id={period.id}
                                    class="rounded bg-sr-brand px-2 py-1 text-xs font-medium text-white hover:opacity-90"
                                  >
                                    Email
                                  </button>
                                <% end %>
                              </div>
                            <% else %>
                              <span class="text-xs text-sr-muted">Open</span>
                            <% end %>
                          </td>
                        </tr>
                      <% end %>
                    </tbody>
                  </table>
                </div>
              <% end %>
            </section>
          </div>

          <section
            id="backbone-groups-panel"
            class="rounded-lg border border-sr-line bg-sr-surface p-4"
          >
            <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
              Aggregated Backbone Capacity Groups
            </h2>
            <%= if @backbone_groups == [] do %>
              <p class="mt-2 text-sm text-sr-muted">
                No backbone groups configured. Create groups via <code class="font-mono">POST /api/v1/accounting/backbone-groups</code>.
              </p>
            <% else %>
              <div class="mt-3 grid grid-cols-1 gap-3 md:grid-cols-2 lg:grid-cols-3">
                <%= for group <- @backbone_groups do %>
                  <div class="rounded-md border border-sr-line p-3">
                    <div class="font-medium text-sr-ink">{group.name}</div>
                    <p class="mt-1 text-xs text-sr-muted">
                      {group.description || "Multi-port aggregate group"}
                    </p>
                  </div>
                <% end %>
              </div>
            <% end %>
          </section>

          <%= if @email_modal_period do %>
            <div
              id="email-statement-modal"
              class="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4"
            >
              <div class="w-full max-w-lg rounded-lg border border-sr-line bg-sr-surface p-6 shadow-xl">
                <h3 class="text-lg font-semibold text-sr-ink">Email PDF Usage Statement</h3>
                <p class="mt-1 text-xs font-mono text-sr-muted">
                  Period: {Date.to_iso8601(DateTime.to_date(@email_modal_period.period_start))} &middot; SHA-256: {String.slice(
                    @email_modal_period.statement_sha256 || "",
                    0,
                    16
                  )}...
                </p>
                <.form
                  for={@email_form}
                  id="email-statement-form"
                  phx-submit="send_statement_email"
                  class="mt-4 space-y-4"
                >
                  <.input
                    field={@email_form[:recipients]}
                    type="text"
                    label="Recipients (comma-separated)"
                    placeholder="billing@example.net, noc@example.net"
                  />
                  <.input
                    field={@email_form[:notes]}
                    type="textarea"
                    label="Notes"
                    placeholder="Optional note included in email body"
                  />
                  <div class="flex justify-end gap-2">
                    <button
                      type="button"
                      phx-click="close_email_modal"
                      class="rounded-sr-control border border-sr-line px-3 py-1.5 text-sm text-sr-ink"
                    >
                      Cancel
                    </button>
                    <button
                      type="submit"
                      class="rounded-sr-control bg-sr-brand px-3 py-1.5 text-sm font-medium text-white"
                    >
                      Send Statement
                    </button>
                  </div>
                </.form>
              </div>
            </div>
          <% end %>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  defp load_data(socket) do
    actor = actor_from(socket)

    accounts =
      case TrafficService.list_accounts(actor: actor) do
        {:ok, list} -> list
        _ -> []
      end

    groups =
      case TrafficService.list_backbone_groups(actor: actor) do
        {:ok, list} -> list
        _ -> []
      end

    selected = socket.assigns[:selected_account] || List.first(accounts)
    periods = if selected, do: load_periods(selected.id, actor), else: []

    socket
    |> assign(:accounts, accounts)
    |> assign(:selected_account, selected)
    |> assign(:periods, periods)
    |> assign(:backbone_groups, groups)
  end

  defp load_periods(account_id, actor) do
    case TrafficService.list_periods(account_id, actor: actor, limit: 12) do
      {:ok, list} -> list
      _ -> []
    end
  end

  defp parse_recipients(raw) do
    raw
    |> to_string()
    |> String.split([",", ";", "\n"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp actor_from(socket) do
    case socket.assigns[:current_scope] do
      %{user: user} = scope when not is_nil(user) ->
        %{
          id: user.id,
          role: user.role,
          email: user.email,
          permissions: scope_permissions(scope)
        }

      _ ->
        nil
    end
  end

  defp scope_permissions(%{permissions: %MapSet{} = perms}), do: perms
  defp scope_permissions(%{user: user}), do: CoreRBAC.permissions_for_user(user)

  defp has_permission?(%{permissions: %MapSet{} = perms}, key), do: CoreRBAC.Catalog.holds?(perms, key)

  defp has_permission?(%{user: user}, key) when not is_nil(user), do: CoreRBAC.has_permission?(user, key)

  defp has_permission?(_, _), do: false

  defp format_bps(bps) when is_integer(bps) and bps >= 1_000_000_000, do: "#{Float.round(bps / 1_000_000_000, 2)} Gbps"

  defp format_bps(bps) when is_integer(bps) and bps >= 1_000_000, do: "#{Float.round(bps / 1_000_000, 2)} Mbps"

  defp format_bps(bps) when is_integer(bps) and bps >= 1_000, do: "#{Float.round(bps / 1_000, 1)} kbps"

  defp format_bps(bps) when is_integer(bps), do: "#{bps} bps"
  defp format_bps(_), do: "0 bps"
end
