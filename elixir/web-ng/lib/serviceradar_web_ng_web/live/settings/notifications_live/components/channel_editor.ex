defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.ChannelEditor do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.PluginConfigForm
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Shared
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Contracts
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.EdgeRouteSafety
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation

  attr :form, :map, required: true
  attr :providers, :list, default: []
  attr :channel_index, :map, default: %{}
  attr :can_test, :boolean, default: false
  attr :test_result, :map, default: nil

  def channel_editor(assigns) do
    assigns =
      assigns
      |> assign(:provider, assigns.form[:provider])
      |> assign(:config_contract, Contracts.config_contract(assigns.form[:provider]))
      |> assign(:warnings, assigns.form[:warnings] || [])
      |> assign(:mailer_warning, assigns.form[:mailer_warning])

    ~H"""
    <.ui_panel>
      <:header>
        <div>
          <div class="text-sm font-semibold">
            {if @form.mode == :new, do: "New channel", else: "Edit channel"}
          </div>
          <p class="text-xs text-sr-muted">
            The configuration form is rendered from the provider's own config schema, so a new
            provider needs no web-ng change. Secret fields never show a stored value.
          </p>
        </div>
        <.ui_button type="button" size="sm" variant="ghost" phx-click="cancel_channel_form">
          Close
        </.ui_button>
      </:header>

      <form phx-change="validate_channel" phx-submit="save_channel" class="space-y-4">
        <div :if={@warnings != []} class={ui_alert_class(variant: "warning")}>
          <div>
            <div class="font-medium">Check this configuration</div>
            <ul class="mt-1 list-disc space-y-1 pl-5">
              <li :for={warning <- @warnings}>{warning}</li>
            </ul>
          </div>
        </div>

        <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Name</span>
            <input
              type="text"
              name="channel[name]"
              value={@form.params["name"]}
              required
              class={ui_field_class(class: "w-full")}
            />
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Description</span>
            <input
              type="text"
              name="channel[description]"
              value={@form.params["description"]}
              class={ui_field_class(class: "w-full")}
            />
          </label>

          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Provider</span>
            <select
              name="channel[provider_id]"
              class={ui_field_class(class: "w-full")}
              disabled={@form.mode != :new}
            >
              <option value="">Select a provider</option>
              <option
                :for={provider <- @providers}
                value={provider.id}
                selected={to_string(provider.id) == @form.params["provider_id"]}
              >
                {provider.display_name} ({provider.provider_key})
              </option>
            </select>
            <span class="text-xs text-sr-muted">
              A provider cannot be swapped on a saved channel: the stored configuration is shaped
              by the provider's schema. Rebinding a destination is a new channel.
            </span>
          </label>

          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Execution route</span>
            <select name="channel[execution_route]" class={ui_field_class(class: "w-full")}>
              <option
                :for={{label, value} <- Presentation.route_options_for(supported_routes(@provider))}
                value={value}
                selected={value == @form.params["execution_route"]}
              >
                {label}
              </option>
            </select>
            <span class="text-xs text-sr-muted">
              Control plane egresses from the platform and is the recommended default. The channel
              partition is bound server-side from the agent's mTLS session and is never editable.
            </span>
          </label>

          <label :if={@form.params["execution_route"] == "edge_agent"} class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Agent UID</span>
            <input
              type="text"
              name="channel[agent_uid]"
              value={@form.params["agent_uid"]}
              class={ui_field_class(class: "w-full")}
            />
            <span class="text-xs text-sr-muted">Required when the route is edge agent.</span>
          </label>

          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Max attempts</span>
            <input
              type="number"
              min="1"
              max="20"
              name="channel[max_attempts]"
              value={@form.params["max_attempts"]}
              class={ui_field_class(class: "w-full")}
            />
            <span class="text-xs text-sr-muted">
              Provider default {provider_default_attempts(@provider)}. A delivery stays pending
              with a next attempt scheduled until max attempts is exhausted; only then does it
              become terminally failed.
            </span>
          </label>

          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Rate limit per minute</span>
            <input
              type="number"
              min="1"
              name="channel[rate_limit_per_minute]"
              value={@form.params["rate_limit_per_minute"]}
              class={ui_field_class(class: "w-full")}
            />
            <span class="text-xs text-sr-muted">Leave blank for no budget.</span>
          </label>
        </div>

        <.failover_fields params={@form.params} channel_index={@channel_index} />

        <div :if={@provider} class="rounded-sr-surface border border-sr-line p-3">
          <div class="mb-2 flex flex-wrap items-center gap-2">
            <span class="text-sm font-semibold">Provider configuration</span>
            <.ui_badge size="sm" variant="ghost">
              {config_source_label(@config_contract.source)}
            </.ui_badge>
          </div>
          <p :for={diagnostic <- @config_contract.diagnostics} class="mb-2 text-xs text-warning">
            {diagnostic}
          </p>
          <div
            :if={@mailer_warning}
            class="mb-3 rounded-sr-surface border border-warning/40 bg-warning/10 p-3 text-sm text-warning"
          >
            <div class="font-medium">Outbound mail is not ready</div>
            <p class="mt-1 text-xs">{@mailer_warning}</p>
            <p class="mt-1 text-xs">
              Email channels use the deployment mailer. Configure it under
              Settings -&gt; Mail before sending.
            </p>
          </div>
          <PluginConfigForm.plugin_config_fields
            schema={@config_contract.schema}
            params={@form.config_params || %{}}
            base_name="config"
          />
        </div>

        <div class="flex flex-wrap items-center gap-2">
          <.ui_button type="submit" size="sm" variant="primary">Save channel</.ui_button>
          <.ui_button
            :if={@can_test}
            type="button"
            size="sm"
            variant="neutral"
            phx-click="test_channel"
          >
            <.icon name="hero-paper-airplane" class="size-4" /> Send test
          </.ui_button>
          <span :if={not @can_test} class="text-xs text-sr-muted">
            Test send needs notifications.test.send.
          </span>
        </div>
      </form>

      <div :if={@test_result} class="mt-4">
        <div class={
          ui_alert_class(variant: if(@test_result.status == :ok, do: "success", else: "error"))
        }>
          <div class="min-w-0">
            <div class="font-medium">{@test_result.headline}</div>
            <p :if={@test_result.error_class} class="text-xs">
              error class {@test_result.error_class}
            </p>
            <p :if={@test_result.detail} class="mt-1 break-words text-xs">{@test_result.detail}</p>
            <dl :if={@test_result.summary != []} class="mt-2 grid grid-cols-2 gap-x-3 text-xs">
              <div :for={{key, value} <- @test_result.summary} class="contents">
                <dt class="text-sr-muted">{key}</dt>
                <dd class="break-words">{value}</dd>
              </div>
            </dl>
            <p class="mt-2 text-xs text-sr-muted">
              A test send is never attributed to an alert. Any delivery row a test writes carries
              is_test and is excluded from every alert notification count.
            </p>
          </div>
        </div>
      </div>
    </.ui_panel>
    """
  end

  attr :params, :map, required: true
  attr :channel_index, :map, default: %{}

  @doc """
  Failover configuration, given its own section rather than two fields in a grid.

  On the `:edge_agent` route these two fields decide whether a page survives the
  site going dark, so they are not interchangeable with rate limits. The section
  is emphasised, states the at-most-once constraint that makes it matter, and
  renders `EdgeRouteSafety.channel_advisory/2` live on every `phx-change` - so
  the consequence of ticking fail closed is on screen at the moment it is
  ticked, not in a delivery log three days later.

  On the `:control_plane` route the advisory is `nil` and the section renders
  plainly, because the condition does not exist when egress is from the platform.
  """
  def failover_fields(assigns) do
    assigns =
      assigns
      |> assign(:edge?, assigns.params["execution_route"] == "edge_agent")
      |> assign(:advisory, EdgeRouteSafety.channel_advisory(assigns.params, assigns.channel_index))

    ~H"""
    <fieldset
      class={[
        "space-y-3 rounded-sr-surface border p-3",
        if(@edge?, do: "border-amber-500/50 bg-amber-500/5", else: "border-sr-line")
      ]}
      data-failover-fields
      data-execution-route={@params["execution_route"]}
    >
      <legend class="px-1 text-sm font-semibold">
        {if @edge?, do: "Failover (required reading on the edge route)", else: "Failover"}
      </legend>

      <p class="text-xs text-sr-muted">
        Failover is one hop, taken when retries are exhausted or the agent is offline. It is not
        escalation: it substitutes a destination for the same page.
      </p>

      <p :if={@edge?} class="text-xs text-sr-muted">
        This channel egresses from a site agent. Agent commands are at-most-once with no
        store-and-forward, and core is the component that detects a site went dark, so these two
        fields decide whether the site-down page for this site can be delivered at all.
      </p>

      <.channel_failover_advisory advisory={@advisory} />

      <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
        <label class="space-y-1">
          <span class="text-sm font-medium text-sr-ink">Failover channel</span>
          <select name="channel[fallback_channel_id]" class={ui_field_class(class: "w-full")}>
            <option value="">None</option>
            <option
              :for={{id, channel} <- Enum.sort_by(@channel_index, fn {_id, c} -> c.name end)}
              :if={id != @params["id"]}
              value={id}
              selected={id == @params["fallback_channel_id"]}
            >
              {channel.name} ({Presentation.execution_route_label(channel.execution_route)})
            </option>
          </select>
          <span class="text-xs text-sr-muted">
            {if @edge?,
              do:
                "Pick a control-plane channel: it is the only one that can page while this site is unreachable.",
              else: "One hop, taken when retries are exhausted."}
          </span>
        </label>

        <label class="flex items-start gap-2 pt-6">
          <input type="hidden" name="channel[fail_closed]" value="false" />
          <input
            type="checkbox"
            name="channel[fail_closed]"
            value="true"
            checked={Shared.truthy?(@params["fail_closed"])}
            class={ui_checkbox_class()}
          />
          <span class="space-y-1">
            <span class="block text-sm text-sr-ink">Fail closed (never fail over)</span>
            <span :if={@edge?} class="block text-xs text-sr-muted">
              On a site-agent channel this is a decision to drop the page rather than deliver it
              somewhere else. Leave it off unless a page reaching another destination is worse
              than no page at all.
            </span>
          </span>
        </label>
      </div>
    </fieldset>
    """
  end

  attr :advisory, :map, default: nil

  @doc """
  The compact form of the advisory, for the saved channel row.

  Carries the full sentence as a title so the row states the condition and the
  operator can read the reasoning without opening the editor. The badge text
  alone carries the meaning; the colour is never the only signal.
  """
  def channel_failover_badge(assigns) do
    ~H"""
    <Shared.state_badge
      :if={@advisory}
      label={@advisory.badge}
      variant={advisory_variant(@advisory)}
      hint={@advisory.message}
    />
    """
  end

  attr :advisory, :map, default: nil

  @doc """
  The per-channel edge-failover advisory (design D3, mitigation 1).

  Rendered in the editor and, in compact badge form, on the saved channel row.
  Like the policy warning it never blocks a save: an operator may knowingly ship
  a fail-closed site channel, and the requirement is that they are told.
  """
  def channel_failover_advisory(assigns) do
    ~H"""
    <div
      :if={@advisory}
      class={ui_alert_class(variant: advisory_variant(@advisory))}
      data-channel-failover-advisory={to_string(@advisory.level)}
    >
      <div>
        <div class="font-medium">{@advisory.headline}</div>
        <p class="mt-1">{@advisory.message}</p>
        <p :if={@advisory.remediation} class="mt-1">{@advisory.remediation}</p>
      </div>
    </div>
    """
  end

  defp config_source_label(:package), do: "from the package manifest"
  defp config_source_label(:provider), do: "from the provider record"
  defp config_source_label(_source), do: "no configuration schema"

  defp provider_default_attempts(%{default_max_attempts: value}) when is_integer(value), do: value
  defp provider_default_attempts(_provider), do: 3

  defp supported_routes(%{supported_routes: routes}) when is_list(routes), do: routes
  defp supported_routes(_provider), do: [:control_plane]

  defp advisory_variant(%{level: :error}), do: "error"
  defp advisory_variant(%{level: :warning}), do: "warning"
  defp advisory_variant(%{level: :ok}), do: "success"
  defp advisory_variant(_advisory), do: "ghost"
end
