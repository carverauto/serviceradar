defmodule ServiceRadar.Automation.Ansible.Validations.AwxCredential do
  @moduledoc """
  Ensures an Ansible controller references credentials made for AWX.

  The `:attributes` option lists the attributes that hold a reference. Each is
  checked when an action sets or changes it.
  """

  use Ash.Resource.Validation

  alias ServiceRadar.Credentials.Validations.CredentialReference

  @impl true
  def atomic(changeset, opts, context), do: validate(changeset, opts, context)

  @impl true
  def validate(changeset, opts, _context) do
    opts
    |> Keyword.fetch!(:attributes)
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
end
