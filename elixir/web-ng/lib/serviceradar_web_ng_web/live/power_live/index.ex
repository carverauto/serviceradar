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
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns[:current_scope]
    can_view? = has_permission?(scope, "accounting.view")
    can_send? = has_permission?(scope, "accounting.statements.send")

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
        load_data(socket)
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
      |> normalize_uid()

    socket =
      cond do
        is_nil(requested_uid) ->
          socket

        not socket.assigns.can_view? ->
          assign(socket, :selected_device_uid, requested_uid)

        connected?(socket) ->
          load_device_power(socket, requested_uid)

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
      actor = actor_from(socket)

      case PowerService.get_billing_account(id, actor: actor) do
        {:ok, account} ->
          {:noreply,
           socket
           |> assign(:selected_account, account)
           |> load_account_comparison(account.id, actor)}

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
      case normalize_uid(uid) do
        nil ->
          {:noreply, put_flash(socket, :error, "Enter a device UID to inspect.")}

        clean_uid ->
          {:noreply, load_device_power(socket, clean_uid)}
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
            <section
              id="power-topology-panel"
              class="rounded-lg border border-sr-line bg-sr-surface p-4"
            >
              <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                Power Distribution Topology
              </h2>
              <%= if @edges == [] do %>
                <p class="mt-3 text-sm text-sr-muted">
                  No power topology edges configured. Add edges via <code class="font-mono">POST /api/v1/power/topology/edges</code>.
                </p>
              <% else %>
                <ul class="mt-3 space-y-2">
                  <%= for edge <- @edges do %>
                    <li class="flex flex-wrap items-center justify-between gap-2 rounded-md border border-sr-line px-3 py-2 text-xs">
                      <span class="font-mono text-sr-ink">
                        <span class="text-sr-muted">[{edge.source_kind}]</span> {edge.source_label ||
                          edge.source_uid} &rarr;
                        <span class="text-sr-muted">[{edge.target_kind}]</span> {edge.target_label ||
                          edge.target_uid}
                      </span>
                      <div class="flex items-center gap-2">
                        <%= if edge.phase do %>
                          <span class="rounded border border-sr-line px-1.5 py-0.5 text-sr-muted">Phase {edge.phase}</span>
                        <% end %>
                        <%= if edge.rated_kw do %>
                          <span class="text-sr-muted">{Decimal.to_string(edge.rated_kw)} kW</span>
                        <% end %>
                        <button
                          type="button"
                          phx-click="inspect_device"
                          phx-value-uid={edge.source_uid}
                          class="rounded border border-sr-line px-2 py-0.5 text-sr-ink hover:border-sr-brand"
                        >
                          Source
                        </button>
                        <button
                          type="button"
                          phx-click="inspect_device"
                          phx-value-uid={edge.target_uid}
                          class="rounded border border-sr-line px-2 py-0.5 text-sr-ink hover:border-sr-brand"
                        >
                          Target
                        </button>
                      </div>
                    </li>
                  <% end %>
                </ul>
              <% end %>
            </section>

            <section
              id="power-billing-panel"
              class="rounded-lg border border-sr-line bg-sr-surface p-4"
            >
              <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                kWh / Peak kW Billing Accounts
              </h2>
              <%= if @accounts == [] do %>
                <p class="mt-3 text-sm text-sr-muted">
                  No power billing accounts yet. Create one via <code class="font-mono">POST /api/v1/power/billing-accounts</code>.
                </p>
              <% else %>
                <div class="mt-3 space-y-2">
                  <%= for account <- @accounts do %>
                    <button
                      id={"power-account-#{account.id}"}
                      type="button"
                      phx-click="select_account"
                      phx-value-id={account.id}
                      class={[
                        "w-full rounded-md border p-3 text-left transition",
                        if(@selected_account && @selected_account.id == account.id,
                          do: "border-sr-brand bg-sr-brand/10",
                          else: "border-sr-line bg-sr-surface hover:border-sr-brand/50"
                        )
                      ]}
                    >
                      <div class="flex items-center justify-between gap-2">
                        <span class="font-medium text-sr-ink">{account.name}</span>
                        <span class="rounded border border-sr-line px-1.5 py-0.5 font-mono text-xs text-sr-muted">
                          {account.scope_kind}: {account.scope_ref}
                        </span>
                      </div>
                      <div class="mt-1 text-xs text-sr-muted">
                        {account.customer_name} &middot; Commit {Decimal.to_string(
                          account.commitment_kw
                        )} kW &middot; {account.currency} {Decimal.to_string(account.kwh_rate)}/kWh
                      </div>
                    </button>
                  <% end %>
                </div>
              <% end %>
            </section>
          </div>

          <section
            id="power-periods-panel"
            class="rounded-lg border border-sr-line bg-sr-surface p-4"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                12-Period Power Statement History
                <%= if @selected_account do %>
                  &middot; <span class="text-sr-ink">{@selected_account.name}</span>
                <% end %>
              </h2>
              <%= if @comparison do %>
                <div class="flex flex-wrap items-center gap-3 text-xs text-sr-muted">
                  <span>Cumulative Energy:
                  <strong class="text-sr-ink">{Decimal.to_string(@comparison.total_kwh)} kWh</strong></span>
                  <span>Peak Demand:
                  <strong class="text-sr-ink">{Decimal.to_string(@comparison.max_peak_kw)} kW</strong></span>
                </div>
              <% end %>
            </div>

            <%= if @periods == [] do %>
              <p class="mt-3 text-sm text-sr-muted">
                No finalized power billing periods recorded for this account yet.
              </p>
            <% else %>
              <div class="mt-3 overflow-x-auto">
                <table class="w-full text-left text-sm">
                  <thead class="border-b border-sr-line text-xs uppercase text-sr-muted">
                    <tr>
                      <th class="py-2 pr-3">Period</th>
                      <th class="py-2 pr-3">Total kWh</th>
                      <th class="py-2 pr-3">Peak kW</th>
                      <th class="py-2 pr-3">Avg kW</th>
                      <th class="py-2 pr-3">Overage kW</th>
                      <th class="py-2 pr-3">Imbalance</th>
                      <th class="py-2 pr-3">Buckets</th>
                      <th class="py-2 text-right">Statement</th>
                    </tr>
                  </thead>
                  <tbody class="divide-y divide-sr-line">
                    <%= for period <- @periods do %>
                      <tr id={"power-period-#{period.id}"}>
                        <td class="py-2 pr-3 font-mono text-xs text-sr-ink">
                          {Date.to_iso8601(DateTime.to_date(period.period_start))}
                        </td>
                        <td class="py-2 pr-3 font-medium text-sr-ink">
                          {Decimal.to_string(period.total_kwh)} kWh
                        </td>
                        <td class="py-2 pr-3 font-mono text-xs text-sr-ink">
                          {Decimal.to_string(period.peak_kw)} kW
                        </td>
                        <td class="py-2 pr-3 font-mono text-xs text-sr-muted">
                          {Decimal.to_string(period.avg_kw)} kW
                        </td>
                        <td class="py-2 pr-3">
                          <%= if Decimal.gt?(period.overage_kw, 0) do %>
                            <span class="rounded bg-red-500/15 px-2 py-0.5 text-xs font-medium text-red-600">
                              +{Decimal.to_string(period.overage_kw)} kW
                            </span>
                          <% else %>
                            <span class="rounded bg-emerald-500/15 px-2 py-0.5 text-xs font-medium text-emerald-600">
                              Within {Decimal.to_string(period.commitment_kw)} kW
                            </span>
                          <% end %>
                        </td>
                        <td class="py-2 pr-3 font-mono text-xs text-sr-muted">
                          {Decimal.to_string(period.phase_imbalance_pct)}%
                        </td>
                        <td class="py-2 pr-3 font-mono text-xs text-sr-muted">
                          {period.observed_bucket_count}/{period.expected_bucket_count}
                        </td>
                        <td class="py-2 text-right">
                          <%= if period.status == "closed" do %>
                            <div class="inline-flex items-center gap-2">
                              <a
                                href={"/api/v1/power/billing-periods/#{period.id}/statement.pdf"}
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

          <section
            id="device-power-selector"
            class="rounded-lg border border-sr-line bg-sr-surface p-4 space-y-3"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                Device Power Inspector (Any Monitored UPS / PDU UID)
              </h2>
              <.form
                for={@inspect_device_form}
                id="device-power-inspector-form"
                phx-submit="inspect_device_form"
                class="flex items-center gap-2"
              >
                <input
                  type="text"
                  name="device_power[uid]"
                  value={@selected_device_uid || ""}
                  placeholder="ups-1.example.net"
                  class="rounded-sr-control border border-sr-line bg-sr-surface px-2.5 py-1 font-mono text-xs text-sr-ink"
                />
                <button
                  type="submit"
                  class="rounded-sr-control bg-sr-brand px-3 py-1 text-xs font-medium text-white hover:opacity-90"
                >
                  Inspect Device
                </button>
              </.form>
            </div>
            <%= if inspectable_device_uids(@edges, @accounts) != [] do %>
              <div class="flex flex-wrap gap-2">
                <%= for uid <- inspectable_device_uids(@edges, @accounts) do %>
                  <button
                    type="button"
                    phx-click="inspect_device"
                    phx-value-uid={uid}
                    class={[
                      "rounded-md border px-2 py-0.5 font-mono text-xs",
                      if(@selected_device_uid == uid,
                        do: "border-sr-brand bg-sr-brand/10 text-sr-ink",
                        else: "border-sr-line text-sr-muted hover:border-sr-brand/50"
                      )
                    ]}
                  >
                    {uid}
                  </button>
                <% end %>
              </div>
            <% end %>
          </section>

          <%= if @device_power do %>
            <section
              id="device-power-overview"
              class="rounded-lg border border-sr-line bg-sr-surface p-4"
            >
              <div class="flex flex-wrap items-center justify-between gap-2">
                <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                  3-Phase Device Power Overview &middot;
                  <span class="font-mono text-sr-ink">{@selected_device_uid}</span>
                </h2>
                <span class="rounded border border-sr-line px-2 py-0.5 text-xs text-sr-muted">
                  Phase imbalance: {@device_power.phase_imbalance_pct}%
                </span>
              </div>
              <div class="mt-3 grid grid-cols-1 gap-4 md:grid-cols-3">
                <div id="power-subsystem-input" class="rounded-md border border-sr-line p-3">
                  <div class="text-xs font-semibold uppercase text-sr-muted">Input Phases</div>
                  <div class="mt-2 space-y-1 font-mono text-xs text-sr-ink">
                    <%= if @device_power.input_phases == [] do %>
                      <span class="text-sr-muted">No input telemetry</span>
                    <% else %>
                      <%= for p <- @device_power.input_phases do %>
                        <div>
                          Phase {p.phase}: {Map.get(p, :voltage_v, "-")} V / {Map.get(
                            p,
                            :current_a,
                            "-"
                          )} A
                          <%= if Map.has_key?(p, :power_kw) do %>
                            / {p.power_kw} kW
                          <% end %>
                          <%= if Map.has_key?(p, :apparent_kva) do %>
                            / {p.apparent_kva} kVA
                          <% end %>
                          <%= if Map.has_key?(p, :energy_kwh) do %>
                            / {p.energy_kwh} kWh
                          <% end %>
                          <%= if Map.has_key?(p, :frequency_hz) do %>
                            / {p.frequency_hz} Hz
                          <% end %>
                        </div>
                      <% end %>
                    <% end %>
                  </div>
                </div>

                <div id="power-subsystem-rectifier" class="rounded-md border border-sr-line p-3">
                  <div class="text-xs font-semibold uppercase text-sr-muted">Rectifier</div>
                  <div class="mt-2 space-y-1 font-mono text-xs text-sr-ink">
                    <%= if map_size(@device_power.rectifier) == 0 do %>
                      <span class="text-sr-muted">No rectifier telemetry</span>
                    <% else %>
                      <%= for {k, v} <- @device_power.rectifier do %>
                        <div>{k}: {v}</div>
                      <% end %>
                    <% end %>
                  </div>
                </div>

                <div id="power-subsystem-dc-battery" class="rounded-md border border-sr-line p-3">
                  <div class="text-xs font-semibold uppercase text-sr-muted">
                    DC Bus &amp; Battery
                  </div>
                  <div class="mt-2 space-y-1 font-mono text-xs text-sr-ink">
                    <%= if map_size(@device_power.dc_bus) == 0 and map_size(@device_power.battery) == 0 do %>
                      <span class="text-sr-muted">No DC bus / battery telemetry</span>
                    <% else %>
                      <%= for {k, v} <- Map.merge(@device_power.dc_bus, @device_power.battery) do %>
                        <div>{k}: {v}</div>
                      <% end %>
                    <% end %>
                  </div>
                </div>

                <div id="power-subsystem-inverter" class="rounded-md border border-sr-line p-3">
                  <div class="text-xs font-semibold uppercase text-sr-muted">Inverter</div>
                  <div class="mt-2 space-y-1 font-mono text-xs text-sr-ink">
                    <%= if map_size(@device_power.inverter) == 0 do %>
                      <span class="text-sr-muted">No inverter telemetry</span>
                    <% else %>
                      <%= for {k, v} <- @device_power.inverter do %>
                        <div>{k}: {v}</div>
                      <% end %>
                    <% end %>
                  </div>
                </div>

                <div id="power-subsystem-bypass" class="rounded-md border border-sr-line p-3">
                  <div class="text-xs font-semibold uppercase text-sr-muted">Bypass Phases</div>
                  <div class="mt-2 space-y-1 font-mono text-xs text-sr-ink">
                    <%= if @device_power.bypass_phases == [] do %>
                      <span class="text-sr-muted">No bypass telemetry</span>
                    <% else %>
                      <%= for p <- @device_power.bypass_phases do %>
                        <div>
                          Phase {p.phase}: {Map.get(p, :voltage_v, "-")} V / {Map.get(
                            p,
                            :current_a,
                            "-"
                          )} A
                          <%= if Map.has_key?(p, :power_kw) do %>
                            / {p.power_kw} kW
                          <% end %>
                          <%= if Map.has_key?(p, :apparent_kva) do %>
                            / {p.apparent_kva} kVA
                          <% end %>
                          <%= if Map.has_key?(p, :energy_kwh) do %>
                            / {p.energy_kwh} kWh
                          <% end %>
                        </div>
                      <% end %>
                    <% end %>
                  </div>
                </div>

                <div id="power-subsystem-output" class="rounded-md border border-sr-line p-3">
                  <div class="text-xs font-semibold uppercase text-sr-muted">Output / PDU Phases</div>
                  <div class="mt-2 space-y-1 font-mono text-xs text-sr-ink">
                    <%= if @device_power.output_phases == [] do %>
                      <span class="text-sr-muted">No output telemetry</span>
                    <% else %>
                      <%= for p <- @device_power.output_phases do %>
                        <div>
                          Phase {p.phase}: {Map.get(p, :voltage_v, "-")} V / {Map.get(
                            p,
                            :current_a,
                            "-"
                          )} A
                          / {Map.get(p, :power_kw, "-")} kW
                          <%= if Map.has_key?(p, :apparent_kva) do %>
                            / {p.apparent_kva} kVA
                          <% end %>
                          <%= if Map.has_key?(p, :energy_kwh) do %>
                            / {p.energy_kwh} kWh
                          <% end %>
                          <%= if Map.has_key?(p, :load_pct) do %>
                            ({p.load_pct}% load)
                          <% end %>
                        </div>
                      <% end %>
                    <% end %>
                  </div>
                </div>
              </div>
            </section>
          <% end %>

          <%= if @email_modal_period do %>
            <div
              id="power-email-statement-modal"
              class="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4"
            >
              <div class="w-full max-w-lg rounded-lg border border-sr-line bg-sr-surface p-6 shadow-xl">
                <h3 class="text-lg font-semibold text-sr-ink">Email Power PDF Usage Statement</h3>
                <p class="mt-1 font-mono text-xs text-sr-muted">
                  Period: {Date.to_iso8601(DateTime.to_date(@email_modal_period.period_start))} &middot; SHA-256: {String.slice(
                    @email_modal_period.statement_sha256 || "",
                    0,
                    16
                  )}...
                </p>
                <.form
                  for={@email_form}
                  id="power-email-statement-form"
                  phx-submit="send_statement_email"
                  class="mt-4 space-y-4"
                >
                  <.input
                    field={@email_form[:recipients]}
                    type="text"
                    label="Recipients (comma-separated)"
                    placeholder="facilities@example.net, billing@example.net"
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

    {edges, edges_err} =
      case PowerService.list_topology_edges(actor: actor) do
        {:ok, list} -> {list, nil}
        {:error, reason} -> {[], "Unable to load power topology: #{inspect(reason)}"}
      end

    {accounts, accounts_err} =
      case PowerService.list_billing_accounts(actor: actor) do
        {:ok, list} -> {list, nil}
        {:error, reason} -> {[], "Unable to load power billing accounts: #{inspect(reason)}"}
      end

    selected = socket.assigns[:selected_account] || List.first(accounts)

    socket =
      socket
      |> assign(:edges, edges)
      |> assign(:accounts, accounts)
      |> assign(:selected_account, selected)
      |> assign(:load_error, edges_err || accounts_err)

    if selected do
      load_account_comparison(socket, selected.id, actor)
    else
      socket |> assign(:comparison, nil) |> assign(:periods, [])
    end
  end

  defp load_account_comparison(socket, account_id, actor) do
    case PowerService.twelve_period_comparison(account_id, actor: actor) do
      {:ok, comparison} ->
        socket
        |> assign(:comparison, comparison)
        |> assign(:periods, Enum.reverse(comparison.periods))

      {:error, reason} ->
        socket
        |> assign(:comparison, nil)
        |> assign(:periods, [])
        |> assign(:load_error, "Unable to load power billing periods: #{inspect(reason)}")
    end
  end

  defp load_device_power(socket, uid) do
    socket =
      socket
      |> assign(:selected_device_uid, uid)
      |> assign(:inspect_device_form, to_form(%{"uid" => uid}, as: :device_power))

    case PowerService.device_power_overview(uid) do
      {:ok, overview} ->
        socket
        |> assign(:device_power, overview)
        |> assign(:telemetry_error, nil)

      {:error, reason} ->
        socket
        |> assign(:device_power, nil)
        |> assign(:telemetry_error, "Power telemetry unavailable for #{uid}: #{inspect(reason)}")
    end
  end

  defp inspectable_device_uids(edges, accounts) do
    edge_uids = Enum.flat_map(edges, &[&1.source_uid, &1.target_uid])

    account_uids =
      Enum.flat_map(accounts, fn acct ->
        case acct.target_device_uids do
          list when is_list(list) -> list
          _ -> []
        end
      end)

    (edge_uids ++ account_uids)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp normalize_uid(uid) when is_binary(uid) do
    case String.trim(uid) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_uid(_), do: nil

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
end
