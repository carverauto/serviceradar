defmodule ServiceRadar.Automation.Ansible.Validations.AwxCredential do
  @moduledoc """
  Ensures an Ansible controller references credentials made for AWX.

  The `:attributes` option lists the attributes that hold a reference. Each is
  checked when an action sets or changes it.

  Two attributes hold the sync credential, and an older record can have it in only
  one of them. Writing the credential the record already uses for sync into the
  other attribute is not a new choice, so it is not checked again.
  """

  use Ash.Resource.Validation

  alias ServiceRadar.Automation.Ansible.Controller
  alias ServiceRadar.Credentials.Validations.CredentialReference

  @sync_attributes [:sync_credential_secret_id, :credential_secret_id]

  @impl true
  def atomic(changeset, opts, context), do: validate(changeset, opts, context)

  @impl true
  def validate(changeset, opts, _context) do
    opts
    |> Keyword.fetch!(:attributes)
    |> Enum.reject(&in_use_for_sync?(changeset, &1))
    |> Enum.find_value(:ok, fn attribute ->
      case CredentialReference.check(
             changeset,
             attribute,
             &usable?/1,
             "is not an AWX credential"
           ) do
        :ok -> nil
        error -> error
      end
    end)
  end

  @doc "Whether a credential can serve as a controller's AWX token."
  @spec usable?(map() | nil) :: boolean()
  def usable?(%{provider: "awx", credential_kind: kind}), do: kind in [:api_token, :opaque]
  def usable?(_secret), do: false

  defp in_use_for_sync?(changeset, attribute) when attribute in @sync_attributes do
    case Controller.credential_secret_id_for(changeset.data, :sync) do
      {:ok, secret_id} ->
        CredentialReference.changed(changeset, attribute) == {:changed, secret_id}

      {:error, _missing} ->
        false
    end
  end

  defp in_use_for_sync?(_changeset, _attribute), do: false
end
