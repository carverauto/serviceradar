defmodule ServiceRadarWebNG.OAuth.SignInRule do
  @moduledoc """
  Whether a local sign-in may open or continue an authorization grant.

  Passkeys require persisted eligibility. The emergency password switch
  never authorizes a passkey session or renews a passkey grant.

  The configured `ServiceRadarWebNG.OAuth.LocalLoginRule` decides who may sign in
  with a password, here as on the web forms. A grant that came from such a sign-in
  asks it again whenever tokens are issued, with the account and the settings of
  that moment, so the grant lasts no longer than the permission behind it. That
  includes the break-glass switch. Single sign-on and gateway sign-ins have rules
  of their own (see `ServiceRadarWebNG.OAuth.SessionLimits`) and never ask it.
  """

  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Passkeys
  alias ServiceRadarWebNG.OAuth.LocalLoginRule

  @doc "The settings to decide with. Read them before a transaction: a cache miss reads the database."
  @spec settings() :: LocalLoginRule.settings()
  def settings, do: rule().settings()

  @doc "The settings to decide with for a session or grant. Passkeys read persisted policy."
  @spec settings(map() | McpOAuthGrant.t()) :: LocalLoginRule.settings()
  def settings(%{auth_method: :passkey}), do: Passkeys.settings()
  def settings(_subject), do: rule().settings()

  @doc """
  Prepare a settings read to run after locking the account or grant.

  A passkey keeps its method for the life of its grant. Read its current
  policy under the lock. Resolve password cache misses before taking a
  database connection, since the cache may need another connection.
  """
  @spec prepare_settings(map()) :: (-> LocalLoginRule.settings())
  def prepare_settings(%{auth_method: :passkey}), do: &Passkeys.locked_settings/0

  def prepare_settings(_subject) do
    cached = settings()
    fn -> cached end
  end

  @doc "Decides for the browser session a user authorizes a client from."
  @spec session(map(), User.t(), LocalLoginRule.settings()) :: LocalLoginRule.decision()
  def session(%{auth_method: :passkey}, user, settings), do: Passkeys.decide(user, settings)
  def session(%{auth_method: :password}, user, settings), do: rule().decide(user, settings)
  def session(_idp, _user, _settings), do: :allow

  @doc "Decides for a grant that tokens are about to be issued under."
  @spec grant(McpOAuthGrant.t(), User.t(), LocalLoginRule.settings()) :: LocalLoginRule.decision()
  def grant(%McpOAuthGrant{auth_method: :passkey}, user, settings), do: Passkeys.decide(user, settings)

  def grant(%McpOAuthGrant{} = grant, user, settings) do
    if from_password?(grant, user), do: rule().decide(user, settings), else: :allow
  end

  @doc """
  Whether the grant came from a sign-in with a password.

  Grants opened before gateway sign-ins had a method of their own are stored as
  `:password` too. Nothing that is stored tells such a grant from one of a
  password: a grant keeps the identity provider of an earlier approval, and what
  the account records changes later. Only an account without a password cannot
  have signed in with one. Every other grant stored as `:password` counts as one
  of a password, so a gateway user who also has a password may have to approve the
  client once more.
  """
  @spec from_password?(McpOAuthGrant.t(), User.t()) :: boolean()
  def from_password?(%McpOAuthGrant{auth_method: method}, user),
    do: method == :password and not is_nil(user.hashed_password)

  defp rule, do: Application.fetch_env!(:serviceradar_web_ng, :oauth_local_login_rule)
end
