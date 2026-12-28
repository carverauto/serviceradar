defmodule ServiceRadar.Edge.DirectLeafScope do
  @moduledoc """
  Builds the least-privilege subject contract for a direct OTEL leaf output.

  The scope is deliberately derived from the add-on configuration rather than
  accepting a broad `events.>` permission. The leaf authorization renderer and
  identity issuer use this value to authorize one assignment's publish,
  JetStream stream-management, and request/ack subjects.
  """

  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  @default_subject "events.otlp"
  @default_stream "events"

  @type scope :: %{
          required(String.t()) => String.t() | [String.t()]
        }

  @spec build(map()) :: {:ok, scope()} | {:error, atom()}
  def build(params) when is_map(params) do
    with nats when is_map(nats) <- map_value(params, :nats),
         {:ok, subject, logs_subject} <-
           subjects(map_value(nats, :subject), map_value(nats, :logs_subject)),
         stream when stream == @default_stream <- map_value(nats, :stream) || @default_stream do
      {:ok,
       %{
         "version" => "serviceradar.edge_direct_leaf_scope.v1",
         "stream" => stream,
         "publish" => [
           "#{subject}.traces.>",
           "#{subject}.metrics.>",
           logs_subject,
           "$JS.API.STREAM.INFO.#{stream}",
           "$JS.API.STREAM.CREATE.#{stream}",
           "$JS.API.STREAM.UPDATE.#{stream}"
         ],
         "subscribe" => [
           "_INBOX.>",
           "$JS.ACK.#{stream}.>"
         ]
       }}
    else
      _ -> {:error, :invalid_subject_scope}
    end
  end

  def build(_params), do: {:error, :invalid_subject_scope}

  @doc "Returns true when a concrete subject is covered by a scoped pattern."
  @spec subject_within_scope?(String.t(), String.t()) :: boolean()
  def subject_within_scope?(subject, pattern) when is_binary(subject) and is_binary(pattern) do
    subject_tokens = String.split(subject, ".")
    pattern_tokens = String.split(pattern, ".")
    match_tokens?(subject_tokens, pattern_tokens)
  end

  def subject_within_scope?(_subject, _pattern), do: false

  defp match_tokens?([], []), do: true
  defp match_tokens?([_ | _], []), do: false
  defp match_tokens?([], [_ | _]), do: false
  defp match_tokens?(_subject, [">"]), do: true

  defp match_tokens?([_subject | subject_rest], ["*" | pattern_rest]),
    do: match_tokens?(subject_rest, pattern_rest)

  defp match_tokens?([subject | subject_rest], [subject | pattern_rest]),
    do: match_tokens?(subject_rest, pattern_rest)

  defp match_tokens?(_subject, _pattern), do: false

  def competing_subjects do
    streams = Config.load().streams ++ Config.load_flow().streams

    sources =
      for stream <- streams,
          Config.jetstream_stream_name(stream) != "events" or
            stream.name not in ["EVENTS", "LOGS"],
          pattern <- consumer_patterns(stream),
          do: pattern

    writer = [
      StateStreamSpec.state_stream_config(),
      StateStreamSpec.dlq_stream_config(),
      StateStreamSpec.alert_candidates_stream_config(),
      StateStreamSpec.snmp_traps_stream_config(),
      StateStreamSpec.health_stream_config(1)
    ]

    sources ++ Enum.flat_map(writer, & &1.subjects)
  end

  defp consumer_patterns(%{name: name, subject: subject}) when name in ["PDNS_OCSF", "FALCO"],
    do: [subject, "#{subject}.v1.>"]

  defp consumer_patterns(stream), do: [stream.subject]

  def available?(name, patterns) do
    valid_subject_name?(name) and not Enum.any?(patterns, &subject_within_scope?(name, &1))
  end

  def custom_signals("otel"), do: []

  def custom_signals(prefix),
    do: for(suffix <- ~w(traces.raw metrics.raw metrics.derived), do: "#{prefix}.#{suffix}")

  def subjects(prefix, explicit, patterns \\ competing_subjects()) do
    subject = prefix || @default_subject

    with true <-
           is_binary(subject) and Enum.all?(custom_signals(subject), &available?(&1, patterns)),
         logs = explicit || default_logs_subject(subject),
         true <- available?(logs, patterns) do
      {:ok, subject, logs}
    else
      _ -> {:error, :invalid_subject_scope}
    end
  end

  defp default_logs_subject("otel"), do: "logs.otel"
  defp default_logs_subject(subject), do: "#{subject}.logs"

  def partitioned?(name),
    do: Regex.match?(~r/\A(?:logs|events)\.v1\.b(?:0[0-9]{2}|1[01][0-9]|12[0-7])\./, name)

  def valid_subject_name?(value) when is_binary(value) do
    not Regex.match?(
      ~r/\Aevents\.(?:v1\.b[0-9]{3}\.)?(?:analytics|flow|ocsf|syslog|snmp)(?:\.|\z)/,
      value
    ) and
      not Regex.match?(~r/\Abmp\.events(?:\.|\z)/, value) and
      not Regex.match?(~r/\Alogs\.(?:v1\.b[0-9]{3}\.)?normalized\./, value) and
      (not Regex.match?(~r/\A(?:logs|events)\.v1\.b[0-9]{3}(?:\.|\z)/, value) or
         partitioned?(value)) and
      Enum.all?(String.split(value, "."), &valid_subject_token?/1)
  end

  def valid_subject_name?(_value), do: false

  defp valid_subject_token?(token), do: Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, token)

  defp map_value(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
end
