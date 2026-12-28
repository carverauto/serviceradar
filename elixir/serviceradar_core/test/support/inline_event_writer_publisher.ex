defmodule ServiceRadar.TestSupport.InlineEventWriterPublisher do
  @moduledoc """
  Test stand-in for `ServiceRadar.NATS.JetStreamPublish`.

  Hands each published message to the EventWriter processor whose configured
  stream captures its subject, as the pipeline would after the JetStream hop, and
  fails as the broker does when no stream does, so a test observes
  the stored rows the production path produces. The message carries the same
  `Nats-Msg-Id` header, so processors derive the same stable ids.

  It keeps the production contract between the two sides: once published, a
  message is the pipeline's to deliver, so `publish/3` returns `:ok`, and a
  batch the processor fails is delivered again, up to the stream's
  `max_deliver`, exactly as JetStream redelivers it.
  """

  alias ServiceRadar.EventWriter.Config

  require Logger

  @max_deliver 5

  @spec publish(String.t(), binary(), keyword()) :: :ok | {:error, term()}
  def publish(subject, body, opts) do
    with {:ok, processor} <- processor_for(subject) do
      message = %{
        data: body,
        metadata: %{
          subject: subject,
          headers: headers(opts),
          received_at: DateTime.utc_now()
        }
      }

      deliver(processor, message, 1)
    end
  end

  defp deliver(processor, message, delivery) do
    case processor.process_batch([message]) do
      {:ok, _count} ->
        :ok

      {:error, reason} when delivery < @max_deliver ->
        Logger.debug("Inline EventWriter redelivery", reason: inspect(reason), delivery: delivery)
        deliver(processor, message, delivery + 1)

      {:error, reason} ->
        Logger.warning(
          "Inline EventWriter gave up after max_deliver on #{message.metadata.subject}: " <>
            inspect(reason)
        )

        :ok
    end
  end

  @doc "The name of the configured EventWriter stream that captures `subject`."
  @spec stream_name_for(String.t()) :: {:ok, String.t()} | {:error, :no_responders}
  def stream_name_for(subject) do
    case stream_for(subject) do
      nil -> {:error, :no_responders}
      stream -> {:ok, stream.name}
    end
  end

  @doc "The processor of the configured EventWriter stream that captures `subject`."
  @spec processor_for(String.t()) :: {:ok, module()} | {:error, :no_responders}
  def processor_for(subject) do
    case stream_for(subject) do
      nil -> {:error, :no_responders}
      %{processor: processor} when not is_nil(processor) -> {:ok, processor}
      _ -> {:error, :no_responders}
    end
  end

  defp stream_for(subject) do
    tokens = String.split(subject, ".")

    Enum.find(
      Config.load().streams ++ Config.load_flow().streams,
      &captures?(String.split(&1.subject, "."), tokens)
    )
  end

  defp captures?([">"], [_ | _]), do: true
  defp captures?(["*" | filter], [_ | tokens]), do: captures?(filter, tokens)
  defp captures?([token | filter], [token | tokens]), do: captures?(filter, tokens)
  defp captures?(filter, tokens), do: filter == [] and tokens == []

  defp headers(opts) do
    case Keyword.get(opts, :msg_id) do
      id when is_binary(id) and id != "" -> [{"Nats-Msg-Id", id}]
      _ -> []
    end
  end
end
