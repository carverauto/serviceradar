defmodule ServiceRadarWebNGWeb.RemoteAccessSessionAccess do
  @moduledoc """
  Reads the remote-access session that a request names, for the caller who may see it.

  A caller may see a session they requested, if they hold the permission for its
  protocol. Every other id gives `{:error, :not_found}`: one that matches no session,
  one of another user's session, and one of a session whose protocol the caller has no
  permission for. An endpoint calls `fetch/2` before it looks at anything else about the session, so its
  answer does not tell these cases apart.

  `protocol_permission?/1` mirrors the read policies of `RemoteAccessSession` and
  `RemoteAccessRecording`, which accept the SSH or the RDP open permission. A caller who
  holds neither can see no session and no recording, so `fetch/2` answers
  `{:error, :not_found}` for them without reading.
  """

  alias ServiceRadar.Ash.Errors
  alias ServiceRadar.Edge.RemoteAccessSession
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.RBAC

  @ssh_open_permission "devices.remote_access.ssh.open"
  @rdp_open_permission "devices.remote_access.rdp.open"
  @protocol_permissions [@ssh_open_permission, @rdp_open_permission]

  @spec protocol_permission?(Scope.t() | nil) :: boolean()
  def protocol_permission?(scope), do: RBAC.can_any?(scope, @protocol_permissions)

  @spec fetch(String.t(), Scope.t()) :: {:ok, RemoteAccessSession.t()} | {:error, term()}
  def fetch(session_id, scope) do
    if protocol_permission?(scope), do: read(session_id, scope), else: {:error, :not_found}
  end

  defp read(session_id, scope) do
    case session_fetcher().(session_id, scope: scope) do
      {:ok, %RemoteAccessSession{} = session} ->
        if visible?(session, scope), do: {:ok, session}, else: {:error, :not_found}

      {:ok, nil} ->
        {:error, :not_found}

      {:error, error} ->
        if Errors.not_found?(error), do: {:error, :not_found}, else: {:error, error}
    end
  end

  defp visible?(session, scope) do
    requested_by?(session, scope) and RBAC.can?(scope, permission(session.protocol))
  end

  defp requested_by?(%RemoteAccessSession{requested_by: owner_id}, %Scope{user: %{id: user_id}})
       when not is_nil(owner_id) and not is_nil(user_id) do
    to_string(owner_id) == to_string(user_id)
  end

  defp requested_by?(_session, _scope), do: false

  defp permission(:rdp), do: @rdp_open_permission
  defp permission(:app), do: "devices.remote_access.app.open"
  defp permission(:tcp), do: "devices.remote_access.tcp.open"
  defp permission(_protocol), do: @ssh_open_permission

  defp session_fetcher do
    Application.get_env(
      :serviceradar_web_ng,
      :remote_access_session_fetcher,
      fn session_id, opts -> RemoteAccessSession.get_by_id(session_id, opts) end
    )
  end
end
