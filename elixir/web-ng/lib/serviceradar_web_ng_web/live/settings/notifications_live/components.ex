defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.Components do
  @moduledoc """
  The rendered surface of `/settings/notifications`.

  Function components only - the LiveView owns state and events, these own
  markup. Everything is built from the project-owned `sr-*` Tailwind tokens and
  `ServiceRadarWebNGWeb.UIComponents`; daisyUI has been removed from the asset
  pipeline, so a `btn`, `card`, `badge`, `modal`, or `menu` class here would
  render unstyled.

  Two rules hold throughout and are worth stating because breaking either is
  silent:

  * **Nothing operator- or provider-supplied is rendered through `raw/1`.** Alert
    titles, provider error strings, and rendered notification bodies are
    untrusted; they are interpolated as text and escaped by the template.
  * **Colour is never the only signal.** Every health, state, and silence badge
    carries a text label, so the state survives a screen reader and a monochrome
    display.
  """

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.ChannelEditor
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Channels
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Deliveries
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Policies
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Providers
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Routes
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Shared
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Silences

  defdelegate state_badge(assigns), to: Shared
  defdelegate empty_state(assigns), to: Shared
  defdelegate loading_skeleton(assigns), to: Shared
  defdelegate confirmation_dialog(assigns), to: Shared

  attr :streams, :any, required: true
  attr :can_manage, :boolean, default: false
  attr :can_test, :boolean, default: false
  attr :channel_form, :map, default: nil
  attr :providers, :list, default: []
  attr :channel_index, :map, default: %{}
  attr :test_result, :map, default: nil
  attr :loading, :boolean, default: false
  attr :timezone, :string, default: "Etc/UTC"

  def channels_tab(assigns), do: Channels.channels_tab(assigns)

  defdelegate channel_editor(assigns), to: ChannelEditor
  defdelegate failover_fields(assigns), to: ChannelEditor
  defdelegate channel_failover_badge(assigns), to: ChannelEditor
  defdelegate channel_failover_advisory(assigns), to: ChannelEditor

  attr :streams, :any, required: true
  attr :can_manage, :boolean, default: false
  attr :route_form, :map, default: nil
  attr :policy_form, :map, default: nil
  attr :policies, :list, default: []
  attr :schedules, :list, default: []
  attr :channel_index, :map, default: %{}
  attr :policy_warnings, :map, default: %{}
  attr :preview, :map, default: nil
  attr :loading, :boolean, default: false

  def routes_tab(assigns), do: Routes.routes_tab(assigns)

  defdelegate route_editor(assigns), to: Routes
  defdelegate routing_preview(assigns), to: Routes
  defdelegate policies_panel(assigns), to: Policies
  defdelegate edge_route_warning(assigns), to: Policies
  defdelegate policy_editor(assigns), to: Policies

  attr :streams, :any, required: true
  attr :can_manage, :boolean, default: false
  attr :silence_form, :map, default: nil
  attr :suppression, :map, default: nil
  attr :silence_counts, :map, default: %{}
  attr :loading, :boolean, default: false
  attr :timezone, :string, default: "Etc/UTC"

  def silences_tab(assigns), do: Silences.silences_tab(assigns)

  defdelegate silence_editor(assigns), to: Silences

  attr :streams, :any, required: true
  attr :can_manage, :boolean, default: false
  attr :upload, :map, default: nil
  attr :versions, :map, default: nil
  attr :loading, :boolean, default: false
  attr :timezone, :string, default: "Etc/UTC"

  def providers_tab(assigns), do: Providers.providers_tab(assigns)

  defdelegate provider_upload_editor(assigns), to: Providers
  defdelegate provider_request_preview(assigns), to: Providers
  defdelegate provider_versions_panel(assigns), to: Providers

  attr :streams, :any, required: true
  attr :filters, :map, required: true
  attr :channel_index, :map, default: %{}
  attr :selected, :map, default: nil
  attr :limit, :integer, default: 100
  attr :loading, :boolean, default: false
  attr :timezone, :string, default: "Etc/UTC"

  def deliveries_tab(assigns), do: Deliveries.deliveries_tab(assigns)

  defdelegate delivery_detail(assigns), to: Deliveries
end
