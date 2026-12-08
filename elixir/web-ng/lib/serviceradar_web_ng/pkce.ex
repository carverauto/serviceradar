defmodule ServiceRadarWebNG.Pkce do
  @moduledoc """
  RFC 7636 PKCE helpers shared by the upstream OIDC client and MCP OAuth.

  Delegates to `Palisade.PKCE`. Only S256 is implemented; `plain` is
  intentionally unsupported.
  """

  @doc """
  Generates a 32-byte CSPRNG verifier encoded as base64url without padding
  (43 characters, unreserved alphabet).
  """
  @spec generate_verifier() :: String.t()
  def generate_verifier, do: Palisade.PKCE.generate_verifier()

  @doc """
  BASE64URL(SHA256(verifier)) without padding, per RFC 7636 section 4.2.
  """
  @spec challenge_s256(String.t()) :: String.t()
  defdelegate challenge_s256(verifier), to: Palisade.PKCE
end
