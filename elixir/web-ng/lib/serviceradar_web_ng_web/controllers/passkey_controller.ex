defmodule ServiceRadarWebNGWeb.PasskeyController do
  @moduledoc """
  Interactive passkey management and browser sign-in.
  Only the two sign-in actions are reachable before authentication.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Security.Events
  alias ServiceRadarWebNG.Audit.UserAuthEvents
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Auth.Hooks
  alias ServiceRadarWebNG.Auth.Passkeys
  alias ServiceRadarWebNG.Auth.Passkeys.Ceremonies
  alias ServiceRadarWebNG.Auth.Passkeys.Management
  alias ServiceRadarWebNGWeb.ClientIP
  alias ServiceRadarWebNGWeb.PasswordLogin
  alias ServiceRadarWebNGWeb.Plugs.RateLimit
  alias ServiceRadarWebNGWeb.SignInLimits
  alias ServiceRadarWebNGWeb.UserAuth

  @ceremonies [:options, :finish, :registration_options, :registration_finish]

  plug :browser_only
  plug :limit_ceremony when action in @ceremonies

  def index(conn, _params), do: reply(conn, Management.list(conn.assigns.current_scope))

  def rename(conn, %{"id" => id}) do
    reply(conn, Management.rename(conn.assigns.current_scope, id, conn.body_params["label"]))
  end

  def delete(conn, %{"id" => id}), do: reply(conn, Management.remove(conn.assigns.current_scope, id))

  def clear(conn, %{"id" => id}), do: reply(conn, Management.clear(conn.assigns.current_scope, id))

  def policy(conn, _params), do: reply(conn, Management.policy(conn.assigns.current_scope))

  def update_policy(conn, _params) do
    reply(conn, Management.update_policy(conn.assigns.current_scope, conn.body_params["enabled"]))
  end

  def registration_options(conn, _params) do
    result =
      with {:ok, scope} <- Management.owner(conn.assigns.current_scope),
           {:ok, label} <- Management.label(conn.body_params["label"]),
           {:ok, _} <- Passkeys.authorize(scope.user, origin(conn)),
           {:ok, verified} <- verify_password(conn, scope.user, conn.body_params["password"]) do
        Ceremonies.registration_options(scope, browser(conn), origin(conn), verified, label)
      end

    reply_options(conn, result)
  end

  def registration_finish(conn, _params) do
    scope = conn.assigns.current_scope
    credential = conn.body_params["credential"]

    case Ceremonies.registration_finish(scope, browser(conn), origin(conn), credential) do
      {:ok, summary} -> conn |> put_status(:created) |> reply({:ok, %{passkey: summary}})
      error -> reply(conn, error)
    end
  end

  def options(conn, _params), do: reply_options(conn, Ceremonies.options(browser(conn), origin(conn)))

  def finish(conn, _params) do
    origin = origin(conn)

    with {:ok, %{user: user} = proof} <- Ceremonies.finish(browser(conn), origin, conn.body_params["credential"]),
         params = %{identity_claims: Guardian.passkey_claims(), confirm: fn -> Ceremonies.confirm(proof, origin) end},
         {:ok, conn, path} <- UserAuth.begin_session(conn, user, params) do
      _ = UserAuthEvents.record_login(conn, user, :passkey)
      _ = Hooks.on_user_authenticated(user, %{"method" => "passkey"})
      reply(conn, {:ok, %{redirect_to: path}})
    else
      {:error, _} = error -> reply(conn, error)
    end
  end

  # A bearer request skips CSRF verification in the API pipeline. A browser
  # ceremony must never inherit that exception, even for an access token.
  defp browser_only(conn, _opts) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    if get_req_header(conn, "authorization") == [] and get_req_header(conn, "x-api-key") == [] do
      conn
    else
      conn |> reply({:error, :current_authority_denied}) |> halt()
    end
  end

  defp limit_ceremony(conn, _opts) do
    session = browser(conn) || :crypto.strong_rand_bytes(32)
    digest = :sha256 |> :crypto.hash(session) |> Base.url_encode64(padding: false)
    address = conn |> ClientIP.get() |> SignInLimits.address_key()

    case RateLimit.take(conn, auth_passkey_session: digest, auth_passkey_address: address) do
      {:ok, conn} -> put_session(conn, :passkey_browser, session)
      {:error, retry} -> conn |> reply({:error, retry}) |> halt()
    end
  end

  defp browser(conn), do: get_session(conn, :passkey_browser)

  defp origin(conn) do
    case get_req_header(conn, "origin") do
      [origin] -> origin
      _ -> nil
    end
  end

  defp verify_password(conn, user, password) when is_binary(password) and password != "" do
    account = to_string(user.email)

    with {:ok, conn} <- RateLimit.take(conn, SignInLimits.password(conn, account)) do
      PasswordLogin.verify(conn, account, password, "passkey_enrollment")
    end
  end

  defp verify_password(_conn, _user, _password), do: {:error, :invalid_credentials}

  defp reply_options(conn, {:ok, public}), do: reply(conn, {:ok, %{publicKey: public}})
  defp reply_options(conn, error), do: reply(conn, error)

  defp reply(conn, :ok) do
    audit(conn, :success)
    send_resp(conn, :no_content, "")
  end

  defp reply(conn, {:ok, data}) do
    audit(conn, :success)
    json(conn, data)
  end

  defp reply(conn, {:error, retry}) when is_integer(retry) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(retry))
    |> put_status(:too_many_requests)
    |> json(%{error: "rate_limited"})
  end

  # A credential lookup identifies the target account before the actor
  # proves their identity. Only the audit event should identify a lockout.
  defp reply(conn, {:error, {:account_locked, user_id}}) do
    audit(conn, :account_locked, user_id)
    send_error(conn, error(:denied))
  end

  defp reply(conn, {:error, reason}) do
    {status, code} = error(reason)
    audit(conn, code)
    send_error(conn, {status, code})
  end

  defp send_error(conn, {status, code}), do: conn |> put_status(status) |> json(%{error: code})

  defp error(:current_authority_denied), do: {:forbidden, "forbidden"}
  defp error(:missing), do: {:not_found, "not_found"}
  defp error(:invalid_policy), do: {:unprocessable_entity, "invalid_policy"}
  defp error(:invalid_label), do: {:unprocessable_entity, "invalid_label"}
  defp error(:invalid_origin), do: {:unprocessable_entity, "invalid_origin"}
  defp error(:expired), do: {:gone, "challenge_expired"}
  defp error(:denied), do: {:unauthorized, "passkey_denied"}
  defp error(:invalid_credentials), do: {:unauthorized, "invalid_credentials"}
  defp error(_unavailable), do: {:service_unavailable, "temporarily_unavailable"}

  defp audit(conn, outcome, account_id \\ nil) do
    action = action_name(conn)

    if !(action in [:index, :policy] and outcome == :success) do
      actor = conn.assigns[:current_user] || get_in(conn.assigns, [:current_scope, Access.key(:user)])

      Events.record(%{
        kind: :passkey,
        actor_id: actor && actor.id,
        severity: if(outcome == :success, do: :info, else: :warning),
        ip: ClientIP.get(conn),
        details: details(conn, action, outcome, account_id)
      })
    end
  end

  defp details(conn, action, outcome, account_id) do
    details = %{"operation" => to_string(action), "outcome" => to_string(outcome)}

    case {action, outcome} do
      {_, :account_locked} -> Map.put(details, "user_id", account_id)
      {:update_policy, :success} -> Map.put(details, "enabled", conn.body_params["enabled"])
      {:clear, :success} -> Map.put(details, "user_id", conn.path_params["id"])
      _other -> details
    end
  end
end
