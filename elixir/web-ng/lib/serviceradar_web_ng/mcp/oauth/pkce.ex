defmodule ServiceRadarWebNG.Mcp.OAuth.Pkce do
  @moduledoc false

  @spec challenge_s256(String.t()) :: String.t()
  defdelegate challenge_s256(verifier), to: Palisade.PKCE

  @spec valid_s256?(term(), term()) :: boolean()
  defdelegate valid_s256?(verifier, challenge), to: Palisade.PKCE
end
