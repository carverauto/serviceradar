defmodule ServiceRadarWebNGWeb.AuthController do
  @moduledoc """
  Controller for authentication callbacks.

  Handles password authentication and SSO callbacks using Guardian for JWT tokens.

  ## Token Storage

  Guardian JWT tokens are stored in the session under the "user_token" key.
  The token can be verified using `ServiceRadarWebNG.Auth.Guardian.verify_token/2`.

  ## Schema Context

  In a single-deployment UI, schema context is implicit from the PostgreSQL search_path
  configured for the instance. No deployment identifier needs to be stored in the session
  or JWT claims.
  """

  use ServiceRadarWebNGWeb, :controller

  alias Ash.Error.Invalid
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.Users
  alias ServiceRadarWebNG.Audit.UserAuthEvents
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Auth.Hooks
  alias ServiceRadarWebNGWeb.Auth.LoginPolicy
  alias ServiceRadarWebNGWeb.Auth.PasswordReset
  alias ServiceRadarWebNGWeb.AuthURL
  alias ServiceRadarWebNGWeb.ClientIP
  alias ServiceRadarWebNGWeb.KnownBrowser
  alias ServiceRadarWebNGWeb.PasswordLogin
  alias ServiceRadarWebNGWeb.UserAuth

  require Logger

  # One text for every refused password. It helps a person whose account signs in
  # with SSO, and does not show whether the account exists or the password is right.
  @refused_flash "Invalid email or password. If your organization uses SSO, sign in with SSO."

  plug :fetch_session

  @doc """
  Shows the password reset request form.

  This lets tenant users initiate account recovery without any control-plane
  backdoor or operator involvement.
  """
  def new_reset_request(conn, _params) do
    render(conn, :request_reset)
  end

  @doc """
  Handles password login form submission.

  Authenticates the user with email and password, then creates a Guardian JWT token.
  """
  def create(conn, %{"user" => %{"email" => email, "password" => password}})
      when is_binary(email) and is_binary(password) do
    # The `:rate_limit_auth_local` pipeline (router.ex) has taken this request's
    # places in the limits and refused a locked account.
    case PasswordLogin.verify(conn, email, password, "password") do
      {:ok, verified} ->
        case record_password_auth(conn, verified, "password") do
          {:ok, user} -> start_session(conn, user, verified)
          {:error, reason} -> login_recording_failed(conn, verified, reason, ~p"/users/log-in")
        end

      {:error, _} ->
        conn
        |> put_flash(:error, @refused_flash)
        |> redirect(to: ~p"/users/log-in")
    end
  end

  @doc """
  Handles sign out.

  Clears the session and redirects to the home page.
  """
  def delete(conn, _params) do
    conn
    |> put_flash(:info, "Signed out successfully.")
    |> UserAuth.log_out_user()
  end

  @doc """
  Handles local admin sign-in.

  This is the "backdoor" for administrators when SSO/proxy auth is primary.
  It has the limits and the lockout of the main sign-in form.
  """
  def local_sign_in(conn, %{"user" => %{"email" => email, "password" => password}})
      when is_binary(email) and is_binary(password) do
    client_ip = ClientIP.get(conn)

    case PasswordLogin.verify(conn, email, password, "local_password") do
      {:ok, verified} ->
        Logger.info("Successful local admin login for #{email} from IP: #{client_ip}")

        case record_password_auth(conn, verified, "local_password") do
          {:ok, user} -> start_session(conn, user, verified)
          {:error, reason} -> login_recording_failed(conn, verified, reason, ~p"/auth/local")
        end

      {:error, _} ->
        Logger.warning("Failed local admin login attempt for #{email} from IP: #{client_ip}")

        conn
        |> put_flash(:error, @refused_flash)
        |> redirect(to: ~p"/auth/local")
    end
  end

  @doc """
  Initiates password reset flow.

  Sends a password reset email with a Guardian token.
  """
  def request_reset(conn, %{"user" => %{"email" => email}}) do
    # Rate limiting happens at the `:rate_limit_password_reset`
    # pipeline (router.ex).
    actor = SystemActor.system(:auth_controller)

    # Always show the same message to prevent email enumeration.
    :ok = maybe_send_password_reset(email, actor)

    conn
    |> put_flash(
      :info,
      "If your email is in our system, you will receive instructions to reset your password."
    )
    |> redirect(to: ~p"/users/log-in")
  end

  defp maybe_send_password_reset(email, actor) do
    with {:ok, user} <- User.get_by_email(email, actor: actor),
         true <- PasswordReset.permitted?(user),
         {:ok, token, _claims} <-
           Guardian.create_access_token(user, token_type: "reset", ttl: {1, :hour}) do
      reset_url = AuthURL.password_reset_url(token)

      ServiceRadarWebNG.Accounts.UserNotifier.deliver_reset_password_instructions(
        user,
        reset_url
      )
    end

    :ok
  end

  # `verified` is the account as `PasswordLogin` checked its password. The cookie
  # and the session are for that password only, not for one set meanwhile.
  defp start_session(conn, user, verified) do
    conn
    |> KnownBrowser.remember(verified)
    |> put_flash(:info, "Signed in successfully.")
    |> UserAuth.log_in_user(user, %{confirm: fn -> PasswordLogin.confirm(verified) end})
  end

  # Persist the authentication method before creating a browser session. In
  # particular, a password login must immediately replace a historical OIDC
  # value so downstream authorization cannot mistake it for the current
  # authentication method. Hooks and audit enrichment remain best-effort async
  # work after that security-relevant write succeeds.
  defp record_password_auth(conn, user, hook_method) do
    break_glass? = LoginPolicy.force_local_login?()
    ip = ClientIP.get(conn)
    user_agent = conn |> Plug.Conn.get_req_header("user-agent") |> List.first()
    actor = SystemActor.system(:auth_controller)

    with {:ok, user} <- Users.record_login(user, :password, actor: actor) do
      task = fn ->
        _ = User.record_authentication(user, actor: actor)
        _ = Hooks.on_user_authenticated(user, %{"method" => hook_method})
        _ = UserAuthEvents.record_password_login(user, :password, ip, user_agent, break_glass?)
        :ok
      end

      case Task.Supervisor.start_child(ServiceRadarWebNG.TaskSupervisor, task) do
        {:ok, _pid} -> :ok
        {:error, reason} -> Logger.warning("Unable to start auth audit task: #{inspect(reason)}")
      end

      {:ok, user}
    end
  end

  defp login_recording_failed(conn, user, reason, redirect_path) do
    Logger.error(
      "Refusing login because the authentication method could not be persisted " <>
        "for user_id=#{user.id}: #{inspect(reason)}"
    )

    conn
    |> put_flash(:error, "Unable to sign in. Please try again.")
    |> redirect(to: redirect_path)
  end

  @doc """
  Shows the password reset form.

  Verifies the token is valid before showing the form.
  """
  def show_reset_form(conn, %{"token" => token}) do
    case Guardian.verify_token(token, token_type: "reset") do
      {:ok, _user, _claims} ->
        render(conn, :reset_password, token: token)

      {:error, _} ->
        conn
        |> put_flash(:error, "Reset password link is invalid or has expired.")
        |> redirect(to: ~p"/users/log-in")
    end
  end

  @doc """
  Handles password reset form submission.

  Updates the password and leaves the person at the sign-in form (see
  `ServiceRadarWebNGWeb.Auth.PasswordReset`).
  """
  def reset_password(conn, %{
        "token" => token,
        "user" => %{"password" => password, "password_confirmation" => password_confirmation}
      }) do
    with :ok <- validate_reset_password_confirmation(password, password_confirmation),
         {:ok, user} <- PasswordReset.complete(token, password) do
      _ = UserAuthEvents.record_password_reset(conn, user)

      # Whoever opened the link and chose the password may sign in here, even while
      # wrong passwords of others lock the account.
      conn
      |> KnownBrowser.remember(user)
      |> put_flash(:info, "Password reset. Sign in with your new password.")
      |> sign_in_again()
    else
      {:error, %Invalid{} = error} ->
        errors = Ash.Error.to_error_class(error)
        error_message = inspect(errors)

        conn
        |> put_flash(:error, "Failed to reset password: #{error_message}")
        |> redirect(to: ~p"/auth/password-reset/#{token}")

      {:error, _} ->
        conn
        |> put_flash(:error, "Reset password link is invalid or has expired.")
        |> redirect(to: ~p"/users/log-in")
    end
  end

  # Somebody signed in here is signed out: the page is that of the account just reset.
  defp sign_in_again(conn) do
    if get_session(conn, "user_token"),
      do: UserAuth.log_out_user(conn),
      else: redirect(conn, to: ~p"/users/log-in")
  end

  defp validate_reset_password_confirmation(password, password_confirmation) when password == password_confirmation,
    do: :ok

  defp validate_reset_password_confirmation(_password, _password_confirmation) do
    {:error, :password_confirmation_mismatch}
  end
end
