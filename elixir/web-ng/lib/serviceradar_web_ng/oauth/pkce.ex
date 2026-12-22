defmodule ServiceRadarWebNG.OAuth.Pkce do
  @moduledoc false

  # RFC 7636: an S256 challenge is a SHA-256 digest in unpadded base64url. Its
  # 32 bytes leave the last of the 43 characters two bits that must be zero.
  @challenge ~r/\A[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]\z/

  @spec challenge_s256(String.t()) :: String.t()
  defdelegate challenge_s256(verifier), to: Palisade.PKCE

  @spec valid_s256?(term(), term()) :: boolean()
  defdelegate valid_s256?(verifier, challenge), to: Palisade.PKCE

  @doc "Whether `challenge` has the form of an S256 code challenge."
  @spec challenge_format?(term()) :: boolean()
  def challenge_format?(challenge) when is_binary(challenge), do: Regex.match?(@challenge, challenge)
  def challenge_format?(_challenge), do: false
end
