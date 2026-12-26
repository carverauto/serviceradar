defmodule ServiceRadarWebNGWeb.Api.UserSessionAuth do
  @moduledoc false

  import Plug.Conn

  alias ServiceRadarWebNG.Accounts
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.OAuth.IdP

  @doc """
  Checks whether the current interactive request satisfies sudo mode (`Accounts.sudo_mode?/2`).

  Browser sessions require a fresh `"sudo_authenticated_at"` timestamp in the
  Phoenix session cookie. Direct `typ: "access"` bearer requests without a
  session cookie check the token's `iat` timestamp against the same sudo window.
  """
  @spec sudo_authenticated?(Plug.Conn.t()) :: boolean()
  def sudo_authenticated?(%Plug.Conn{assigns: %{current_scope: %Scope{user: %{id: _} = user}}} = conn) do
    case get_session_safe(conn, "sudo_authenticated_at") do
      sudo_at when is_integer(sudo_at) ->
        Accounts.sudo_mode?(user, DateTime.from_unix!(sudo_at))

      _ ->
        session_token = get_session_safe(conn, "user_token")
        sign_in_iat = get_in(conn.assigns, [:sign_in, :issued_at])

        if is_nil(session_token) and is_integer(sign_in_iat) do
          Accounts.sudo_mode?(user, DateTime.from_unix!(sign_in_iat))
        else
          false
        end
    end
  end

  def sudo_authenticated?(_conn), do: false

  @doc """
  Extracts `ServiceRadarWebNG.OAuth.IdP` session metadata from the connection,
  falling back to `conn.assigns[:sign_in][:issued_at]` for bearer `typ: "access"`
  requests so `SessionApproval.run/4` still enforces token revocation timestamps.
  """
  @spec idp_from_conn(Plug.Conn.t()) :: map()
  def idp_from_conn(%Plug.Conn{} = conn) do
    idp =
      if is_binary(get_session_safe(conn, "user_token")) do
        IdP.from_conn(conn)
      else
        %{
          auth_method: get_in(conn.assigns, [:sign_in, :auth_method]) || :password,
          idp_iss: nil,
          idp_sid: nil,
          idp_refresh_token: nil,
          session_issued_at: nil
        }
      end

    case idp[:session_issued_at] do
      nil -> Map.put(idp, :session_issued_at, get_in(conn.assigns, [:sign_in, :issued_at]))
      _ -> idp
    end
  end

  @doc """
  Returns an actor map suitable for Ash calls that also inspect `actor.permissions`.
  """
  @spec actor_with_permissions(Scope.t()) :: map() | nil
  def actor_with_permissions(%Scope{user: %{} = user, permissions: %MapSet{} = permissions}) do
    Map.put(user, :permissions, permissions)
  end

  def actor_with_permissions(%Scope{user: %{} = user}), do: user
  def actor_with_permissions(_scope), do: nil

  @doc """
  Casts a UUID path/body parameter, returning `{:ok, uuid}` or `{:error, :invalid_uuid}`.
  """
  @spec cast_uuid(term()) :: {:ok, String.t()} | {:error, :invalid_uuid}
  def cast_uuid(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_uuid}
    end
  end

  def cast_uuid(_value), do: {:error, :invalid_uuid}

  @doc """
  Formats a DateTime as canonical ISO-8601 UTC for JSON API responses.
  """
  @spec format_datetime(DateTime.t() | nil) :: String.t() | nil
  def format_datetime(nil), do: nil
  def format_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp get_session_safe(conn, key) do
    if session_fetched?(conn), do: get_session(conn, key)
  end

  defp session_fetched?(%Plug.Conn{private: %{plug_session: _}}), do: true
  defp session_fetched?(_conn), do: false
end
