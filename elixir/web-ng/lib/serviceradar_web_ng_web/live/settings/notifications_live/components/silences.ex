defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Silences do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Shared
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Predicate
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Presentation

  def silences_tab(assigns) do
    ~H"""
    <div class="space-y-4">
      <.ui_panel>
        <:header>
          <div>
            <div class="text-sm font-semibold">Currently suppressed</div>
            <p class="text-xs text-sr-muted">
              What is being withheld right now, by reason, across every suppression source the
              platform evaluates. Each reason links into the Delivery Log filtered to it.
            </p>
          </div>
        </:header>

        <Shared.loading_skeleton loading={@loading} />

        <div :if={not @loading and @suppression}>
          <Shared.empty_state
            :if={@suppression.counts == []}
            message="Nothing is being suppressed in this window."
          />
          <div class="grid grid-cols-2 gap-2 md:grid-cols-3 lg:grid-cols-5">
            <.link
              :for={{reason, count} <- @suppression.counts}
              patch={
                ~p"/settings/notifications/deliveries?#{%{"suppression_reason" => to_string(reason), "state" => "suppressed"}}"
              }
              class="rounded-sr-control border border-sr-line px-3 py-2 hover:bg-sr-subtle"
            >
              <div class="text-lg font-semibold text-sr-ink">{count}</div>
              <div class="text-xs text-sr-ink/80">
                {Presentation.suppression_reason_label(reason)}
              </div>
              <div class="mt-1 text-[11px] leading-tight text-sr-muted">
                {Presentation.suppression_reason_explanation(reason)}
              </div>
            </.link>
          </div>
          <p :if={@suppression.saturated?} class="mt-2 text-xs text-sr-muted">
            Counts are a floor: the sample of {@suppression.sampled} withheld decisions was
            saturated. Narrow the window in the Delivery Log for an exact figure.
          </p>
        </div>
      </.ui_panel>

      <.ui_panel>
        <:header>
          <div>
            <div class="text-sm font-semibold">Silences</div>
            <p class="text-xs text-sr-muted">
              A silence never deletes a notification: matching dispatches are recorded as
              suppressed with reason silence, so they stay answerable in the Delivery Log.
            </p>
          </div>
          <.ui_button :if={@can_manage} size="sm" variant="primary" phx-click="new_silence">
            <.icon name="hero-plus" class="size-4" /> New silence
          </.ui_button>
        </:header>

        <div :if={not @loading} class="overflow-x-auto">
          <table class={ui_table_class(size: "sm", class: "w-full")}>
            <thead>
              <tr>
                <th scope="col">Silence</th>
                <th scope="col">State</th>
                <th scope="col">Window</th>
                <th scope="col">Matches</th>
                <th scope="col">Comment</th>
                <th scope="col">Suppressed</th>
                <th scope="col" class="text-right">Actions</th>
              </tr>
            </thead>
            <tbody id="notification-silences" phx-update="stream">
              <tr :for={{dom_id, silence} <- @streams.silences} id={dom_id}>
                <td>
                  <div class="font-medium text-sr-ink">{silence.name || "(unnamed)"}</div>
                  <div class="text-xs text-sr-muted">
                    by {silence.created_by || "platform user"}
                  </div>
                </td>
                <td>
                  <Shared.state_badge
                    label={Presentation.silence_state_label(silence.state)}
                    variant={Presentation.silence_state_variant(silence.state)}
                  />
                </td>
                <td class="text-xs text-sr-muted">
                  <div>
                    <.user_time
                      id={"notification-silence-#{silence.id}-starts-at"}
                      value={silence.starts_at}
                      timezone={@timezone}
                      style={:full}
                      fallback="-"
                    />
                  </div>
                  <div>
                    to
                    <.user_time
                      id={"notification-silence-#{silence.id}-ends-at"}
                      value={silence.ends_at}
                      timezone={@timezone}
                      style={:full}
                      fallback="-"
                    />
                  </div>
                </td>
                <td class="max-w-xs break-words text-xs text-sr-muted">
                  {Predicate.summarize(silence.matchers)}
                </td>
                <td class="max-w-xs break-words text-xs">{silence.comment}</td>
                <td class="text-xs">
                  <.link
                    patch={
                      ~p"/settings/notifications/deliveries?#{%{"suppression_reason" => "silence", "state" => "suppressed"}}"
                    }
                    class="text-sr-brand hover:underline"
                  >
                    {Map.get(@silence_counts, to_string(silence.id), 0)}
                  </.link>
                </td>
                <td class="text-right">
                  <div class="inline-flex gap-1">
                    <.ui_button
                      :if={@can_manage and silence.state in [:scheduled, :active]}
                      size="xs"
                      variant="ghost"
                      phx-click="edit_silence"
                      phx-value-id={silence.id}
                    >
                      Edit
                    </.ui_button>
                    <.ui_button
                      :if={@can_manage and silence.state in [:scheduled, :active]}
                      size="xs"
                      variant="ghost"
                      phx-click="confirm_cancel_silence"
                      phx-value-id={silence.id}
                    >
                      Cancel
                    </.ui_button>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.ui_panel>

      <.silence_editor :if={@silence_form} form={@silence_form} />
    </div>
    """
  end

  attr :form, :map, required: true

  def silence_editor(assigns) do
    ~H"""
    <.ui_panel>
      <:header>
        <div>
          <div class="text-sm font-semibold">
            {if @form.mode == :new, do: "New silence", else: "Edit silence"}
          </div>
          <p class="text-xs text-sr-muted">
            The creator is taken from your authenticated session; a submitted creator id is
            ignored.
          </p>
        </div>
        <.ui_button type="button" size="sm" variant="ghost" phx-click="cancel_silence_form">
          Close
        </.ui_button>
      </:header>

      <form phx-change="validate_silence" phx-submit="save_silence" class="space-y-4">
        <div :if={@form[:error]} class={ui_alert_class(variant: "error")}>{@form.error}</div>

        <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Name</span>
            <input
              type="text"
              name="silence[name]"
              value={@form.params["name"]}
              class={ui_field_class(class: "w-full")}
            />
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Comment (required)</span>
            <input
              type="text"
              name="silence[comment]"
              value={@form.params["comment"]}
              required
              aria-describedby="silence-comment-help"
              class={ui_field_class(class: "w-full")}
            />
            <span id="silence-comment-help" class="text-xs text-sr-muted">
              A silence without a stated reason is indistinguishable from a bug weeks later.
            </span>
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Starts at (UTC)</span>
            <input
              type="datetime-local"
              name="silence[starts_at]"
              value={@form.params["starts_at"]}
              class={ui_field_class(class: "w-full")}
            />
          </label>
          <label class="space-y-1">
            <span class="text-sm font-medium text-sr-ink">Ends at (UTC)</span>
            <input
              type="datetime-local"
              name="silence[ends_at]"
              value={@form.params["ends_at"]}
              required
              class={ui_field_class(class: "w-full")}
            />
          </label>
        </div>

        <div class="rounded-sr-surface border border-sr-line p-3">
          <div class="mb-2 flex flex-wrap items-center justify-between gap-2">
            <div class="text-sm font-semibold">Matchers</div>
            <label class="flex items-center gap-2 text-xs text-sr-muted">
              Combine with
              <select name="silence[combinator]" class={ui_field_class(size: "xs", class: "w-24")}>
                <option value="all" selected={@form.params["combinator"] == "all"}>ALL (AND)</option>
                <option value="any" selected={@form.params["combinator"] == "any"}>ANY (OR)</option>
              </select>
            </label>
          </div>

          <div class="space-y-2">
            <div
              :for={{row, index} <- Enum.with_index(@form.rows)}
              class="grid grid-cols-1 gap-2 md:grid-cols-[minmax(0,2fr)_minmax(0,1fr)_minmax(0,2fr)_auto]"
            >
              <select
                name={"silence[rows][#{index}][field]"}
                class={ui_field_class(size: "sm", class: "w-full")}
                aria-label="Matcher field"
              >
                <option
                  :for={field <- Predicate.field_options()}
                  value={field}
                  selected={field == row["field"]}
                >
                  {field}
                </option>
              </select>
              <select
                name={"silence[rows][#{index}][operator]"}
                class={ui_field_class(size: "sm", class: "w-full")}
                aria-label="Matcher operator"
              >
                <option
                  :for={operator <- Predicate.operators()}
                  value={operator}
                  selected={operator == row["operator"]}
                >
                  {operator}
                </option>
              </select>
              <input
                type="text"
                name={"silence[rows][#{index}][value]"}
                value={row["value"]}
                class={ui_field_class(size: "sm", class: "w-full")}
                aria-label="Matcher value"
              />
              <.ui_button
                type="button"
                size="xs"
                variant="ghost"
                phx-click="remove_predicate_row"
                phx-value-index={index}
                aria-label="Remove matcher row"
              >
                <.icon name="hero-trash" class="size-3.5" />
              </.ui_button>
            </div>
          </div>

          <.ui_button
            type="button"
            size="xs"
            variant="ghost"
            class="mt-2"
            phx-click="add_predicate_row"
          >
            <.icon name="hero-plus" class="size-3.5" /> Add matcher
          </.ui_button>

          <div :if={@form[:preview]} class={ui_alert_class(variant: "info", class: "mt-3")}>
            <div>
              <div class="font-medium">Blast radius</div>
              <p>
                These matchers match {@form.preview.count} of the {@form.preview.considered} most recent active alerts.
              </p>
              <ul class="mt-1 list-disc space-y-1 pl-5 text-xs">
                <li :for={alert <- @form.preview.sample} title={alert.stored_title}>
                  {alert.title}
                </li>
              </ul>
            </div>
          </div>
        </div>

        <.ui_button type="submit" size="sm" variant="primary">Save silence</.ui_button>
      </form>
    </.ui_panel>
    """
  end
end
