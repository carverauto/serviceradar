defmodule ServiceRadarWebNGWeb.UserAuth.Session do
  @moduledoc false
  import Plug.Conn
  import ServiceRadarWebNGWeb.UserAuth.Claims

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Auth.Passkeys
  alias ServiceRadarWebNG.Auth.TokenRevocation
  alias ServiceRadarWebNG.OAuth.IdP
  alias ServiceRadarWebNGWeb.Auth.LoginPolicy

  require Logger

  @default_idle_timeout_seconds 60 * 60
  @default_refresh_threshold_seconds 45 * 60
  @activity_touch_interval_seconds 60
  @session_started_key :session_started_at
  @last_active_key "session_last_active_at"
  @user_token_key "user_token"
  @user_refresh_token_key "user_refresh_token"
  @identity_claims_key "identity_claims"

  @doc """
  Refreshes the active browser session cookie during an explicit keepalive request.

  Enforces both `idle_timeout_seconds` and `absolute_timeout_seconds` before
  issuing a fresh access token and advancing `session_last_active_at`.
  """
  def keepalive_session(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        claims = peek_session_claims(conn)

        case refresh_session(conn, user, claims, force: true) do
          {:ok, refreshed_conn} ->
            updated_scope = %{scope | identity_claims: get_session_identity_claims(refreshed_conn)}
            {:ok, assign(refreshed_conn, :current_scope, updated_scope)}

          {:error, refreshed_conn} ->
            {:error, assign(refreshed_conn, :current_scope, Scope.for_user(nil))}
        end

      _ ->
        {:error, conn}
    end
  end

  def refresh_session(conn, user, claims, opts) do
    {conn, session_started_at} = ensure_session_started_at(conn, claims)
    {conn, last_active_at} = ensure_last_active_at(conn, claims, opts)
    now = System.system_time(:second)
    idle_timeout_seconds = session_idle_timeout_seconds()
    absolute_timeout_seconds = Guardian.session_absolute_timeout_seconds()

    cond do
      now - session_started_at >= absolute_timeout_seconds ->
        log_session_expired(conn, user, session_started_at, absolute_timeout_seconds)
        {:error, clear_expired_session(conn)}

      now - last_active_at >= idle_timeout_seconds ->
        log_session_idle_expired(conn, user, last_active_at, idle_timeout_seconds)
        {:error, clear_expired_session(conn)}

      true ->
        continue_session(conn, user, claims, %{
          now: now,
          remaining_absolute_seconds: max(absolute_timeout_seconds - (now - session_started_at), 1),
          last_active_at: last_active_at,
          idle_timeout_seconds: idle_timeout_seconds,
          force_refresh?: Keyword.get(opts, :force, false)
        })
    end
  end

  # A session made with a password goes on only while the account may still sign in
  # with one. That is asked on every request, not only when the token is renewed:
  # the browser keeps the cookie, so clearing it ends no copy of the session.
  # Settings that cannot be read end nothing and issue nothing.
  defp continue_session(conn, user, claims, refresh) do
    case session_rule(get_session(conn, @identity_claims_key), user) do
      :allow ->
        apply_sliding_refresh(conn, user, claims, refresh)

      :deny ->
        Logger.info("Session ended because its account must sign in with SSO", user_id: user.id)
        {:error, clear_expired_session(conn)}

      :undecided ->
        keep_unrenewed(conn, refresh.now)
    end
  end

  # What the session still holds is good, but nothing new can be issued now.
  defp keep_unrenewed(conn, now) do
    if access_token_remaining_seconds(peek_session_claims(conn), now) > 0, do: {:ok, conn}, else: {:error, conn}
  end

  defp apply_sliding_refresh(conn, user, claims, %{
         now: now,
         remaining_absolute_seconds: remaining_absolute_seconds,
         last_active_at: last_active_at,
         idle_timeout_seconds: idle_timeout_seconds,
         force_refresh?: force_refresh?
       }) do
    remaining_access_ttl = access_token_remaining_seconds(claims, now)
    threshold = session_refresh_threshold_seconds(idle_timeout_seconds)

    cond do
      force_refresh? or remaining_access_ttl < threshold ->
        mint_access_token_in_session(conn, user, claims, now, remaining_absolute_seconds)

      now - last_active_at >= @activity_touch_interval_seconds ->
        refreshed_conn =
          conn
          |> put_session(@last_active_key, now)
          |> configure_session(max_age: remaining_absolute_seconds)

        {:ok, refreshed_conn}

      true ->
        {:ok, conn}
    end
  end

  @doc """
  Whether a session with these identity claims may still be used.

  A session made with a password may not once its account has to sign in with SSO.
  Settings that cannot be read end no session.
  """
  @spec session_permitted?(map() | nil, map()) :: boolean()
  def session_permitted?(identity_claims, user), do: session_rule(identity_claims, user) != :deny

  defp session_rule(identity_claims, user) do
    case IdP.auth_method(normalize_identity_claims(identity_claims)) do
      :password -> LoginPolicy.decide(user)
      :passkey -> Passkeys.decide(user)
      _other -> :allow
    end
  end

  def token_claims(identity_claims) do
    case IdP.auth_method(identity_claims) do
      :password -> Guardian.password_claims()
      :passkey -> Guardian.passkey_claims()
      _other -> %{}
    end
  end

  # The new token is newer than anything that ended the user's sign-ins since
  # `claims` were checked, so the time of the token being renewed is checked again.
  defp mint_access_token_in_session(conn, user, claims, now, remaining_absolute_seconds) do
    token_claims = token_claims(get_session_identity_claims(conn))

    with {:ok, token, _claims} <- Guardian.create_access_token(user, claims: token_claims),
         :ok <- TokenRevocation.check_user_revoked(user.id, claims["iat"]) do
      refreshed_conn =
        conn
        |> put_session(@user_token_key, token)
        |> put_session(@last_active_key, now)
        |> configure_session(max_age: remaining_absolute_seconds)

      {:ok, refreshed_conn}
    else
      {:error, :revocation_unavailable} ->
        keep_unrenewed(conn, now)

      {:error, reason} ->
        Logger.warning("Failed to refresh session token",
          reason: inspect(reason),
          user_id: user.id
        )

        {:error, clear_expired_session(conn)}
    end
  end

  defp clear_expired_session(conn) do
    conn
    |> clear_session()
    |> configure_session(renew: true)
  end

  defp ensure_session_started_at(conn, claims) do
    case parse_session_timestamp(get_session(conn, @session_started_key)) do
      {:ok, started_at, :stored} ->
        {conn, started_at}

      {:ok, started_at, :parsed} ->
        {put_session(conn, @session_started_key, started_at), started_at}

      :missing ->
        started_at = claim_issued_at(claims)
        {put_session(conn, @session_started_key, started_at), started_at}
    end
  end

  defp ensure_last_active_at(conn, claims, opts) do
    case parse_session_timestamp(get_session(conn, @last_active_key)) do
      {:ok, last_active_at, :stored} ->
        {conn, last_active_at}

      {:ok, last_active_at, :parsed} ->
        {put_session(conn, @last_active_key, last_active_at), last_active_at}

      :missing ->
        fallback_claims = Keyword.get(opts, :last_active_claims, claims)
        last_active_at = claim_issued_at(fallback_claims)
        {put_session(conn, @last_active_key, last_active_at), last_active_at}
    end
  end

  defp parse_session_timestamp(value) when is_integer(value), do: {:ok, value, :stored}

  defp parse_session_timestamp(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> {:ok, parsed, :parsed}
      _ -> :missing
    end
  end

  defp parse_session_timestamp(_value), do: :missing

  defp access_token_remaining_seconds(claims, now) do
    case Map.get(claims, "exp") do
      exp when is_integer(exp) -> exp - now
      exp when is_float(exp) -> trunc(exp) - now
      _ -> 0
    end
  end

  defp peek_session_claims(conn) do
    case get_session(conn, @user_token_key) do
      token when is_binary(token) and token != "" -> peek_token_claims(token)
      _ -> %{}
    end
  end

  def peek_token_claims(token) when is_binary(token) do
    case Guardian.peek(token) do
      %{claims: claims} when is_map(claims) -> claims
      _ -> %{}
    end
  end

  def peek_token_claims(_token), do: %{}

  defp claim_issued_at(claims) do
    case Map.get(claims, "iat") do
      iat when is_integer(iat) ->
        iat

      iat when is_float(iat) ->
        trunc(iat)

      iat when is_binary(iat) ->
        case Integer.parse(iat) do
          {parsed, ""} -> parsed
          _ -> System.system_time(:second)
        end

      _ ->
        System.system_time(:second)
    end
  end

  defp log_session_expired(conn, user, session_started_at, absolute_timeout_seconds) do
    Logger.info("Session expired due to absolute timeout",
      user_id: user.id,
      session_started_at: session_started_at,
      absolute_timeout_seconds: absolute_timeout_seconds,
      path: conn.request_path,
      method: conn.method
    )
  end

  defp log_session_idle_expired(conn, user, last_active_at, idle_timeout_seconds) do
    Logger.info("Session expired due to idle timeout",
      user_id: user.id,
      last_active_at: last_active_at,
      idle_timeout_seconds: idle_timeout_seconds,
      path: conn.request_path,
      method: conn.method
    )
  end

  defp session_config do
    Application.get_env(:serviceradar_web_ng, :session, [])
  end

  defp session_idle_timeout_seconds do
    Keyword.get(session_config(), :idle_timeout_seconds, @default_idle_timeout_seconds)
  end

  defp session_refresh_threshold_seconds(idle_timeout_seconds) do
    default_threshold =
      min(@default_refresh_threshold_seconds, max(div(idle_timeout_seconds * 3, 4), 1))

    session_config()
    |> Keyword.get(:refresh_threshold_seconds, default_threshold)
    |> min(idle_timeout_seconds)
    |> max(1)
  end

  def matching_session_subject?(%{"sub" => access_sub}, %{"sub" => refresh_sub})
      when is_binary(access_sub) and is_binary(refresh_sub) do
    Plug.Crypto.secure_compare(access_sub, refresh_sub)
  end

  def matching_session_subject?(%{} = expired_claims, _refresh_claims) when map_size(expired_claims) == 0, do: true

  def matching_session_subject?(_expired_claims, _refresh_claims), do: false

  def verify_live_session_user(session) do
    case session[@user_token_key] do
      token when is_binary(token) ->
        case Guardian.verify_token(token, token_type: "access") do
          {:ok, user, claims} ->
            if live_session_within_timeouts?(session, claims, claims) and
                 session_permitted?(session[@identity_claims_key], user) do
              {:ok, user}
            else
              :error
            end

          {:error, :token_expired} ->
            verify_live_refresh_user(session, token)

          {:error, _reason} ->
            :error
        end

      _ ->
        :error
    end
  end

  defp verify_live_refresh_user(session, expired_access_token) do
    with refresh_token when is_binary(refresh_token) and refresh_token != "" <-
           session[@user_refresh_token_key],
         {:ok, user, refresh_claims} <- Guardian.verify_token(refresh_token, token_type: "refresh"),
         expired_claims = peek_token_claims(expired_access_token),
         true <- matching_session_subject?(expired_claims, refresh_claims),
         true <- live_session_within_timeouts?(session, refresh_claims, expired_claims),
         :allow <- session_rule(session[@identity_claims_key], user) do
      {:ok, user}
    else
      _ -> :error
    end
  end

  defp live_session_within_timeouts?(session, started_claims, last_active_claims) do
    now = System.system_time(:second)
    idle_timeout_seconds = session_idle_timeout_seconds()
    absolute_timeout_seconds = Guardian.session_absolute_timeout_seconds()

    session_started_at =
      live_session_timestamp(
        session["session_started_at"] || session[:session_started_at],
        started_claims
      )

    last_active_at =
      live_session_timestamp(
        session[@last_active_key],
        last_active_claims
      )

    now - session_started_at < absolute_timeout_seconds and
      now - last_active_at < idle_timeout_seconds
  end

  defp live_session_timestamp(value, fallback_claims) do
    case parse_session_timestamp(value) do
      {:ok, ts, _} -> ts
      :missing -> claim_issued_at(fallback_claims)
    end
  end
end
