defmodule ServiceRadarWebNGWeb.StreamSignIn do
  @moduledoc """
  The sign-in behind a WebSocket stream, such as a console or a camera.

  The request that opens a stream is authenticated once, but the stream goes on.
  So it asks about its sign-in when it opens and on every message that tells the
  user's sockets to disconnect (see `ServiceRadarWebNG.Auth.UserSockets`). It
  subscribes before it asks the first time, so nothing that ends the sign-in
  between the request and the stream is missed.

  What authenticates a request notes the sign-in with `put_session/3` or
  `put_token/2`. A gateway signs in each request anew and an API key is no
  sign-in, so a request without a note has nothing to ask about.
  """

  import Plug.Conn, only: [assign: 3]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.TokenRevocation
  alias ServiceRadarWebNG.Auth.UserSockets
  alias ServiceRadarWebNG.OAuth.IdP
  alias ServiceRadarWebNG.OAuth.SignInRule

  @actor SystemActor.system(:stream_sign_in)

  @typedoc """
  Asks whether the sign-in still holds. `:unavailable` means that it could not be read.
  """
  @type check :: (-> :ok | {:error, :ended | :unavailable})

  @doc "Notes that a browser session with these token and identity claims authenticated the request."
  @spec put_session(Plug.Conn.t(), map(), map()) :: Plug.Conn.t()
  def put_session(conn, claims, identity_claims), do: put(conn, claims, IdP.auth_method(identity_claims))

  @doc "Notes that a bearer token with these claims authenticated the request."
  @spec put_token(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def put_token(conn, claims), do: put(conn, claims, IdP.auth_method(claims))

  @doc "The check for a stream that `user_id` opens with the request."
  @spec check(Plug.Conn.t(), term()) :: check()
  def check(conn, user_id) do
    sign_in = conn.assigns[:sign_in]
    fn -> current(user_id, sign_in) end
  end

  @doc "Follows the user's sign-ins from the calling stream and asks for the first time."
  @spec open(term(), check()) :: :ok | {:error, {pos_integer(), String.t()}}
  def open(user_id, check) do
    :ok = UserSockets.subscribe(user_id)

    case check.() do
      :ok -> :ok
      {:error, :ended} -> {:error, {1008, "sign-in ended"}}
      {:error, :unavailable} -> {:error, {1011, "sign-in could not be checked"}}
    end
  end

  @doc """
  Whether a disconnect message ends the stream.

  A sign-in that cannot be read now ends nothing.
  """
  @spec ended?(Phoenix.Socket.Broadcast.t(), check()) :: boolean()
  def ended?(message, check), do: UserSockets.all_ended?(message) or check.() == {:error, :ended}

  defp put(conn, claims, auth_method) do
    assign(conn, :sign_in, %{
      auth_method: auth_method,
      issued_at: claims["iat"],
      grant_id: claims["grant_id"]
    })
  end

  defp current(_user_id, nil), do: :ok

  defp current(user_id, sign_in) do
    case TokenRevocation.check_user_revoked(user_id, sign_in.issued_at) do
      :ok -> permitted(user_id, sign_in)
      {:error, :user_revoked} -> {:error, :ended}
      {:error, :revocation_unavailable} -> {:error, :unavailable}
    end
  end

  defp permitted(user_id, %{grant_id: grant_id}) when is_binary(grant_id) do
    case McpOAuthGrant.get_by_id(grant_id, actor: @actor, not_found_error?: false) do
      {:ok, %McpOAuthGrant{revoked_at: nil} = grant} -> decide(user_id, grant, &SignInRule.grant(grant, &1, &2))
      {:ok, _revoked_or_missing} -> {:error, :ended}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp permitted(user_id, %{auth_method: method} = sign_in) when method in [:password, :passkey],
    do: decide(user_id, sign_in, &SignInRule.session(sign_in, &1, &2))

  defp permitted(_user_id, _sign_in), do: :ok

  defp decide(user_id, subject, rule) do
    settings = SignInRule.settings(subject)

    case User.get_by_id(user_id, actor: @actor, not_found_error?: false) do
      {:ok, %User{status: :active} = user} -> if rule.(user, settings) == :deny, do: {:error, :ended}, else: :ok
      {:ok, _inactive_or_missing} -> {:error, :ended}
      {:error, _reason} -> {:error, :unavailable}
    end
  end
end
