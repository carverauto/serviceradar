defmodule ServiceRadar.TelemetryWriter.StateStreamSpec.Durables do
  @moduledoc false

  alias ServiceRadar.TelemetryWriter.OtlpLogSubjects
  alias ServiceRadar.TelemetryWriter.StateStreamSpec

  def writer_durables(cutover_open) do
    config = ServiceRadar.EventWriter.ConsumerReconciler.default_config()

    shared =
      for stream <- config.streams,
          stream.name not in StateStreamSpec.ordered_stream_names(),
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

  @doc false
  def ordered_specs(streams, opts) do
    subjects =
      opts
      |> Keyword.get_lazy(:otlp_subjects, &OtlpLogSubjects.configured/0)
      |> OtlpLogSubjects.filters()

    {:ok, base_spec} = StateStreamSpec.snmp_traps_durable_spec(opts)

    for source <- streams,
        source.name in StateStreamSpec.ordered_stream_names(),
        spec <- build_ordered_specs(source, base_spec, subjects) do
      spec
    end
  end

  defp build_ordered_specs(source, base_spec, subjects) do
    family = String.downcase(source.name)
    suffix = String.replace(family, "_", "-")

    prefix =
      if family == "logs", do: "logs", else: String.replace_suffix(source.subject, ".>", "")

    if source.name in StateStreamSpec.sharded_ordered_names() do
      shard_count = StateStreamSpec.ordered_shard_count()
      blocks_per_shard = div(StateStreamSpec.block_count(), shard_count)

      for shard <- 0..(shard_count - 1) do
        token = StateStreamSpec.block_token(shard)
        first_block = shard * blocks_per_shard
        last_block = first_block + blocks_per_shard - 1

        partitioned =
          for b <- first_block..last_block, do: "#{prefix}.v1.#{StateStreamSpec.block_token(b)}.>"

        filters =
          if shard == 0 do
            Enum.uniq(partitioned ++ legacy_filters(prefix, subjects))
          else
            partitioned
          end

        %{
          base_spec
          | stream: source.stream_name,
            family: family,
            block: shard,
            durable_name: "serviceradar-event-writer-#{suffix}-#{token}",
            filter_subject: filters
        }
      end
    else
      filters =
        if prefix == source.subject do
          [source.subject, "#{source.subject}.v1.>"]
        else
          source.subject
        end

      [
        %{
          base_spec
          | stream: source.stream_name,
            family: family,
            block: 0,
            durable_name: "serviceradar-event-writer-#{suffix}",
            filter_subject: filters
        }
      ]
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
