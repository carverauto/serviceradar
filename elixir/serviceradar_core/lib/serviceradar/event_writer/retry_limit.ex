defmodule ServiceRadar.EventWriter.RetryLimit do
  @moduledoc """
  Decides when EventWriter gives up on a message that keeps failing for a reason of its own.

  The limit is the stream's `max_deliver`, or none when that is `-1`. It counts failures, from
  `ServiceRadar.EventWriter.FailureLog`, and not deliveries: the broker's count also holds
  deliveries that waited out a store outage and deliveries the producer returned unread.
  """

  alias ServiceRadar.EventWriter.FailureLog

  @doc "Whether the message's stream has a limit."
  @spec limited?(map()) :: boolean()
  def limited?(%{metadata: %{max_deliver: limit}}) when is_integer(limit) and limit > 0, do: true
  def limited?(_message), do: false

  @doc "Whether one more failure of `message` reaches its limit."
  @spec last_attempt?(map()) :: boolean()
  def last_attempt?(message) do
    case key(message) do
      {:ok, key} -> reached?(message, FailureLog.count(key) + 1)
      :error -> false
    end
  end

  @doc "Counts a failure of `message` and returns whether it reached the limit."
  @spec reached_by_failure?(map()) :: boolean()
  def reached_by_failure?(message) do
    case key(message) do
      {:ok, key} -> reached?(message, FailureLog.note(key, System.system_time(:millisecond)))
      :error -> false
    end
  end

  @doc "Drops what is recorded about a message that will not be delivered again."
  @spec forget(map()) :: :ok
  def forget(message) do
    with {:ok, key} <- key(message), do: FailureLog.forget(key)
    :ok
  end

  defp reached?(message, failures),
    do: limited?(message) and failures >= message.metadata.max_deliver

  defp key(%{metadata: %{jetstream_ack: %{stream: stream, stream_sequence: sequence}}}),
    do: {:ok, {stream, sequence}}

  defp key(_message), do: :error
end
