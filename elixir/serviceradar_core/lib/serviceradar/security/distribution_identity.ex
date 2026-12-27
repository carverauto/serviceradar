defmodule ServiceRadar.Security.DistributionIdentity do
  @moduledoc """
  Peer identity check for the Helm chart's Erlang distribution TLS options file.

  Kubernetes distribution node names use ephemeral pod IPs, so the chart
  authenticates the certificate's stable service identity under the deployment
  CA instead. OTP reads the options file as a single literal term (OTP 29.2.1 and
  later never evaluate it), so the check lives here and the file names it as
  `{verify_fun, {fun 'Elixir.ServiceRadar.Security.DistributionIdentity':verify/3, Identities}}`.

  `Identities` is the verify_fun state: a list of `{:dns_id, charlist}` entries.
  A peer is accepted only when its certificate carries one of them as an exact
  DNS subject alternative name; chain validation failures are never overridden.
  """

  @type identities :: [{:dns_id, charlist()}]

  @spec verify(term(), term(), identities()) ::
          {:valid, identities()} | {:unknown, identities()} | {:fail, term()}
  def verify(_cert, {:bad_cert, _} = reason, _identities), do: {:fail, reason}
  def verify(_cert, {:extension, _}, identities), do: {:unknown, identities}
  def verify(_cert, :valid, identities), do: {:valid, identities}

  def verify(cert, :valid_peer, identities) do
    if :public_key.pkix_verify_hostname(cert, identities, match_fun: &exact_dns_name/2),
      do: {:valid, identities},
      else: {:fail, :unexpected_distribution_identity}
  end

  defp exact_dns_name({:dns_id, name}, {:dNSName, name}), do: true
  defp exact_dns_name(_reference, _presented), do: false
end
