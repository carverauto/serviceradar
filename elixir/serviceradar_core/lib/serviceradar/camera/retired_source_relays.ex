defmodule ServiceRadar.Camera.RetiredSourceRelays do
  @moduledoc """
  Force-closes the live relay sessions of retired camera sources.

  A retired camera must leave every live view. `ServiceRadar.Camera.Lifecycle.remove/2`
  closes the removed camera's relays at once; a device deletion retires its
  cameras from a database trigger, so `ServiceRadar.Camera.RelaySessionReaper`
  closes what remains on its next run. Each close goes through
  `RelaySessionManager.request_close/2` with `force: true`, so the agent is told
  to stop pulling the stream and every consumer is released.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Camera.RelaySessionManager

  require Logger

  @close_reason "camera retired"

  @type result :: %{closed: non_neg_integer(), failed: non_neg_integer()}

  @doc """
  Closes the live relays of one retired source. Failures are logged and left to
  the reaper, so this always returns `:ok`.
  """
  @spec close_for_source(String.t(), keyword()) :: :ok
  def close_for_source(source_id, opts \\ []) do
    _ = close(Keyword.put(opts, :camera_source_id, source_id))
    :ok
  end

  @doc """
  Closes the live relays of every retired source, up to `:batch_size` sessions.

  `opts`: `:actor` (default a system actor), `:batch_size`, `:camera_source_id`
  and `:dispatch_close`, which `RelaySessionManager.request_close/2` uses to send
  the stop command.
  """
  @spec close(keyword()) :: {:ok, result()} | {:error, term()}
  def close(opts \\ []) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:camera_retired_source_relays))

    read_opts = maybe_limit([actor: actor], Keyword.get(opts, :batch_size))

    case RelaySession.list_live_for_retired_sources(
           Keyword.get(opts, :camera_source_id),
           read_opts
         ) do
      {:ok, sessions} ->
        close_opts =
          opts
          |> Keyword.take([:dispatch_close])
          |> Keyword.merge(actor: actor, force: true, reason: @close_reason)

        {:ok, Enum.reduce(sessions, %{closed: 0, failed: 0}, &close_one(&1, &2, close_opts))}

      {:error, reason} = error ->
        Logger.warning("Listing relays of retired camera sources failed", reason: inspect(reason))
        error
    end
  end

  defp close_one(session, acc, close_opts) do
    case RelaySessionManager.request_close(session, close_opts) do
      {:ok, _session} ->
        Map.update!(acc, :closed, &(&1 + 1))

      {:error, reason} ->
        Logger.warning("Closing a relay of a retired camera source failed",
          relay_session_id: session.id,
          camera_source_id: session.camera_source_id,
          reason: inspect(reason)
        )

        Map.update!(acc, :failed, &(&1 + 1))
    end
  end

  defp maybe_limit(opts, nil), do: opts
  defp maybe_limit(opts, limit), do: Keyword.put(opts, :query, limit: limit)
end
