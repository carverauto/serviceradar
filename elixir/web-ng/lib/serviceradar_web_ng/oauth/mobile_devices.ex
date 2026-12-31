defmodule ServiceRadarWebNG.OAuth.MobileDevices do
  @moduledoc """
  Mobile sign-ins shared by Settings and the JSON API.

  Everything is authorized as the signed-in user by the policies of
  `McpOAuthGrant`. Callers get plain maps, so no token and no identity provider
  data reaches a page or API response.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.McpOAuthRefreshToken
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.OAuth.Client
  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNG.OAuth.SessionLimits

  require Ash.Query

  @actor SystemActor.system(:oauth_token)
  @client_id "serviceradar-mobile"
  @page_size 25

  @type device :: %{
          id: Ash.UUID.t(),
          name: String.t() | nil,
          user_email: String.t() | nil,
          auth_method: :password | :passkey | :oidc,
          signed_in_at: DateTime.t(),
          last_used_at: DateTime.t() | nil,
          status: :active | :expired | :revoked
        }

  @doc """
  One page of sign-ins, those not revoked first, then the newest.

  `:mine` lists the user's own. `:all` lists every user's and needs
  `settings.auth.manage`.
  """
  @spec list(Scope.t(), :mine | :all, pos_integer()) ::
          {:ok, %{devices: [device()], more?: boolean()}} | {:error, term()}
  def list(%Scope{} = scope, view, page) do
    with {:ok, client} <- Client.fetch(@client_id),
         {:ok, client} <- SessionLimits.put_current(client),
         {:ok, %{results: grants, more?: more?}} <- read_page(scope, view, page),
         {:ok, tokens} <- usable_tokens(grants) do
      now = DateTime.utc_now()
      {:ok, %{devices: Enum.map(grants, &device(&1, view, status(&1, client, tokens[&1.id], now))), more?: more?}}
    end
  end

  @doc """
  Ends a sign-in, if the user may.

  Ending another user's sign-in needs `settings.auth.manage`. A sign-in the
  user may not end is reported as missing. `route` names the caller in the
  OAuth audit record.
  """
  @spec revoke(Scope.t(), String.t(), String.t()) :: :ok | {:error, :not_found | :temporarily_unavailable}
  def revoke(%Scope{} = scope, id, route) when is_binary(route) do
    with {:ok, %McpOAuthGrant{client_id: @client_id} = grant} <-
           McpOAuthGrant.get_by_id(id, actor: @actor, not_found_error?: false),
         true <- Ash.can?({grant, :revoke}, scope),
         true <- grant.user_id == scope.user.id or Catalog.holds?(scope.permissions, "settings.auth.manage") do
      Server.revoke_grant(grant, actor_id: scope.user.id, user_id: grant.user_id, route: route)
    else
      {:error, _reason} -> {:error, :temporarily_unavailable}
      _missing_or_not_allowed -> {:error, :not_found}
    end
  end

  defp read_page(scope, view, page) do
    view
    |> query(scope)
    |> Ash.Query.sort(revoked_at: :desc_nils_first, inserted_at: :desc)
    |> Ash.read(scope: scope, page: [limit: @page_size, offset: (page - 1) * @page_size])
  end

  defp query(:mine, scope) do
    McpOAuthGrant
    |> Ash.Query.for_read(:by_user, %{user_id: scope.user.id}, scope: scope)
    |> Ash.Query.filter(client_id == ^@client_id)
  end

  defp query(:all, scope) do
    McpOAuthGrant
    |> Ash.Query.for_read(:mobile_devices, %{}, scope: scope)
    |> Ash.Query.load(user: Ash.Query.select(User, [:email]))
  end

  # A grant has at most one usable refresh token.
  defp usable_tokens(grants) do
    ids = Enum.map(grants, & &1.id)

    McpOAuthRefreshToken
    |> Ash.Query.filter(grant_id in ^ids and is_nil(revoked_at))
    |> Ash.Query.select([:grant_id, :inserted_at, :expires_at])
    |> Ash.read(actor: @actor)
    |> case do
      {:ok, tokens} -> {:ok, Map.new(tokens, &{&1.grant_id, &1})}
      {:error, _} = error -> error
    end
  end

  # Active means the next refresh will be accepted.
  defp status(%McpOAuthGrant{revoked_at: %DateTime{}}, _client, _token, _now), do: :revoked
  defp status(_grant, _client, nil, _now), do: :expired

  defp status(grant, client, token, now) do
    if DateTime.after?(SessionLimits.token_expires_at(client, grant, token), now), do: :active, else: :expired
  end

  defp device(grant, view, status) do
    %{
      id: grant.id,
      name: grant.device_name,
      user_email: user_email(grant, view),
      auth_method: grant.auth_method,
      signed_in_at: grant.inserted_at,
      last_used_at: grant.last_used_at,
      status: status
    }
  end

  defp user_email(%McpOAuthGrant{user: %User{email: email}}, :all), do: to_string(email)
  defp user_email(_grant, _view), do: nil
end
