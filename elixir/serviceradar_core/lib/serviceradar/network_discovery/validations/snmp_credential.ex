defmodule ServiceRadar.NetworkDiscovery.Validations.SNMPCredential do
  @moduledoc """
  Ensures an SNMP credential reference names a reusable SNMP credential.

  A credential is SNMP when it was created as one (`credential_kind: :snmp`) or
  belongs to the SNMP provider, which is how credentials bound through SNMP
  credential rules were stored before the SNMP kind existed. Any other credential
  would compile into SNMP config the consumer cannot use.

  The `:attribute` option names the attribute that holds the reference.
  """

  use Ash.Resource.Validation

  alias ServiceRadar.Credentials.Validations.CredentialReference

  # The referenced credential is checked here, in Elixir, before the atomic
  # update runs; the foreign key guards the reference afterwards.
  @impl true
  def atomic(changeset, opts, context), do: validate(changeset, opts, context)

  @impl true
  def validate(changeset, opts, _context) do
    CredentialReference.check(
      changeset,
      Keyword.fetch!(opts, :attribute),
      &snmp_credential?/1,
      "is not an SNMP credential"
    )
  end

  @doc "Whether a credential can serve as an SNMP credential."
  @spec snmp_credential?(map()) :: boolean()
  def snmp_credential?(%{credential_kind: :snmp}), do: true
  def snmp_credential?(%{provider: "snmp"}), do: true
  def snmp_credential?(_secret), do: false
end
