defmodule ServiceRadarWebNGWeb.DeviceLive.DeletionSightingsComponents do
  @moduledoc """
  What has found a deleted device since an operator deleted it, on the device's own page. Shows
  every sighting, with who kept the device deleted and when.
  """

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.DeletedDevicesLive.SightingComponents

  alias ServiceRadarWebNG.Devices.DeletedStillSeen
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceStateData

  @doc "The device's sightings, `:error`, or nil for a device that is not deleted or was not seen."
  @spec load(map(), String.t(), map() | nil) :: DeletedStillSeen.entry() | :error | nil
  def load(scope, uid, device_row) do
    with true <- DeviceStateData.deleted?(device_row),
         {:ok, scope} <- RBAC.authorize_current(scope, ["devices.view"]) do
      case DeletedStillSeen.entry(scope, uid) do
        {:ok, entry} -> entry
        {:error, :forbidden} -> nil
        {:error, _reason} -> :error
      end
    else
      _not_shown -> nil
    end
  end

  attr :sightings, :any, required: true
  attr :current_scope, :map, required: true
  attr :timezone, :string, required: true

  def section(%{sightings: nil} = assigns), do: ~H""

  def section(assigns) do
    ~H"""
    <div id="deletion-sightings" class="rounded-xl border border-sr-line bg-sr-surface">
      <div class="px-4 py-3 border-b border-sr-line flex items-center gap-2">
        <.icon name="hero-eye" class="size-4 text-secondary" />
        <h2 class="text-sm font-semibold">Seen since it was deleted</h2>
      </div>
      <p :if={@sightings == :error} role="alert" class="px-4 py-3 text-sm text-error">
        The sightings could not be loaded.
      </p>
      <div :if={is_map(@sightings)} class="overflow-x-auto">
        <table class={ui_table_class(size: "sm", class: "w-full")}>
          <thead>
            <tr>
              <th>Seen by</th>
              <th>Address</th>
              <th>First seen</th>
              <th>Last seen</th>
              <th>Times seen</th>
              <th>Kept deleted</th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={sighting <- @sightings.sightings}
              id={"deletion-sighting-#{sighting.id}"}
              class="align-top"
            >
              <td class="min-w-48">
                <.observer
                  kind={sighting.kind}
                  observer={sighting.observer}
                  current_scope={@current_scope}
                />
                <.reported_identity
                  sighting={sighting}
                  hostname={@sightings.hostname}
                  mac={@sightings.mac}
                />
              </td>
              <td class="font-mono text-xs">{sighting.address || "—"}</td>
              <td class="whitespace-nowrap">
                <.user_time
                  id={"deletion-sighting-#{sighting.id}-first-seen"}
                  value={sighting.first_seen_at}
                  timezone={@timezone}
                  style={:compact}
                />
              </td>
              <td class="whitespace-nowrap">
                <.user_time
                  id={"deletion-sighting-#{sighting.id}-last-seen"}
                  value={sighting.last_seen_at}
                  timezone={@timezone}
                  style={:compact}
                />
              </td>
              <td>{sighting.seen_count}</td>
              <td class="min-w-32">
                <span :if={is_nil(sighting.acknowledged_at)} class="text-sr-muted">No</span>
                <div :if={sighting.acknowledged_at}>
                  <div class="break-all">{sighting.acknowledged_by}</div>
                  <.user_time
                    id={"deletion-sighting-#{sighting.id}-kept-at"}
                    value={sighting.acknowledged_at}
                    timezone={@timezone}
                    style={:compact}
                    class="text-xs text-sr-muted"
                  />
                  <div :if={not sighting.acknowledged?} class="text-xs text-warning">
                    Hostname or MAC changed since
                  </div>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end
end
