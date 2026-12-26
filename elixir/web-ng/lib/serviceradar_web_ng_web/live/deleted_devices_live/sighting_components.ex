defmodule ServiceRadarWebNGWeb.DeletedDevicesLive.SightingComponents do
  @moduledoc """
  How one report of a deleted device is shown, on the "Deleted, still seen" page and on the
  deleted device's own page.

  Observer names, hostnames and MACs come from the network and from users. They are rendered as
  text and always in full.
  """

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNG.RBAC

  @kind_labels %{
    sweep: "Sweep",
    mapper: "Discovery job",
    sync: "Integration",
    camera: "Camera plugin",
    agent: "Agent"
  }

  # The permission each observer's page asks for. An agent's page needs none beyond the session.
  @target_permissions %{
    sweep: "settings.networks.manage",
    mapper: "settings.networks.manage",
    sync: "settings.integrations.manage",
    plugin: "plugins.view"
  }

  @doc "The observer kinds, as the URL filter spells them, with their labels."
  @spec kind_label(atom()) :: String.t()
  def kind_label(kind), do: Map.fetch!(@kind_labels, kind)

  attr :kind, :atom, required: true
  attr :observer, :map, required: true
  attr :current_scope, :map, required: true

  def observer(assigns) do
    assigns = assign(assigns, :path, target_path(assigns.observer.target, assigns.current_scope))

    ~H"""
    <span class="text-sr-muted">{kind_label(@kind)}</span>
    <.link :if={@path} navigate={@path} class="break-all text-sr-brand hover:underline">{@observer.name}</.link>
    <span :if={is_nil(@path) and @observer.name} class="break-all">{@observer.name}</span>
    <span :if={is_nil(@observer.name)} class="text-sr-muted">(not identified)</span>
    """
  end

  attr :sighting, :map, required: true
  attr :hostname, :string, default: nil, doc: "the deleted device's own hostname"
  attr :mac, :string, default: nil, doc: "the deleted device's own MAC"

  @doc "The reported hostname and MAC, next to the device's own, when they differ."
  def reported_identity(assigns) do
    ~H"""
    <div :if={@sighting.other_hostname?} class="text-xs" data-reported="hostname">
      Hostname <span class="break-all font-medium">{@sighting.hostname}</span>
      <span :if={present?(@hostname)} class="text-sr-muted">
        was <span class="break-all">{@hostname}</span>
      </span>
    </div>
    <div :if={@sighting.other_mac?} class="text-xs" data-reported="mac">
      MAC <span class="break-all font-mono">{@sighting.mac}</span>
      <span :if={present?(@mac)} class="text-sr-muted">
        was <span class="break-all font-mono">{@mac}</span>
      </span>
    </div>
    """
  end

  defp target_path(nil, _scope), do: nil

  defp target_path({type, id}, scope) do
    permission = @target_permissions[type]
    if is_nil(permission) or RBAC.can?(scope, permission), do: page_path(type, id)
  end

  defp page_path(:sweep, id), do: ~p"/settings/networks/groups/#{id}"
  defp page_path(:mapper, id), do: ~p"/settings/networks/discovery/#{id}/edit"
  defp page_path(:sync, id), do: ~p"/settings/networks/integrations/#{id}"
  defp page_path(:plugin, id), do: ~p"/settings/agents/plugins/#{id}"
  defp page_path(:agent, uid), do: ~p"/agents/#{uid}"

  defp present?(value), do: is_binary(value) and value != ""
end
