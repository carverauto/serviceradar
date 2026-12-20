defmodule ServiceRadarWebNGWeb.Components.OAuthClientComponents do
  @moduledoc """
  Shared presentation for OAuth client credentials.
  """

  use ServiceRadarWebNGWeb, :html

  attr :client, :map, required: true
  attr :size, :string, default: "sm", values: ~w(xs sm md)

  def oauth_client_status_badge(assigns) do
    {label, variant} = status(assigns.client)
    assigns = assign(assigns, label: label, variant: variant)

    ~H"""
    <.ui_badge size={@size} variant={@variant}>{@label}</.ui_badge>
    """
  end

  defp status(%{revoked_at: revoked_at}) when not is_nil(revoked_at), do: {"Revoked", "error"}
  defp status(%{enabled: false}), do: {"Disabled", "ghost"}

  defp status(%{expires_at: %DateTime{} = expires_at}) do
    if DateTime.before?(expires_at, DateTime.utc_now()),
      do: {"Expired", "warning"},
      else: {"Active", "success"}
  end

  defp status(_client), do: {"Active", "success"}
end
