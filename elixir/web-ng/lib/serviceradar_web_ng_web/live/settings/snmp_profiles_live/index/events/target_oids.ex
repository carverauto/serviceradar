defmodule ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.Events.TargetOids do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.OidRows

  def handle_event("add_oid", _params, socket), do: {:noreply, update(socket, :target_oids, &(&1 ++ [OidRows.new()]))}

  def handle_event("remove_oid", %{"key" => key}, socket),
    do: {:noreply, update(socket, :target_oids, &OidRows.remove(&1, key))}
end
