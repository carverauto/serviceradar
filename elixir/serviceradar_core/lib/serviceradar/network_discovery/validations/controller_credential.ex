defmodule ServiceRadar.NetworkDiscovery.Validations.ControllerCredential do
  @moduledoc """
  Ensures a mapper controller references a credential made for that controller.

  The `:controller` option is `:unifi` or `:mikrotik`. The mapper compiler
  applies the same test before it delivers a referenced MikroTik credential.
  """

  use Ash.Resource.Validation

  alias ServiceRadar.Credentials.Validations.CredentialReference

  @usable %{
    unifi: {"unifi", [:api_token, :opaque]},
    mikrotik: {"mikrotik", [:username_password, :opaque]}
  }

  @rejection %{
    unifi: "Choose an available UniFi Network API credential.",
    mikrotik: "Choose an available MikroTik RouterOS credential."
  }

  @impl true
  def atomic(changeset, opts, context), do: validate(changeset, opts, context)

  @impl true
  def validate(changeset, opts, _context) do
    controller = Keyword.fetch!(opts, :controller)

    CredentialReference.check(
      changeset,
      :credential_secret_id,
      &usable?(controller, &1),
      Map.fetch!(@rejection, controller)
    )
  end

  @doc "Whether a credential can serve as the controller's credential."
  @spec usable?(:unifi | :mikrotik, map() | nil) :: boolean()
  def usable?(controller, %{provider: provider, credential_kind: kind}) do
    {expected, kinds} = Map.fetch!(@usable, controller)
    provider == expected and kind in kinds
  end

  def usable?(_controller, _secret), do: false
end
