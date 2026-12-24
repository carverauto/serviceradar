defmodule ServiceRadarWebNG.OAuth.SignInRule do
  @moduledoc """
  Whether a sign-in with a password may open an authorization grant or go on
  under one.

  The configured `ServiceRadarWebNG.OAuth.LocalLoginRule` decides who may sign in
  with a password, here as on the web forms. A grant that came from such a sign-in
  asks it again whenever tokens are issued, with the account and the settings of
  that moment, so the grant lasts no longer than the permission behind it. That
  includes the break-glass switch. Single sign-on and gateway sign-ins have rules
  of their own (see `ServiceRadarWebNG.OAuth.SessionLimits`) and never ask it.
  """

  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.OAuth.LocalLoginRule

  @doc "The settings to decide with. Read them before a transaction: a cache miss reads the database."
  @spec settings() :: LocalLoginRule.settings()
  def settings, do: rule().settings()

  @doc "Decides for the browser session a user authorizes a client from."
  @spec session(map(), User.t(), LocalLoginRule.settings()) :: LocalLoginRule.decision()
  def session(%{auth_method: :password}, user, settings), do: rule().decide(user, settings)
  def session(_idp, _user, _settings), do: :allow

  @doc "Decides for a grant that tokens are about to be issued under."
  @spec grant(McpOAuthGrant.t(), User.t(), LocalLoginRule.settings()) :: LocalLoginRule.decision()
  def grant(%McpOAuthGrant{} = grant, user, settings) do
    if from_password?(grant, user), do: rule().decide(user, settings), else: :allow
  end

  @doc """
  Whether the grant came from a sign-in with a password.

  Grants opened before gateway sign-ins had a method of their own are stored as
  `:password`. A password sign-in names no identity provider and needs a password
  hash. It records its method and its time on the account before the session
  starts, and the session lasts no longer than the absolute session limit. A grant
  that does not fit any of this came from a gateway. Where the account cannot tell
  the two apart, the grant counts as one from a password.
  """
  @spec from_password?(McpOAuthGrant.t(), User.t()) :: boolean()
  def from_password?(%McpOAuthGrant{auth_method: :password} = grant, user), do: not from_gateway?(grant, user)
  def from_password?(%McpOAuthGrant{}, _user), do: false

  defp rule, do: Application.fetch_env!(:serviceradar_web_ng, :oauth_local_login_rule)

  defp from_gateway?(grant, user) do
    is_binary(grant.idp_iss) or is_binary(grant.idp_sid) or is_nil(user.hashed_password) or
      is_nil(user.last_auth_method) or opened_after_any_session?(grant, user)
  end

  # Every sign-in with a password since then would have moved `last_login_at`.
  defp opened_after_any_session?(%{inserted_at: %DateTime{} = opened_at}, %{last_login_at: %DateTime{} = last_login_at}),
    do: DateTime.diff(opened_at, last_login_at) > Guardian.session_absolute_timeout_seconds()

  defp opened_after_any_session?(_grant, _user), do: false
end
