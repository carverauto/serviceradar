defmodule ServiceRadarWebNG.Auth.Passkeys.Management do
  @moduledoc "Current owner and administrator operations. Return only credential summaries."

  alias ServiceRadar.Identity.AuthSettings
  alias ServiceRadar.Identity.Constants
  alias ServiceRadar.Identity.CurrentUserAuthority
  alias ServiceRadar.Identity.Passkey
  alias ServiceRadar.Identity.Passkeys, as: Store
  alias ServiceRadarWebNG.Auth.Passkeys

  @admin Constants.auth_manage_permission()
  @summary [:id, :label, :inserted_at, :last_used_at]

  def summary(key), do: Map.take(key, @summary)

  def list(scope) do
    with {:ok, scope} <- owner(scope),
         {:ok, keys} <- read_keys(scope) do
      {:ok, %{passkeys: Enum.map(keys, &summary/1), eligible: Passkeys.decide(scope.user) == :allow, origin: origin()}}
    end
  end

  def owner(scope), do: CurrentUserAuthority.refresh_scope(scope, [])

  defp read_keys(scope) do
    Passkey
    |> Ash.Query.select(@summary)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.read(scope: scope)
  end

  def label(value) when is_binary(value) do
    text = String.trim(value)

    if String.length(text) in 1..80 and not String.contains?(text, <<0>>),
      do: {:ok, text},
      else: {:error, :invalid_label}
  end

  def label(_other), do: {:error, :invalid_label}

  def rename(scope, id, value) do
    with {:ok, scope} <- owner(scope),
         {:ok, label} <- label(value),
         {:ok, key} <- owned(scope, id),
         {:ok, renamed} <- Ash.update(key, %{label: label}, action: :rename, scope: scope) do
      {:ok, %{passkey: summary(renamed)}}
    end
  end

  def remove(scope, id) do
    with {:ok, scope} <- owner(scope),
         {:ok, key} <- owned(scope, id) do
      Ash.destroy(key, scope: scope)
    end
  end

  defp owned(scope, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, %Passkey{} = key} <- Ash.get(Passkey, id, scope: scope) do
      {:ok, key}
    else
      _ -> {:error, :missing}
    end
  end

  def clear(scope, id) do
    with {:ok, scope} <- CurrentUserAuthority.refresh_scope(scope, @admin),
         {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, :ok} <- Store.locked(id, fn user -> Store.clear(user.id, scope: scope) end) do
      :ok
    else
      :error -> {:error, :missing}
      {:error, _reason} = error -> error
    end
  end

  def policy(scope) do
    with {:ok, scope} <- CurrentUserAuthority.refresh_scope(scope, @admin),
         {:ok, settings} <- Ash.read_one(AuthSettings, scope: scope) do
      {:ok, policy_summary(settings)}
    end
  end

  def update_policy(scope, enabled) when is_boolean(enabled) do
    with {:ok, scope} <- CurrentUserAuthority.refresh_scope(scope, @admin),
         :ok <- allow_enabling(enabled),
         {:ok, settings} <- Ash.read_one(AuthSettings, scope: scope),
         {:ok, updated} <- save_policy(scope, settings, enabled) do
      {:ok, policy_summary(updated)}
    end
  end

  def update_policy(_scope, _enabled), do: {:error, :invalid_policy}

  defp allow_enabling(true) do
    with {:ok, _rp} <- Passkeys.relying_party(), do: :ok
  end

  defp allow_enabling(false), do: :ok

  defp save_policy(scope, nil, enabled), do: AuthSettings.create(%{passkeys_enabled: enabled}, scope: scope)

  defp save_policy(scope, settings, enabled),
    do: AuthSettings.update(settings, %{passkeys_enabled: enabled}, scope: scope)

  defp policy_summary(settings), do: %{enabled: match?(%{passkeys_enabled: true}, settings), origin: origin()}

  defp origin do
    case Passkeys.relying_party() do
      {:ok, %{origins: [origin]}} -> origin
      _ -> nil
    end
  end
end
