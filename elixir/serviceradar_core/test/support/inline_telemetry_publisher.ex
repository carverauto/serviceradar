defmodule ServiceRadar.TestSupport.InlineTelemetryPublisher do
  @moduledoc """
  Test stand-in for `ServiceRadar.NATS.JetStreamPublish`.

  Routes events and metrics through the Rust row fixture. Tests that exercise
  Core side effects in a database sandbox call their handlers synchronously.
  Keep that test routing out of the shipped JetStream declarations.
  """

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.Processors
  alias ServiceRadar.TestSupport.TelemetryRows

  require Logger

  @max_deliver 5
  @sandbox_handlers %{
    "ANALYTICS_PREDICTIONS" => Processors.AnalyticsSignals,
    "ANALYTICS_INVENTORY" => Processors.AnalyticsSignals,
    "SIEM_CAUSAL" => Processors.AnalyticsSignals,
    "LOGS" => Processors.Logs,
    "EDGE_RECORD" => Processors.EdgeRecord,
    "EDGE_RECORD_AUDIT" => Processors.EdgeRecord,
    "EDGE_RECORD_RECOVERY" => Processors.EdgeRecord,
    "MTR_RESULTS" => Processors.Mtr,
    "ROUTING_TELEMETRY" => Processors.RoutingTelemetry,
    "EXPOSURE_TRANSITIONS" => Processors.ExposureTransitions,
    "EXPOSURE_DIMENSIONS" => Processors.ExposureDimensions,
    "EXPOSURE_RECOVERY" => Processors.ExposureSnapshots
  }

  @spec publish(String.t(), binary(), keyword()) :: :ok | {:error, term()}
  def publish(subject, body, opts) do
    case stream_for(subject) do
      %{name: name} when name in ["EVENTS", "METRICS"] ->
        TelemetryRows.publish(name, subject, body, opts)

      %{name: name} when is_map_key(@sandbox_handlers, name) ->
        message = %{
          data: body,
          metadata: %{
            subject: subject,
            headers: headers(opts),
            received_at: DateTime.utc_now()
          }
        }

        deliver(Map.fetch!(@sandbox_handlers, name), message, 1)

      _ ->
        {:error, :no_responders}
    end
  end

  defp deliver(processor, message, delivery) do
    case processor.process_batch([message]) do
      {:ok, _count} ->
        :ok

      {:error, reason} when delivery < @max_deliver ->
        Logger.debug("Inline delivery redelivery", reason: inspect(reason), delivery: delivery)
        deliver(processor, message, delivery + 1)

      {:error, reason} ->
        Logger.warning(
          "Inline delivery gave up after max_deliver on #{message.metadata.subject}: " <>
            inspect(reason)
        )

        :ok
    end
  end

  @doc "The name of the configured JetStream stream that captures `subject`."
  @spec stream_name_for(String.t()) :: {:ok, String.t()} | {:error, :no_responders}
  def stream_name_for(subject) do
    case stream_for(subject) do
      nil -> {:error, :no_responders}
      stream -> {:ok, stream.name}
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
