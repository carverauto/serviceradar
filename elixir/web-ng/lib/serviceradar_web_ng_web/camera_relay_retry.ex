defmodule ServiceRadarWebNGWeb.CameraRelayRetry do
  @moduledoc """
  Decides whether a live tile that lost its relay, or was refused one, asks for
  another, and when.

  A relay can end while its camera is still there to be watched: its lease ran
  out, the agent lost its gateway, an upload failed. A new relay gets past those.
  It does not get past a camera that was removed or refuses its credentials, and
  a relay somebody closed must stay closed, so only reasons known to be passing
  are retried.

  Attempts are spaced further apart as they fail, and stop after
  `@max_attempts`. A relay that then lasts `@stable_seconds` starts the count
  again; one that ends sooner is another failure of the same outage. After the
  last attempt the tile stops until its agent comes back (`renew/2`).
  """

  @enforce_keys [:session_id, :attempts, :due_at]
  defstruct [:session_id, :attempts, :due_at]

  @typedoc """
  `session_id` is the ended session being replaced, `nil` when no relay opened.
  `due_at` is `nil` once the attempts are used up.
  """
  @type t :: %__MODULE__{session_id: String.t() | nil, attempts: non_neg_integer(), due_at: integer() | nil}

  # The last delay repeats, which makes the whole run about 18 minutes long.
  @delays_seconds [10, 15, 30, 60]
  @max_attempts 20
  @stable_seconds 120

  @ended_statuses [:closed, :failed, "closed", "failed"]

  # Written by core, core-elx and the agent (go/pkg/agent/camera_relay.go).
  @passing_close_reasons [
    "relay lease expired",
    "relay media pipeline stopped",
    "relay session failed",
    "media ingress closed",
    "upstream relay drain",
    "camera relay upload failed",
    "camera relay drain acknowledged",
    "camera relay cancelled",
    "camera relay completed",
    "camera relay source completed",
    "camera relay source eof",
    "camera relay source failed",
    "source_start_failed"
  ]

  # Failure classes of ServiceRadar.Camera.RelaySourceFailure that need somebody to
  # change the camera, its credentials or the agent.
  @final_failure_classes ~w(
    agent_upgrade_required
    authentication_failed
    invalid_source_config
    no_video_track
    not_found
    source_not_found
    source_resolver_missing
    source_resolver_unsupported
    tls_certificate_invalid
    unsupported_codec
  )

  @doc "Whether the relay session, or its snapshot, ended for a reason a new relay can get past."
  @spec retryable?(map()) :: boolean()
  def retryable?(%{status: status} = session) when status in @ended_statuses do
    close_reason = normalize(Map.get(session, :close_reason))
    failure_reason = normalize(Map.get(session, :failure_reason))

    not final_failure?(session) and
      (close_reason in @passing_close_reasons or (close_reason == "" and failure_reason != ""))
  end

  def retryable?(_session), do: false

  @doc "Whether the relay session failed because of the camera's setup or credentials."
  @spec final_failure?(map() | nil) :: boolean()
  def final_failure?(%{status: status} = session) when status in @ended_statuses,
    do: session |> Map.get(:failure_reason) |> normalize() |> failure_class() |> Kernel.in(@final_failure_classes)

  def final_failure?(_session), do: false

  @doc "The retry of a tile whose first request for a relay was refused at `now`."
  @spec refused(integer()) :: t()
  def refused(now), do: %__MODULE__{session_id: nil, attempts: 0, due_at: now + delay(0)}

  @doc "A fresh count for the tile showing `session`, due at once: what refused it has changed."
  @spec renew(map() | nil, integer()) :: t()
  def renew(session, now), do: %__MODULE__{session_id: session && session.id, attempts: 0, due_at: now}

  @doc "The retry of a tile that used up its attempts."
  @spec stopped() :: t()
  def stopped, do: %__MODULE__{session_id: nil, attempts: @max_attempts, due_at: nil}

  @doc """
  What a tile showing the ended `session`, or none, does at `now` (monotonic seconds):
  `{:open, retry}` to ask for a relay, `{:wait, retry}` until a later refresh, or
  `:give_up`. `retry` is kept on the tile and passed back in.
  """
  @spec next(t() | nil, map() | nil, integer()) :: {:open, t()} | {:wait, t()} | :give_up
  def next(retry, session, now) do
    retry = follow(retry, session, now)

    cond do
      is_nil(retry.due_at) or (retry.attempts >= @max_attempts and now >= retry.due_at) -> :give_up
      now < retry.due_at -> {:wait, retry}
      true -> {:open, %{retry | attempts: retry.attempts + 1, due_at: now + delay(retry.attempts)}}
    end
  end

  defp follow(nil, session, now), do: first(session, now)
  defp follow(retry, nil, _now), do: retry
  defp follow(%__MODULE__{session_id: id} = retry, %{id: id}, _now), do: retry

  defp follow(retry, session, now) do
    if stable?(session), do: first(session, now), else: %{retry | session_id: session.id}
  end

  defp first(session, now), do: %__MODULE__{session_id: session.id, attempts: 0, due_at: now}

  defp stable?(%{activated_at: %DateTime{} = activated_at, closed_at: %DateTime{} = closed_at}),
    do: DateTime.diff(closed_at, activated_at) >= @stable_seconds

  defp stable?(_session), do: false

  defp delay(attempts), do: Enum.at(@delays_seconds, attempts, List.last(@delays_seconds))

  defp failure_class(reason), do: reason |> String.split(":", parts: 2) |> hd() |> String.trim()

  defp normalize(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize(_value), do: ""
end
