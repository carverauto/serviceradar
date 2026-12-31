defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Policies do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Shared
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation

  attr :policies, :list, default: []
  attr :can_manage, :boolean, default: false
  attr :channel_index, :map, default: %{}
  attr :policy_warnings, :map, default: %{}

  def policies_panel(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div>
          <div class="text-sm font-semibold">Escalation policies</div>
          <p class="text-xs text-sr-muted">
            A step holds a SET of channels: several channels in one step is fan-out, a later step
            gated on non-acknowledgement is escalation. Step delays are measured from the alert
            fire time, not from the previous dispatch.
          </p>
        </div>
        <.ui_button :if={@can_manage} size="sm" variant="primary" phx-click="new_policy">
          <.icon name="hero-plus" class="size-4" /> New policy
        </.ui_button>
      </:header>

      <Shared.empty_state :if={@policies == []} message="No escalation policies yet." />

      <div :for={policy <- @policies} class="space-y-2 border-b border-sr-line py-3 last:border-b-0">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <div>
            <div class="font-medium text-sr-ink">{policy.name}</div>
            <div class="text-xs text-sr-muted">
              repeat {policy.repeat_count}x every {policy.repeat_interval_seconds}s;
              resolve notifies {if policy.resolve_notifies, do: "yes", else: "no"}
            </div>
          </div>
          <.ui_button
            :if={@can_manage}
            size="xs"
            variant="ghost"
            phx-click="edit_policy"
            phx-value-id={policy.id}
          >
            Edit
          </.ui_button>
        </div>

        <.edge_route_warning warning={Map.get(@policy_warnings, to_string(policy.id))} />

        <ol class="space-y-1">
          <li
            :for={step <- policy_steps(policy)}
            class="flex flex-wrap items-baseline gap-2 rounded-sr-control bg-sr-subtle/60 px-3 py-2 text-sm"
          >
            <span class="font-mono text-xs text-sr-muted">t+{humanize_delay(step.delay_seconds)}</span>
            <span class="text-xs text-sr-muted">step {step.step_number}</span>
            <Shared.state_badge
              label={if step.condition == :always, do: "always", else: "if unacknowledged"}
              variant={if step.condition == :always, do: "info", else: "warning"}
            />
            <span class="flex flex-wrap gap-1">
              <.ui_badge
                :for={channel_id <- step_channel_ids(step)}
                size="xs"
                variant={channel_badge_variant(channel_id, @channel_index)}
              >
                {Shared.channel_label(channel_id, @channel_index)}
              </.ui_badge>
            </span>
            <span :if={step_channel_ids(step) == []} class="text-xs text-error">
              no channel: this step delivers nothing
            </span>
            <span :if={degraded_channels(step, @channel_index) != []} class="text-xs text-warning">
              {Enum.join(degraded_channels(step, @channel_index), ", ")} unavailable; deliveries to
              this step record suppression reason channel disabled
            </span>
          </li>
        </ol>
      </div>
    </.ui_panel>
    """
  end

  attr :warning, :map, default: nil

  @doc """
  The edge-only escalation warning (design D3).

  Non-blocking by design: an operator may knowingly ship an edge-only ladder. It
  renders on the policy row and on every route bound to the policy, not only
  inside the editor at save time, because the configuration is still wrong after
  the editor closes.
  """
  def edge_route_warning(assigns) do
    ~H"""
    <div :if={@warning} class={ui_alert_class(variant: "warning")} data-edge-route-warning>
      <div>
        <div class="font-medium">This policy cannot deliver a site-down page</div>
        <p class="mt-1">{@warning.message}</p>
        <p class="mt-1">{@warning.remediation}</p>
      </div>
    </div>
    """
  end

  attr :form, :map, required: true
  attr :channel_index, :map, default: %{}

  def policy_editor(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div>
          <div class="text-sm font-semibold">
            {if @form.mode == :new, do: "New escalation policy", else: "Edit escalation policy"}
          </div>
          <p class="text-xs text-sr-muted">
            Steps renumber contiguously from 1 as they are added, removed, or reordered.
          </p>
        </div>
        <.ui_button type="button" size="sm" variant="ghost" phx-click="cancel_policy_form">
          Close
        </.ui_button>
      </:header>

      <form phx-change="validate_policy" phx-submit="save_policy" class="space-y-4">
        <div :if={@form[:error]} class={ui_alert_class(variant: "error")}>{@form.error}</div>
        <.edge_route_warning warning={@form[:warning]} />

        <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Name</span>
            <input
              type="text"
              name="policy[name]"
              value={@form.params["name"]}
              required
              class={ui_field_class(class: "w-full")}
            />
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Repeat count</span>
            <input
              type="number"
              min="0"
              name="policy[repeat_count]"
              value={@form.params["repeat_count"]}
              class={ui_field_class(class: "w-full")}
            />
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Repeat interval seconds</span>
            <input
              type="number"
              min="0"
              name="policy[repeat_interval_seconds]"
              value={@form.params["repeat_interval_seconds"]}
              class={ui_field_class(class: "w-full")}
            />
            <span class="text-xs text-sr-muted">
              The alert rule's renotify interval is the floor: a policy may only make repeats less
              frequent, never more.
            </span>
          </label>
          <label class="flex items-center gap-2 pt-6">
            <input type="hidden" name="policy[resolve_notifies]" value="false" />
            <input
              type="checkbox"
              name="policy[resolve_notifies]"
              value="true"
              checked={Shared.truthy?(@form.params["resolve_notifies"])}
              class={ui_checkbox_class()}
            />
            <span class="text-sm text-sr-ink">Notify on resolve</span>
          </label>
        </div>

        <div class="space-y-3">
          <div
            :for={{step, index} <- Enum.with_index(@form.steps)}
            class="rounded-sr-surface border border-sr-line p-3"
          >
            <div class="mb-2 flex flex-wrap items-center justify-between gap-2">
              <div class="text-sm font-semibold">
                Step {index + 1} - t+{humanize_delay(Shared.parse_int(step["delay_seconds"]))}
              </div>
              <div class="flex gap-1">
                <.ui_button
                  type="button"
                  size="xs"
                  variant="ghost"
                  phx-click="move_step"
                  phx-value-index={index}
                  phx-value-direction="up"
                  aria-label={"Move step #{index + 1} earlier"}
                >
                  <.icon name="hero-arrow-up" class="size-3.5" />
                </.ui_button>
                <.ui_button
                  type="button"
                  size="xs"
                  variant="ghost"
                  phx-click="move_step"
                  phx-value-index={index}
                  phx-value-direction="down"
                  aria-label={"Move step #{index + 1} later"}
                >
                  <.icon name="hero-arrow-down" class="size-3.5" />
                </.ui_button>
                <.ui_button
                  type="button"
                  size="xs"
                  variant="ghost"
                  phx-click="remove_step"
                  phx-value-index={index}
                  aria-label={"Remove step #{index + 1}"}
                >
                  <.icon name="hero-trash" class="size-3.5" />
                </.ui_button>
              </div>
            </div>

            <div class="grid grid-cols-1 gap-3 md:grid-cols-2">
              <label class="space-y-1">
                <span class="text-sm font-medium text-sr-ink">Delay seconds from alert fire</span>
                <input
                  type="number"
                  min="0"
                  name={"policy[steps][#{index}][delay_seconds]"}
                  value={step["delay_seconds"]}
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </label>
              <label class="space-y-1">
                <span class="text-sm font-medium text-sr-ink">Condition</span>
                <select
                  name={"policy[steps][#{index}][condition]"}
                  class={ui_field_class(size: "sm", class: "w-full")}
                >
                  <option value="always" selected={step["condition"] == "always"}>Always</option>
                  <option
                    value="if_unacknowledged"
                    selected={step["condition"] == "if_unacknowledged"}
                  >
                    If unacknowledged
                  </option>
                </select>
              </label>
            </div>

            <fieldset class="mt-3">
              <legend class="text-sm font-medium text-sr-ink">
                Channels (a set - every one is paged at this step)
              </legend>
              <div class="mt-1 grid grid-cols-1 gap-1 md:grid-cols-3">
                <label
                  :for={{id, channel} <- Enum.sort_by(@channel_index, fn {_id, c} -> c.name end)}
                  class="flex items-center gap-2 text-sm"
                >
                  <input
                    type="checkbox"
                    name={"policy[steps][#{index}][channel_ids][]"}
                    value={id}
                    checked={id in (step["channel_ids"] || [])}
                    class={ui_checkbox_class(size: "xs")}
                  />
                  <span>{channel.name}</span>
                  <span class="text-xs text-sr-muted">
                    {Presentation.execution_route_label(channel.execution_route)}
                  </span>
                </label>
              </div>
              <p :if={(step["channel_ids"] || []) == []} class="mt-1 text-xs text-error">
                A step must name at least one channel.
              </p>
            </fieldset>
          </div>
        </div>

        <div class="flex flex-wrap gap-2">
          <.ui_button type="button" size="sm" variant="neutral" phx-click="add_step">
            <.icon name="hero-plus" class="size-4" /> Add step
          </.ui_button>
          <.ui_button type="submit" size="sm" variant="primary">Save policy</.ui_button>
        </div>
      </form>
    </.ui_panel>
    """
  end

  defp policy_steps(%{steps: steps}) when is_list(steps), do: Enum.sort_by(steps, & &1.step_number)
  defp policy_steps(_policy), do: []

  defp step_channel_ids(%{step_channels: links}) when is_list(links) do
    Enum.map(links, &to_string(&1.channel_id))
  end

  defp step_channel_ids(_step), do: []

  defp channel_badge_variant(id, index) do
    case Map.get(index, to_string(id)) do
      nil -> "error"
      %{enabled: false} -> "warning"
      %{execution_route: :edge_agent} -> "warning"
      _channel -> "ghost"
    end
  end

  # A step referencing a disabled or missing channel is flagged where the
  # operator reads the ladder, not only when a delivery later records
  # `channel_disabled`.
  defp degraded_channels(step, index) do
    step
    |> step_channel_ids()
    |> Enum.flat_map(fn id ->
      case Map.get(index, id) do
        nil -> ["channel #{id} (missing)"]
        %{enabled: false, name: name} -> ["#{name} (disabled)"]
        _channel -> []
      end
    end)
  end

  defp humanize_delay(nil), do: "0s"
  defp humanize_delay(seconds) when seconds < 60, do: "#{seconds}s"
  defp humanize_delay(seconds) when seconds < 3600, do: "#{div(seconds, 60)}m"
  defp humanize_delay(seconds), do: "#{div(seconds, 3600)}h"
end
