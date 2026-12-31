defmodule ServiceRadarWebNG.Auth.Passkeys.Ceremonies do
  @moduledoc """
  Issue single-use challenges and commit verified credentials or assertions.
  Denials consume the current challenge. Storage failures roll back all writes.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.Passkey
  alias ServiceRadar.Identity.Passkeys, as: Store
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.Users
  alias ServiceRadarWebNG.Auth.Passkeys
  alias ServiceRadarWebNG.Auth.Passkeys.Management
  alias ServiceRadarWebNG.Auth.Passkeys.WebAuthn

  require Ash.Query

  @actor SystemActor.system(:passkeys)

  def registration_options(scope, browser, origin, verified, value) do
    with {:ok, scope} <- Management.owner(scope),
         {:ok, label} <- Management.label(value),
         true <- scope.user.id == verified.id do
      Store.locked(scope.user.id, fn user ->
        with true <- user.hashed_password == verified.hashed_password,
             {:ok, rp} <- Passkeys.authorize(user, origin),
             {:ok, keys} <- excluded_keys(user.id, rp.rp_id),
             {:ok, public, expected} <- WebAuthn.registration_options(rp, user, keys),
             {:ok, _} <- Store.start(browser, :registration, expected, %{user_id: user.id, label: label}) do
          public
        else
          false -> {:refused, :denied}
          {:error, reason} -> {:refused, reason}
        end
      end)
    else
      false -> {:error, :denied}
      {:error, _} = error -> error
    end
  end

  defp excluded_keys(user_id, rp_id) do
    Passkey
    |> Ash.Query.filter(user_id == ^user_id and rp_id == ^rp_id)
    |> Ash.Query.select([:credential_id])
    |> Ash.read(actor: @actor)
    |> case do
      {:ok, keys} -> {:ok, Enum.map(keys, & &1.credential_id)}
      {:error, _} -> {:error, :unavailable}
    end
  end

  def registration_finish(scope, browser, origin, credential) do
    with {:ok, scope} <- Management.owner(scope) do
      Store.locked(scope.user.id, fn user ->
        with {:ok, challenge} <- Store.consume(browser, :registration),
             true <- challenge.user_id == user.id,
             {:ok, rp} <- Passkeys.authorize(user, origin),
             {:ok, fields} <- WebAuthn.registration(rp, challenge, credential),
             {:ok, nil} <- lookup(fields.credential_id) do
          register(user, fields, challenge.label)
        else
          {:error, reason} -> {:refused, reason}
          _ -> {:refused, :denied}
        end
      end)
    end
  end

  defp register(user, fields, label) do
    attributes = Map.merge(fields, %{label: label, user_id: user.id})

    case Ash.create(Passkey, attributes, action: :register, actor: @actor) do
      {:ok, key} -> Management.summary(key)
      {:error, _} = error -> error
    end
  end

  def options(browser, origin) do
    with {:ok, rp} <- Passkeys.authorize_origin(origin),
         {:ok, public, expected} <- WebAuthn.authentication_options(rp),
         {:ok, _} <- Store.start(browser, :authentication, expected) do
      {:ok, public}
    end
  end

  def finish(browser, origin, credential) do
    with {:ok, challenge} <- Store.consume(browser, :authentication),
         {:ok, assertion} <- WebAuthn.assertion(credential),
         {:ok, %Passkey{} = key} <- lookup(assertion.raw_id) do
      Store.locked(key.user_id, fn user ->
        verify(user, key, assertion, challenge, origin)
      end)
    else
      {:ok, nil} -> {:error, :denied}
      {:error, _} = error -> error
    end
  end

  @doc "Recheck once the tokens exist, then record the accepted sign-in."
  def confirm(%User{id: id, hashed_password: hash}, origin) do
    case Store.locked(id, &confirm_locked(&1, hash, origin)) do
      {:ok, :ok} -> :ok
      {:error, :missing} -> {:error, :denied}
      {:error, {:account_locked, _}} = locked -> locked
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, _} -> {:error, :denied}
    end
  end

  defp confirm_locked(%User{hashed_password: hash} = current, hash, origin) do
    with {:ok, _rp} <- Passkeys.authorize(current, origin),
         {:ok, logged_in} <- Users.record_login(current, :passkey, actor: @actor),
         {:ok, _authenticated} <- User.record_authentication(logged_in, actor: @actor) do
      :ok
    else
      {:error, {:account_locked, _} = reason} -> {:refused, reason}
      {:error, :denied} -> {:error, :denied}
      {:error, _} -> {:error, :unavailable}
    end
  end

  defp confirm_locked(_changed, _hash, _origin), do: {:error, :denied}

  # Lock and reload the exact credential after locking the account. It
  # may have been deleted or its signature counter advanced in the meantime.
  defp verify(user, key, assertion, challenge, origin) do
    with {:ok, rp} <- Passkeys.authorize(user, origin),
         {:ok, %Passkey{} = current} <- lock_credential(key),
         {:ok, attrs} <- WebAuthn.verify(rp, challenge, current, assertion),
         {:ok, _rp} <- Passkeys.authorize(user, origin) do
      record_verification(user, current, attrs)
    else
      {:ok, nil} -> {:refused, :denied}
      {:error, reason} -> {:refused, reason}
    end
  end

  defp record_verification(user, current, attrs) do
    with {:ok, _} <- Ash.update(current, attrs, action: :verified, actor: @actor) do
      user
    end
  end

  defp lookup(id) do
    Passkey
    |> Ash.Query.filter(credential_id == ^id)
    |> Ash.read_one(actor: @actor)
  end

  defp lock_credential(key) do
    Passkey
    |> Ash.Query.filter(id == ^key.id and user_id == ^key.user_id)
    |> Ash.Query.lock("FOR UPDATE")
    |> Ash.read_one(actor: @actor)
  end
end
