defmodule ServiceRadarWebNG.OAuth.IdPSession do
  @moduledoc """
  Confirms the identity-provider session bound to an OAuth grant.

  Tests may replace this with `Application.put_env(:serviceradar_web_ng,
  :mcp_idp_session_checker, fun)`.
  """

  alias ServiceRadar.Identity.McpOAuthGrant

  @spec still_valid?(McpOAuthGrant.t()) :: boolean()
  def still_valid?(grant), do: match?({:ok, _}, check(grant))

  # Failures that happen before the refresh token is sent. The token is still
  # unspent, so the session is not in question.
  @unsent [:oidc_not_configured, :discovery_failed, :token_request_not_sent]

  @doc """
  Asks the identity provider about the grant's session.

  `:unanswered` means the request never reached the provider. Any other failure
  counts as a refusal: once the single-use token may have been sent, it cannot
  be assumed unspent.
  """
  @spec check(McpOAuthGrant.t()) :: {:ok, String.t() | nil} | :unanswered | :error
  def check(%McpOAuthGrant{} = grant) do
    case Application.get_env(:serviceradar_web_ng, :mcp_idp_session_checker) do
      fun when is_function(fun, 1) -> normalize_checker(fun.(grant))
      _ -> default_check(grant)
    end
  end

  def check(_), do: :error

  defp normalize_checker(true), do: {:ok, nil}
  defp normalize_checker(:ok), do: {:ok, nil}
  defp normalize_checker({:ok, token}) when is_binary(token), do: {:ok, token}
  defp normalize_checker({:ok, _}), do: {:ok, nil}
  defp normalize_checker({:error, reason}) when reason in @unsent, do: :unanswered
  defp normalize_checker(_), do: :error

  defp default_check(%McpOAuthGrant{auth_method: method}) when method in [:password, :passkey, :gateway], do: {:ok, nil}

  defp default_check(%McpOAuthGrant{auth_method: :oidc} = grant) do
    refresh = grant.idp_refresh_token

    if is_binary(refresh) and refresh != "" do
      client = Application.fetch_env!(:serviceradar_web_ng, :mcp_idp_refresh_client)

      case client.refresh_tokens(refresh) do
        {:ok, tokens} ->
          {:ok, tokens["refresh_token"] || tokens[:refresh_token]}

        {:error, reason} when reason in @unsent ->
          :unanswered

        _ ->
          :error
      end
    else
      :error
    end
  end

  defp default_check(_), do: :error
end
