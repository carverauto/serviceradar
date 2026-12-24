defmodule ServiceRadarWebNGWeb.OAuthConsentLive do
  @moduledoc """
  Consent page for the first-party authorization-code clients.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNG.OAuth.Audit
  alias ServiceRadarWebNG.OAuth.Client
  alias ServiceRadarWebNG.OAuth.Grants
  alias ServiceRadarWebNG.OAuth.IdP
  alias ServiceRadarWebNG.OAuth.RedirectURI
  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.FeatureFlags

  @impl true
  def mount(_params, session, socket) do
    request = session["mcp_oauth_request"]
    client = client(request)
    user = socket.assigns[:current_scope] && socket.assigns.current_scope.user

    cond do
      not available?(client) ->
        {:ok, redirect(socket, to: ~p"/")}

      is_nil(user) ->
        {:ok, redirect(socket, to: ~p"/users/log-in?return_to=/oauth/consent")}

      client && not permitted?(socket.assigns.current_scope, client) ->
        {:ok,
         socket
         |> put_flash(:error, "You don't have permission to authorize this client.")
         |> redirect(to: ~p"/dashboard")}

      true ->
        socket
        |> assign(:page_title, title(client))
        |> assign(:client, client)
        |> assign(:request, client && request)
        |> assign(:idp, IdP.from_session(session, socket.assigns.current_scope))
        |> maybe_skip_consent(user)
    end
  end

  @impl true
  def handle_event("approve", _params, socket) do
    %{request: request, idp: idp, current_scope: %{user: user}} = socket.assigns

    with true <- is_map(request),
         {:ok, _grant, url} <- Server.complete_authorization(user, request, idp) do
      {:noreply, redirect_to_client(socket, url)}
    else
      {:error, :local_login_denied} ->
        message = "This account must sign in via your organization's SSO. Sign out, then sign in again with SSO."
        {:noreply, put_flash(socket, :error, message)}

      {:error, :session_ended} ->
        {:noreply, put_flash(socket, :error, "Your sign-in has ended. Sign in again.")}

      {:error, :revocation_unavailable} ->
        {:noreply, put_flash(socket, :error, "Your sign-in cannot be checked right now. Try again shortly.")}

      _ ->
        {:noreply, put_flash(socket, :error, "Unable to complete authorization.")}
    end
  end

  def handle_event("deny", _params, socket) do
    %{request: request, current_scope: %{user: user}} = socket.assigns

    Audit.authorize_denied(
      actor_id: user && user.id,
      client_id: request && request["client_id"],
      route: "/oauth/consent"
    )

    if is_map(request) do
      {:noreply, redirect_to_client(socket, deny_redirect(request))}
    else
      {:noreply, redirect(socket, to: ~p"/")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-md p-6 space-y-6">
        <.introduction client={@client} current_scope={@current_scope} />

        <%= if @request do %>
          <div class="sr-ui-card bg-sr-subtle shadow">
            <div class="sr-ui-card-body space-y-3">
              <.fact :if={@request["device_name"]} label="Device" value={@request["device_name"]} />
              <.fact label="Client" value={@request["client_id"]} />
              <.fact label="Scopes" value={@request["scope"]} />
            </div>
          </div>

          <div class="flex gap-3">
            <.ui_button type="button" phx-click="deny" size="sm" variant="ghost" class="flex-1">
              Deny
            </.ui_button>
            <.ui_button type="button" phx-click="approve" size="sm" variant="primary" class="flex-1">
              Approve
            </.ui_button>
          </div>
        <% else %>
          <p class="text-sm text-sr-muted">
            No pending authorization request. Start again from the app or MCP client.
          </p>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  attr :client, :any, required: true
  attr :current_scope, :any, required: true

  defp introduction(%{client: %Client{id: "serviceradar-mobile"}} = assigns) do
    ~H"""
    <header class="text-center space-y-2">
      <h1 class="text-2xl font-semibold">Sign in to the ServiceRadar app</h1>
      <p class="text-sm text-sr-muted">
        The app on this device will use ServiceRadar as <span class="font-medium text-sr-ink">{@current_scope.user.email}</span>.
        Approve only if you just started signing in from the app yourself.
      </p>
    </header>
    """
  end

  defp introduction(assigns) do
    ~H"""
    <header class="text-center space-y-2">
      <h1 class="text-2xl font-semibold">Authorize MCP access</h1>
      <p class="text-sm text-sr-muted">
        An MCP client wants to query ServiceRadar as you. This uses your
        existing sign-in (including SSO) and does not share your password.
      </p>
    </header>
    """
  end

  attr :label, :string, required: true
  attr :value, :string, required: true

  defp fact(assigns) do
    ~H"""
    <div>
      <div class="text-sm font-medium text-sr-ink">{@label}</div>
      <div class="font-mono text-sm break-words">{@value}</div>
    </div>
    """
  end

  defp client(%{"client_id" => id}) do
    case Client.fetch(id) do
      {:ok, client} -> client
      :error -> nil
    end
  end

  defp client(_request), do: nil

  # Without a request the page only explains how to start, for MCP users.
  defp available?(nil), do: FeatureFlags.mcp_enabled?()
  defp available?(%Client{} = client), do: Client.enabled?(client)

  defp permitted?(_scope, %Client{permission: nil}), do: true
  defp permitted?(scope, %Client{permission: permission}), do: RBAC.can?(scope, permission)

  defp title(%Client{id: "serviceradar-mobile"}), do: "Sign in to the app"
  defp title(_client), do: "Authorize MCP"

  defp maybe_skip_consent(socket, user) do
    %{client: client, request: request, idp: idp} = socket.assigns

    with true <- connected?(socket),
         true <- Grants.may_skip_consent?(user, client, request),
         {:ok, _grant, url} <- Server.complete_authorization(user, request, idp, consent: :remembered) do
      {:ok, redirect_to_client(socket, url)}
    else
      _ -> {:ok, socket}
    end
  end

  # LiveView refuses an unknown URL scheme unless it is given as a tuple. The
  # URI was checked against the client's registered redirect before it got here.
  defp redirect_to_client(socket, url) do
    [scheme, rest] = String.split(url, ":", parts: 2)
    redirect(socket, external: {scheme, rest})
  end

  defp deny_redirect(request) do
    RedirectURI.append_query(request["redirect_uri"], %{
      "error" => "access_denied",
      "error_description" => "The user denied the request",
      "state" => request["state"]
    })
  end
end
