defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Channels do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.ChannelEditor
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Shared
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Contracts
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.EdgeRouteSafety
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation

  def channels_tab(assigns) do
    ~H"""
    <div class="space-y-4">
      <.ui_panel>
        <:header>
          <div>
            <div class="text-sm font-semibold">Channels</div>
            <p class="text-xs text-sr-muted">
              A channel is one configured destination. Retries keep a delivery pending until
              max attempts is exhausted; only then does it become terminally failed and, if a
              fallback is set and fail-closed is off, fail over one hop.
            </p>
          </div>
          <.ui_button :if={@can_manage} size="sm" variant="primary" phx-click="new_channel">
            <.icon name="hero-plus" class="size-4" /> New channel
          </.ui_button>
        </:header>

        <Shared.loading_skeleton loading={@loading} />

        <div :if={not @loading} class="overflow-x-auto">
          <table class={ui_table_class(size: "sm", class: "w-full")}>
            <thead>
              <tr>
                <th scope="col">Name</th>
                <th scope="col">Provider</th>
                <th scope="col">Route</th>
                <th scope="col">Health</th>
                <th scope="col">Limits</th>
                <th scope="col">Failover</th>
                <th scope="col" class="text-right">Actions</th>
              </tr>
            </thead>
            <tbody id="notification-channels" phx-update="stream">
              <tr :for={{dom_id, channel} <- @streams.channels} id={dom_id}>
                <td>
                  <div class="font-medium text-sr-ink">{channel.name}</div>
                  <div :if={channel.description} class="text-xs text-sr-muted">
                    {Presentation.truncate(channel.description, 80)}
                  </div>
                  <Shared.state_badge
                    label={if channel.enabled, do: "Enabled", else: "Disabled"}
                    variant={if channel.enabled, do: "success", else: "ghost"}
                  />
                </td>
                <td>
                  <div>{provider_name(channel)}</div>
                  <div class="text-xs text-sr-muted">
                    {Presentation.provider_type_label(provider_field(channel, :provider_type))}
                  </div>
                </td>
                <td>
                  <div>{Presentation.execution_route_label(channel.execution_route)}</div>
                  <div :if={channel.agent_uid} class="text-xs text-sr-muted">
                    agent {channel.agent_uid}
                  </div>
                  <div :if={channel.partition_id} class="text-xs text-sr-muted">
                    partition {channel.partition_id}
                  </div>
                </td>
                <td>
                  <Shared.state_badge
                    label={Presentation.channel_health_label(channel.health)}
                    variant={Presentation.channel_health_variant(channel.health)}
                  />
                  <div class="text-xs text-sr-muted">
                    ok
                    <.user_time
                      id={"notification-channel-#{channel.id}-last-success-at"}
                      value={channel.last_success_at}
                      timezone={@timezone}
                      style={:full}
                      fallback="-"
                    />
                  </div>
                  <div class="text-xs text-sr-muted">
                    fail
                    <.user_time
                      id={"notification-channel-#{channel.id}-last-failure-at"}
                      value={channel.last_failure_at}
                      timezone={@timezone}
                      style={:full}
                      fallback="-"
                    />
                  </div>
                  <details :if={channel.last_error} class="mt-1">
                    <summary class="cursor-pointer text-xs text-sr-brand">Last error</summary>
                    <p class="mt-1 max-w-xs break-words text-xs text-sr-muted">
                      {Presentation.truncate(channel.last_error, 300)}
                    </p>
                    <Shared.contract_view
                      id={"channel-#{channel.id}-health-contract"}
                      view={Contracts.channel_health_view(channel, Shared.channel_provider(channel))}
                      class="mt-2 max-w-xs"
                      timezone={@timezone}
                    />
                  </details>
                </td>
                <td class="text-xs text-sr-muted">
                  <div>max attempts {channel.max_attempts}</div>
                  <div>rate {channel.rate_limit_per_minute || "unlimited"}/min</div>
                </td>
                <td class="text-xs text-sr-muted">
                  <div>{fallback_label(channel, @channel_index)}</div>
                  <div :if={channel.fail_closed}>fail closed: no failover</div>
                  <ChannelEditor.channel_failover_badge advisory={
                    EdgeRouteSafety.channel_advisory(channel, @channel_index)
                  } />
                </td>
                <td class="text-right">
                  <div class="inline-flex gap-1">
                    <.ui_button
                      :if={@can_manage}
                      size="xs"
                      variant="ghost"
                      phx-click="edit_channel"
                      phx-value-id={channel.id}
                    >
                      Edit
                    </.ui_button>
                    <.ui_button
                      :if={@can_manage and channel.enabled}
                      size="xs"
                      variant="ghost"
                      phx-click="confirm_disable_channel"
                      phx-value-id={channel.id}
                    >
                      Disable
                    </.ui_button>
                    <.ui_button
                      :if={@can_manage and not channel.enabled}
                      size="xs"
                      variant="ghost"
                      phx-click="enable_channel"
                      phx-value-id={channel.id}
                    >
                      Enable
                    </.ui_button>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.ui_panel>

      <ChannelEditor.channel_editor
        :if={@channel_form}
        form={@channel_form}
        providers={@providers}
        channel_index={@channel_index}
        can_test={@can_test}
        test_result={@test_result}
      />
    </div>
    """
  end

  defp provider_name(%{provider: %{display_name: name}}) when is_binary(name), do: name
  defp provider_name(_channel), do: "(provider unavailable)"

  defp provider_field(%{provider: provider}, key) when is_map(provider), do: Map.get(provider, key)
  defp provider_field(_channel, _key), do: nil

  defp fallback_label(%{fallback_channel_id: nil}, _index), do: "none"

  defp fallback_label(%{fallback_channel_id: id}, index) do
    case Map.get(index, to_string(id)) do
      nil -> "channel #{id}"
      channel -> channel.name
    end
  end

  defp fallback_label(_channel, _index), do: "none"
end
