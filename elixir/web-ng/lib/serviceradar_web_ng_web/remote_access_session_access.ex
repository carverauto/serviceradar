defmodule ServiceRadarWebNGWeb.RemoteAccessSessionAccess do
  @moduledoc """
  Reads the remote-access session that a request names, for the caller who may see it.

  A caller may see a session they requested, if they hold the permission for its
  protocol. Every other id gives `{:error, :not_found}`: one that matches no session,
  one of another user's session, and one of a session whose protocol the caller has no
  permission for. A caller the session read policy refuses, because they hold no protocol
  permission at all, may see no session, so every id is `{:error, :not_found}` for them too.
  An endpoint calls `fetch/2` before it looks at anything else about the session, so its
  answer does not tell these cases apart.
  """

  alias Ash.Error.Forbidden
  alias ServiceRadar.Ash.Errors
  alias ServiceRadar.Edge.RemoteAccessSession
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.RBAC

  @spec fetch(String.t(), Scope.t()) :: {:ok, RemoteAccessSession.t()} | {:error, term()}
  def fetch(session_id, scope) do
    case session_fetcher().(session_id, scope: scope) do
      {:ok, %RemoteAccessSession{} = session} ->
        if visible?(session, scope), do: {:ok, session}, else: {:error, :not_found}

      {:ok, nil} ->
        {:error, :not_found}

      {:error, error} ->
        if Errors.not_found?(error) or read_policy_refused?(error),
          do: {:error, :not_found},
          else: {:error, error}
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

  defp permission(:rdp), do: "devices.remote_access.rdp.open"
  defp permission(:app), do: "devices.remote_access.app.open"
  defp permission(:tcp), do: "devices.remote_access.tcp.open"
  defp permission(_protocol), do: "devices.remote_access.ssh.open"

  defp read_policy_refused?(%Forbidden{errors: [_ | _] = errors}),
    do: Enum.all?(errors, &match?(%Forbidden.Policy{}, &1))

  defp read_policy_refused?(_error), do: false

  defp session_fetcher do
    Application.get_env(
      :serviceradar_web_ng,
      :remote_access_session_fetcher,
      fn session_id, opts -> RemoteAccessSession.get_by_id(session_id, opts) end
    )
  end
end
