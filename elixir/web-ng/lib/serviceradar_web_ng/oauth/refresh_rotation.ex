defmodule ServiceRadarWebNG.OAuth.RefreshRotation do
  @moduledoc """
  Decides what presenting a refresh token means.

  Refresh tokens are single use. A phone can lose the response to a refresh that
  the server completed, so a client may allow the immediately preceding token
  once more, for a short time, and only while its successor is unused. That
  retry replaces the successor, so one usable token remains. Any other use of a
  spent token is reuse and ends the family.

  Callers must hold the grant's row lock from reading the tokens until they have
  acted on the decision.
  """

  alias ServiceRadar.Identity.McpOAuthRefreshToken, as: Token

  @type decision :: :rotate | {:retry, Token.t()} | :reuse | :expired

  @spec decide(Token.t(), Token.t() | nil, DateTime.t(), non_neg_integer()) :: decision()
  def decide(%Token{revoked_at: nil} = token, _successor, now, _retry_seconds) do
    if DateTime.after?(token.expires_at, now), do: :rotate, else: :expired
  end

  def decide(%Token{} = token, %Token{revoked_at: nil} = successor, now, retry_seconds) do
    if token.replaced_by_id == successor.id and
         DateTime.diff(now, token.revoked_at, :millisecond) <= retry_seconds * 1000 and retry_seconds > 0 do
      {:retry, successor}
    else
      :reuse
    end
  end

  def decide(%Token{}, _successor, _now, _retry_seconds), do: :reuse
end
