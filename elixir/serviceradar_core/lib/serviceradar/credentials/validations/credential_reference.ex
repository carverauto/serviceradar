defmodule ServiceRadar.Credentials.Validations.CredentialReference do
  @moduledoc """
  What the validations of an attribute that references a stored credential share.

  A reference is checked when an action sets or changes it. A record that is
  updated for another reason keeps the reference it already has.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Validations.ProposedValue

  require Logger

  @doc """
  The value the action gives `attribute` when it differs from the stored one.

  An atomic update carries every submitted value, including the ones that match
  the record, so the value is compared with the record here. A changeset without
  its record reports every submitted value as changed.
  """
  @spec changed(Ash.Changeset.t(), atom()) :: ProposedValue.t()
  def changed(changeset, attribute) do
    case ProposedValue.fetch(changeset, attribute) do
      {:changed, value} ->
        if match?(%{^attribute => ^value}, changeset.data),
          do: :unchanged,
          else: {:changed, value}

      other ->
        other
    end
  end

  @doc "Requires a newly set credential to exist and to satisfy `usable?`."
  @spec check(Ash.Changeset.t(), atom(), (map() -> boolean()), String.t()) ::
          :ok | {:error, keyword()}
  def check(changeset, attribute, usable?, rejection) do
    case changed(changeset, attribute) do
      {:changed, secret_id} when is_binary(secret_id) ->
        check_secret(secret_id, attribute, usable?, rejection)

      {:not_atomic, _reason} ->
        {:error, field: attribute, message: "must be a credential id"}

      _unchanged_or_cleared ->
        :ok
    end
  end

  defp check_secret(secret_id, attribute, usable?, rejection) do
    actor = SystemActor.system(:credential_reference_validation)

    case NetworkCredentialSecret.get_by_id(secret_id, actor: actor) do
      {:ok, nil} ->
        {:error, field: attribute, message: "credential not found"}

      {:ok, secret} ->
        if usable?.(secret), do: :ok, else: {:error, field: attribute, message: rejection}

      {:error, %Ash.Error.Invalid{}} ->
        {:error, field: attribute, message: "credential not found"}

      {:error, reason} ->
        Logger.error("Credential lookup failed during validation: #{inspect(reason)}")
        {:error, field: attribute, message: "credential lookup failed"}
    end
  end
end
