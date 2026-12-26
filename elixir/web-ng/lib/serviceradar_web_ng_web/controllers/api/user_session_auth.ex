defmodule ServiceRadarWebNGWeb.Api.UserSessionAuth do
  @moduledoc false

  import Plug.Conn

  alias ServiceRadarWebNG.Accounts
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.Guardian

  @doc """
  Checks whether the current interactive request satisfies sudo mode (`Accounts.sudo_mode?/2`).

  Sudo mode requires the request's browser session to belong to the
  authenticated user and to hold a fresh `"sudo_authenticated_at"`
  reauthentication timestamp.
  """
  @spec sudo_authenticated?(Plug.Conn.t()) :: boolean()
  def sudo_authenticated?(%Plug.Conn{assigns: %{current_scope: %Scope{user: %{id: id} = user}}} = conn) do
    with true <- session_user?(conn, id),
         sudo_at when is_integer(sudo_at) <- get_session_safe(conn, "sudo_authenticated_at") do
      Accounts.sudo_mode?(user, DateTime.from_unix!(sudo_at))
    else
      _ -> false
    end
  end

  def sudo_authenticated?(_conn), do: false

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
  Casts a textual UUID path/body parameter, returning `{:ok, uuid}` or `{:error, :invalid_uuid}`.
  """
  @spec cast_uuid(term()) :: {:ok, String.t()} | {:error, :invalid_uuid}
  def cast_uuid(value) when is_binary(value) and byte_size(value) == 36 do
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

  defp session_user?(conn, user_id) do
    with token when is_binary(token) <- get_session_safe(conn, "user_token"),
         %{claims: %{"sub" => sub}} when is_binary(sub) <- Guardian.peek(token) do
      Plug.Crypto.secure_compare(sub, "user:#{user_id}")
    else
      _ -> false
    end
  end

  defp get_session_safe(conn, key) do
    if session_fetched?(conn), do: get_session(conn, key)
  end

  defp session_fetched?(%Plug.Conn{private: %{plug_session: _}}), do: true
  defp session_fetched?(_conn), do: false
end
