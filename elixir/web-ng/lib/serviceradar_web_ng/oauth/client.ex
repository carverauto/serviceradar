defmodule ServiceRadarWebNG.OAuth.Client do
  @moduledoc """
  The first-party public clients of the authorization-code + PKCE server.

  Clients are code, not data: there are two, and a client added at runtime
  would be dynamic registration.

    * `serviceradar-mcp` -- desktop MCP clients using a registered redirect. One grant
      per user, consent remembered, gated on the MCP feature flag and permission.
    * `serviceradar-mobile` -- the iOS and Android apps. One grant per app
      installation and consent on every authorization: another app can claim the
      private-use redirect scheme, so a signed-in browser must never hand out a
      code without the user seeing the request.
  """

  alias ServiceRadar.Identity.Constants
  alias ServiceRadarWebNG.OAuth.RedirectURI

  @day 24 * 60 * 60

  @enforce_keys [:id, :scopes, :required_scope]
  defstruct [
    :id,
    :scopes,
    :required_scope,
    # RBAC permission the user needs, or nil when any active user may sign in.
    :permission,
    # :loopback, or {:exact, uri}
    redirect: :loopback,
    remember_consent?: false,
    # Accepts scopes separated by commas, or sent as a list, besides RFC 6749's spaces.
    lenient_scope_syntax?: false,
    per_installation?: false,
    # How long the immediately preceding refresh token is accepted again.
    refresh_retry_seconds: 0,
    idle_seconds: nil,
    absolute_seconds: nil,
    # Absolute limit when the IdP issued no refresh token to re-check. nil means
    # such a sign-in gets no refresh token at all.
    unverifiable_sso_seconds: nil,
    # How a sign-in from a session a gateway proxy established is stored. :oidc
    # makes it an SSO sign-in the provider cannot re-check. :gateway has the limits
    # of a password sign-in, and never the rule on who may sign in with one.
    gateway_auth_method: :gateway,
    # Administrators set the three limits above in the authentication settings.
    # The values here apply only while no settings have been saved.
    admin_limits?: false
  ]

  @type t :: %__MODULE__{}

  @spec fetch(term()) :: {:ok, t()} | :error
  def fetch("serviceradar-mcp") do
    {:ok,
     %__MODULE__{
       id: "serviceradar-mcp",
       scopes: ~w(mcp read),
       required_scope: "mcp",
       permission: Constants.mcp_manage_permission(),
       remember_consent?: true,
       lenient_scope_syntax?: true,
       idle_seconds: Application.get_env(:serviceradar_web_ng, :mcp_refresh_ttl_seconds, 8 * 3600)
     }}
  end

  def fetch("serviceradar-mobile") do
    {:ok,
     %__MODULE__{
       id: "serviceradar-mobile",
       scopes: ~w(mobile),
       required_scope: "mobile",
       redirect: {:exact, "com.serviceradar.mobile:/oauth/callback"},
       per_installation?: true,
       refresh_retry_seconds: 60,
       idle_seconds: 30 * @day,
       absolute_seconds: 90 * @day,
       unverifiable_sso_seconds: @day,
       gateway_auth_method: :oidc,
       admin_limits?: true
     }}
  end

  def fetch(_id), do: :error

  @doc "Whether this deployment currently serves the client."
  @spec enabled?(t()) :: boolean()
  def enabled?(%__MODULE__{id: "serviceradar-mcp"}), do: mcp_enabled?()

  def enabled?(%__MODULE__{id: "serviceradar-mobile"}), do: true

  @doc "The deployment's MCP switch."
  @spec mcp_enabled?() :: boolean()
  def mcp_enabled?, do: ServiceRadar.Security.RuntimeFeatureSettingsRuntime.enabled?(:mcp_enabled)

  @spec redirect_allowed?(t(), term()) :: boolean()
  def redirect_allowed?(%__MODULE__{redirect: :loopback}, uri), do: RedirectURI.allowed?(uri)
  def redirect_allowed?(%__MODULE__{redirect: {:exact, expected}}, uri), do: uri == expected

  @doc "Grants the requested scopes, or all of the client's scopes when none are named."
  @spec normalize_scope(t(), term()) :: {:ok, String.t()} | {:error, :invalid_scope}
  def normalize_scope(%__MODULE__{scopes: scopes}, nil), do: {:ok, Enum.join(scopes, " ")}

  def normalize_scope(%__MODULE__{scopes: scopes} = client, requested) when is_binary(requested) do
    requested = split_scope(client, requested)

    cond do
      requested == [] -> {:ok, Enum.join(scopes, " ")}
      Enum.all?(requested, &(&1 in scopes)) -> {:ok, scopes |> Enum.filter(&(&1 in requested)) |> Enum.join(" ")}
      true -> {:error, :invalid_scope}
    end
  end

  def normalize_scope(%__MODULE__{lenient_scope_syntax?: true} = client, requested) when is_list(requested) do
    if Enum.all?(requested, &is_binary/1),
      do: normalize_scope(client, Enum.join(requested, " ")),
      else: {:error, :invalid_scope}
  end

  def normalize_scope(%__MODULE__{}, _requested), do: {:error, :invalid_scope}

  defp split_scope(%__MODULE__{lenient_scope_syntax?: true}, requested),
    do: String.split(requested, ~r/[\s,]+/, trim: true)

  defp split_scope(%__MODULE__{}, requested), do: String.split(requested, " ", trim: true)
end
