defmodule ServiceRadar.Automation.Ansible.Changes.SyncLegacyControllerCredential do
  @moduledoc """
  Keeps the deprecated controller credential column aligned with the sync
  credential during the one-release rolling-upgrade window.

  A new caller that writes `sync_credential_secret_id` also writes the legacy
  column so an older application pod can still read the row. An old caller
  that writes only `credential_secret_id` populates only the sync purpose. It
  never fills execution or callback credentials, so compatibility cannot turn
  a read principal into a mutating one.

  Clearing either column leaves the other one as it is.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Credentials.Validations.CredentialReference

  @impl true
  def change(changeset, _opts, _context) do
    cond do
      Ash.Changeset.changing_attribute?(changeset, :sync_credential_secret_id) ->
        mirror(
          changeset,
          :credential_secret_id,
          Ash.Changeset.get_attribute(changeset, :sync_credential_secret_id)
        )

      Ash.Changeset.changing_attribute?(changeset, :credential_secret_id) ->
        mirror(
          changeset,
          :sync_credential_secret_id,
          Ash.Changeset.get_attribute(changeset, :credential_secret_id)
        )

      true ->
        changeset
    end
  end

  # Ash does not carry a value that change/3 forces into an atomic update, so the
  # other column is set here. An atomic update holds every submitted value, also
  # one that matches the record, so the record decides which column was written.
  @impl true
  def atomic(changeset, _opts, _context) do
    case CredentialReference.changed(changeset, :sync_credential_secret_id) do
      :unchanged ->
        changeset
        |> CredentialReference.changed(:credential_secret_id)
        |> mirror_atomically(:sync_credential_secret_id)

      written ->
        mirror_atomically(written, :credential_secret_id)
    end
  end

  defp mirror_atomically(:unchanged, _attribute), do: :ok
  defp mirror_atomically({:changed, nil}, _attribute), do: :ok
  defp mirror_atomically({:changed, value}, attribute), do: {:atomic, %{attribute => value}}
  defp mirror_atomically({:not_atomic, _reason} = not_atomic, _attribute), do: not_atomic

  defp mirror(changeset, _attribute, nil), do: changeset

  defp mirror(changeset, attribute, value) do
    Ash.Changeset.force_change_attribute(changeset, attribute, value)
  end
end
