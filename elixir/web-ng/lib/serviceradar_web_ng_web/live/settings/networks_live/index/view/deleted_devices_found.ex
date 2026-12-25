defmodule ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View.DeletedDevicesFound do
  @moduledoc """
  How many deleted devices a sweep job still finds, with a link to them.
  """
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNG.Devices.DeletedStillSeen

  @doc "The number for one sweep group, `:unavailable`, or nil when the user may not view devices."
  @spec load(map(), String.t()) :: non_neg_integer() | :unavailable | nil
  def load(scope, group_id) do
    case DeletedStillSeen.count(scope, %{observer_kind: "sweep", observer_ref: group_id}) do
      {:ok, count} -> count
      {:error, :forbidden} -> nil
      {:error, _reason} -> :unavailable
    end
  end

  attr :group_id, :string, required: true
  attr :found, :any, required: true

  def field(assigns) do
    ~H"""
    <div :if={not is_nil(@found)} id="sweep-group-deleted-devices">
      <div class="text-xs text-sr-muted uppercase">Deleted devices still found</div>
      <div class="mt-1">
        <.link
          :if={is_integer(@found) and @found > 0}
          navigate={~p"/devices/deleted-seen?#{[observer_kind: "sweep", observer_ref: @group_id]}"}
          class="text-sr-brand hover:underline"
          aria-label={"Show the #{@found} deleted devices this job still finds"}
        >
          {@found}
        </.link>
        <span :if={@found == 0}>0</span>
        <span :if={@found == :unavailable} class="text-sr-muted">Could not be counted</span>
      </div>
    </div>
    """
  end
end
