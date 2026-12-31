defmodule ServiceRadarWebNG.Auth.Passkeys do
  @moduledoc """
  Local passkey policy shared by browser sessions and OAuth grants.
  Emergency access affects only passwords. WebAuthn uses the configured
  HTTPS origin, including its port, never a host from an inbound request.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.AuthSettings
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadar.Security.Lockouts
  alias ServiceRadarWebNG.Auth.LocalPolicy
  alias ServiceRadarWebNG.Auth.Passkeys.WebAuthn

  @actor SystemActor.system(:passkeys)
  @app :serviceradar_web_ng

  @doc "Read persisted auth settings so passkey authorization never trusts a stale cache."
  def settings, do: read_settings(AuthSettings)

  @doc "Hold the policy stable until the authorization or grant transaction commits."
  def locked_settings, do: read_settings(Ash.Query.lock(AuthSettings, "FOR SHARE"))

  defp read_settings(query) do
    query = Ash.Query.select(query, [:mode, :is_enabled, :passkeys_enabled])

    case Ash.read_one(query, actor: @actor) do
      {:ok, nil} -> {:error, :not_configured}
      {:ok, settings} -> {:ok, settings}
      {:error, _reason} -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _kind, _reason -> {:error, :unavailable}
  end

  def availability do
    with {:ok, %{passkeys_enabled: true}} <- settings(),
         {:ok, %{origins: [origin]}} <- relying_party() do
      {:ok, origin}
    else
      _ -> :disabled
    end
  end

  def relying_party do
    endpoint = Application.get_env(@app, ServiceRadarWebNGWeb.Endpoint, [])
    WebAuthn.relying_party(Keyword.get(endpoint, :url, []))
  end

  def decide(user), do: decide(user, settings())

  def decide(%{status: :active, hashed_password: hash} = user, {:ok, %{passkeys_enabled: true} = settings})
      when is_binary(hash) and hash != "" do
    if LocalPolicy.allowed?(user, settings) and not User.idp_managed_identity?(user) and
         match?({:ok, _}, relying_party()) do
      :allow
    else
      :deny
    end
  end

  def decide(_user, {:error, :not_configured}), do: :deny
  def decide(_user, {:error, _reason}), do: :undecided
  def decide(_user, _settings), do: :deny

  @doc "Check persisted policy for the ceremony itself, independent of cache refresh timing."
  def authorize(user, origin) do
    with {:ok, %{origins: [^origin]} = rp} <- relying_party(),
         :allow <- decide(user, settings()),
         :ok <- unlocked(user) do
      {:ok, rp}
    else
      :deny -> {:error, :denied}
      :undecided -> {:error, :unavailable}
      {:ok, _rp} -> {:error, :denied}
      {:error, :invalid_origin} -> {:error, :denied}
      {:error, {:account_locked, _}} = locked -> locked
      {:error, _} -> {:error, :unavailable}
    end
  end

  def authorize_origin(origin) do
    with {:ok, %{origins: [^origin]} = rp} <- relying_party(),
         {:ok, %{passkeys_enabled: true}} <- settings() do
      {:ok, rp}
    else
      {:error, :unavailable} -> {:error, :unavailable}
      _ -> {:error, :denied}
    end
  end

  defp unlocked(user) do
    key = Lockouts.account_key(to_string(user.email))

    case AuthLockout.get_active_for(key, actor: @actor, not_found_error?: false) do
      {:ok, nil} -> :ok
      {:ok, %AuthLockout{}} -> {:error, {:account_locked, user.id}}
      {:error, _} -> {:error, :unavailable}
    end
  end
end
