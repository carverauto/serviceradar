defmodule ServiceRadar.TelemetryWriter.StateStreamSpec.Durables do
  @moduledoc false

  alias ServiceRadar.TelemetryWriter.OtlpLogSubjects
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  @ordered ~w(EVENTS PDNS_OCSF FALCO LOGS SIEM_CAUSAL METRICS TRIVY
              ARANCINI_CAUSAL ARANCINI_PEERS ANALYTICS_PREDICTIONS ANALYTICS_INVENTORY MQTT_EVENTS)

  def writer_durables(cutover_open) do
    config = ServiceRadar.EventWriter.ConsumerReconciler.default_config()

    shared =
      for stream <- config.streams,
          stream.name not in @ordered,
          stream.name != "EDGE_RECORD_DLQ",
          cutover_open or stream.name not in ~w(EDGE_RECORD EDGE_RECORD_RECOVERY) do
        ServiceRadar.EventWriter.ConsumerSetup.durable_name(config, stream)
      end

    if cutover_open do
      ordered =
        ordered_specs(config.streams, []) ++ StateStreamSpec.all_snmp_traps_durable_specs()

      shared ++ Enum.map(ordered, & &1.durable_name)
    else
      shared
    end
  end

  def ordered_specs(opts), do: ordered_specs(ServiceRadar.EventWriter.Config.load().streams, opts)

  defp ordered_specs(streams, opts) do
    subjects =
      opts
      |> Keyword.get_lazy(:otlp_subjects, &OtlpLogSubjects.configured/0)
      |> OtlpLogSubjects.filters()

    for source <- streams,
        source.name in @ordered,
        spec <- StateStreamSpec.all_snmp_traps_durable_specs(opts) do
      token = StateStreamSpec.block_token(spec.block)
      family = String.downcase(source.name)
      suffix = String.replace(family, "_", "-")

      prefix =
        if family == "logs", do: "logs", else: String.replace_suffix(source.subject, ".>", "")

      tail = if prefix == "arancini.updates", do: "*.*.>", else: ">"
      partitioned = "#{prefix}.v1.#{token}.#{tail}"

      filters =
        cond do
          spec.block != 0 -> partitioned
          prefix == source.subject -> [source.subject, partitioned]
          true -> [partitioned | legacy_filters(prefix, subjects)]
        end

      %{
        spec
        | stream: source.stream_name,
          family: family,
          durable_name: "serviceradar-event-writer-#{suffix}-#{token}",
          filter_subject: filters
      }
    end
  end

  defp legacy_filters(prefix, subjects) do
    roots =
      case prefix do
        "logs" ->
          ~w(auth internal normalized otel snmp syslog)

        "events" ->
          ~w(analytics edge flow horizon internal ocsf otlp snmp syslog trivy vantage)

        "metrics" ->
          ~w(edge event_writer icmp mtr rperf rum snmp sweep sysmon telemetry timeseries)

        "mqtt.events" ->
          ~w(axis)

        _ ->
          []
      end

    deep = Enum.map(roots, &"#{prefix}.#{&1}.*.>")

    extra =
      case prefix do
        "arancini.updates" ->
          ["arancini.updates.*.*.*"]

        family when family in ["logs", "events"] ->
          for name <- Map.get(subjects, family, []),
              not ServiceRadar.Edge.DirectLeafScope.partitioned?(name),
              extra_filter?(String.split(name, "."), family, roots),
              do: name

        _ ->
          []
      end

    ["#{prefix}.*", "#{prefix}.*.*"] ++ deep ++ extra
  end

  defp extra_filter?([head, root, _, _ | _], head, roots), do: root not in roots
  defp extra_filter?([head, _ | _], head, _), do: false
  defp extra_filter?(_, _, _), do: true
end
