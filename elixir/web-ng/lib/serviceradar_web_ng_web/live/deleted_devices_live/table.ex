defmodule ServiceRadarWebNGWeb.DeletedDevicesLive.Table do
  @moduledoc """
  The rows of the "Deleted, still seen" page: one per deleted device, with everything that finds
  it and the actions the user may take.
  """

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.DeletedDevicesLive.SightingComponents

  @restore_effect "Puts the device back in the inventory."
  @add_effect "Adds a separate device at the reported address. The deleted one stays deleted."
  @keep_effect "Hides the device here until something else finds it, or its hostname or MAC changes."

  attr :can_manage, :boolean, required: true
  attr :can_add, :boolean, required: true
  attr :kept, :boolean, required: true

  @doc "What each action the user may take does."
  def action_help(assigns) do
    assigns = assign(assigns, restore: @restore_effect, add: @add_effect, keep: @keep_effect)

    ~H"""
    <dl
      :if={@can_manage or @can_add}
      id="deleted-seen-actions-help"
      class="grid gap-x-3 gap-y-1 text-xs sm:grid-cols-[max-content_1fr]"
    >
      <%= if @can_manage do %>
        <dt class="font-medium">Restore</dt>
        <dd class="text-sr-muted">{@restore}</dd>
      <% end %>
      <%= if @can_add do %>
        <dt class="font-medium">Add as new device</dt>
        <dd class="text-sr-muted">{@add}</dd>
      <% end %>
      <%= if @can_manage and not @kept do %>
        <dt class="font-medium">Keep deleted</dt>
        <dd class="text-sr-muted">{@keep}</dd>
      <% end %>
    </dl>
    """
  end

  attr :entries, :list, required: true
  attr :can_manage, :boolean, required: true
  attr :can_add, :boolean, required: true
  attr :current_scope, :map, required: true
  attr :timezone, :string, required: true

  def device_table(assigns) do
    ~H"""
    <div class="sr-ui-table-shell overflow-x-auto">
      <table class={ui_table_class(size: "sm", zebra: true, class: "w-full")}>
        <thead>
          <tr>
            <th>Device</th>
            <th>Deleted</th>
            <th>Still seen by</th>
            <th>Last seen</th>
            <th :if={@can_manage or @can_add}>Actions</th>
          </tr>
        </thead>
        <tbody id="deleted-seen-rows">
          <tr
            :for={entry <- @entries}
            id={row_id(entry)}
            class="align-top"
            data-device-uid={entry.uid}
          >
            <td class="min-w-40">
              <.link
                navigate={~p"/devices/#{entry.uid}"}
                class="break-all text-sm text-sr-brand hover:underline"
              >
                {device_label(entry)}
              </.link>
              <div class="break-all font-mono text-[0.7rem] text-sr-muted">
                {entry.address || "—"}
              </div>
            </td>
            <td class="min-w-32">
              <div class="break-all">{entry.deleted_by || "Unknown"}</div>
              <.user_time
                id={"#{row_id(entry)}-deleted-at"}
                value={entry.deleted_at}
                timezone={@timezone}
                style={:compact}
                class="text-xs text-sr-muted"
              />
            </td>
            <td class="min-w-56">
              <ul class="space-y-2">
                <li :for={sighting <- entry.sightings} id={"deleted-seen-sighting-#{sighting.id}"}>
                  <div class="flex flex-wrap items-center gap-x-1.5">
                    <.observer
                      kind={sighting.kind}
                      observer={sighting.observer}
                      current_scope={@current_scope}
                    />
                    <span
                      :if={sighting.address && sighting.address != entry.address}
                      class="font-mono text-[0.7rem] text-sr-muted"
                    >
                      at {sighting.address}
                    </span>
                    <.ui_badge :if={sighting.acknowledged?} size="xs">Kept</.ui_badge>
                  </div>
                  <.reported_identity sighting={sighting} hostname={entry.hostname} mac={entry.mac} />
                </li>
              </ul>
            </td>
            <td class="whitespace-nowrap">
              <.user_time
                id={"#{row_id(entry)}-last-seen-at"}
                value={entry.last_seen_at}
                timezone={@timezone}
                style={:compact}
              />
            </td>
            <td :if={@can_manage or @can_add}>
              <.actions entry={entry} can_manage={@can_manage} can_add={@can_add} />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :entry, :map, required: true
  attr :can_manage, :boolean, required: true
  attr :can_add, :boolean, required: true

  defp actions(assigns) do
    assigns =
      assign(assigns,
        addresses: addresses(assigns.entry),
        restore: @restore_effect,
        add: @add_effect,
        keep: @keep_effect
      )

    ~H"""
    <div class="flex flex-wrap gap-1.5">
      <.ui_button
        :if={@can_manage}
        id={"#{row_id(@entry)}-restore"}
        phx-click="restore"
        phx-value-uid={@entry.uid}
        phx-disable-with="Restoring..."
        data-confirm={"Restore #{device_label(@entry)} to the inventory?"}
        title={@restore}
        size="xs"
        variant="outline"
      >
        Restore
      </.ui_button>
      <.ui_button
        :for={address <- if(@can_add, do: @addresses, else: [])}
        id={"#{row_id(@entry)}-add-#{dom_token(address)}"}
        phx-click="add_as_new"
        phx-value-uid={@entry.uid}
        phx-value-address={address}
        phx-value-reports={@entry.reports}
        phx-disable-with="Adding..."
        data-confirm={"Add a new device at #{address}? #{device_label(@entry)} stays deleted."}
        title={@add}
        size="xs"
        variant="outline"
      >
        Add as new device{if length(@addresses) > 1, do: " at #{address}"}
      </.ui_button>
      <.ui_button
        :if={@can_manage and Enum.any?(@entry.sightings, &(not &1.acknowledged?))}
        id={"#{row_id(@entry)}-keep"}
        phx-click="keep"
        phx-value-uid={@entry.uid}
        phx-value-reports={@entry.reports}
        phx-disable-with="Saving..."
        title={@keep}
        size="xs"
        variant="ghost"
      >
        Keep deleted
      </.ui_button>
    </div>
    """
  end

  @doc "The name a row and its messages use for the device."
  @spec device_label(map()) :: String.t()
  def device_label(entry) do
    Enum.find([entry.name, entry.hostname, entry.address], entry.uid, &(is_binary(&1) and &1 != ""))
  end

  defp addresses(entry) do
    for %{address: address} <- entry.sightings, is_binary(address), uniq: true, do: address
  end

  defp row_id(entry), do: "deleted-seen-#{dom_token(entry.uid)}"

  # A uid or an address can hold characters that a selector would have to escape.
  defp dom_token(value), do: Base.url_encode64(value, padding: false)
end
