defmodule ServiceRadar.Edge.Projectors.TelemetryBatch do
  @moduledoc """
  Projects `serviceradar.telemetry.batch` edge records onto the destinations
  plugin and add-on telemetry has today.

  Core checks the grant and attests the decoded batch once. Metrics, external
  topology, OCSF events and logs publish with a JetStream PubAck and a
  deterministic message id derived from the edge event id and original record
  index. If a later publish or the ledger commit fails, the stream's duplicate
  window covers the retry. Discovery records go to the discovery ingestor.

  Which instance produced a batch comes from the host stamp the agent writes
  into the batch source metadata (`serviceradar.producer_type` /
  `serviceradar.producer_id`) from its own assignment and add-on
  configuration; a guest-supplied value is overwritten before spooling, so
  the stamp cannot reattribute one instance's telemetry to another.

  Before routing, the record's standing grant is re-checked
  (`OutputGrants.check_current/5`); a grant that is not current refuses the
  record. The one identity the durable path cannot carry is the connecting
  gateway's id and source address, which the legacy status push attested:
  projected envelopes leave them unset rather than guessing.
  """

  @behaviour ServiceRadar.Edge.Projector

  alias ServiceRadar.Actors.SystemActor
  alias Serviceradar.Agent.Addon.V1.TelemetryBatch, as: Batch
  alias Serviceradar.Agent.Addon.V1.TelemetryRecord
  alias ServiceRadar.Edge.Compression
  alias ServiceRadar.Edge.OutputGrants
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.Edge.WireDecode
  alias ServiceRadar.Infrastructure.Partition
  alias ServiceRadar.Ingestion.StatusIngestor
  alias Serviceradar.Metric.V1.IngestIdentity
  alias Serviceradar.Metric.V1.MetricBatch
  alias Serviceradar.Metric.V1.MetricResource
  alias ServiceRadar.NATS.JetStreamPublish

  require Logger

  @schema "serviceradar.metric.v1"
  @producer_type_key "serviceradar.producer_type"
  @producer_id_key "serviceradar.producer_id"
  @external_topology_subject "serviceradar.horizon.topology.snapshot"
  @raw_hop_keys ["raw_hops", "path_hops", "rounds", "probes", "round_id"]

  # The payload kinds this contract routes. The OTLP relay kinds ride their
  # own contract; anything else is refused at decode, never dropped silently
  # route-by-route.
  @routed_kinds [
    :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
    :TELEMETRY_PAYLOAD_KIND_OTEL_LOG,
    :TELEMETRY_PAYLOAD_KIND_SERVICERADAR_METRICS,
    :TELEMETRY_PAYLOAD_KIND_DISCOVERY_V1,
    :TELEMETRY_PAYLOAD_KIND_EXTERNAL_TOPOLOGY_V1
  ]

  @status_ingestor_kinds [
    :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
    :TELEMETRY_PAYLOAD_KIND_OTEL_LOG,
    :TELEMETRY_PAYLOAD_KIND_DISCOVERY_V1
  ]

  @doc """
  Decodes and validates the batch of a telemetry record: no source
  authorization, at least one record, one projected row per record, a host
  producer stamp, every payload kind in the routed set, and discovery
  records only from a native add-on.
  """
  @impl true
  def decode(
        %EdgeRecordV1{
          source_authorization: nil,
          payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1
        } = record
      ) do
    with {:ok, body} <- Compression.inner_payload(record),
         {:ok, %Batch{} = batch} <- WireDecode.decode_telemetry_batch(body),
         :ok <- check(batch.records != [], :telemetry_batch_empty),
         :ok <-
           check(length(batch.records) == record.projected_row_count, :telemetry_batch_row_count),
         {:ok, producer} <- producer(batch),
         :ok <- check_kinds(batch.records, producer) do
      {:ok, {batch, producer}}
    end
  end

  def decode(%EdgeRecordV1{source_authorization: nil}), do: {:error, :unsupported_payload_family}
  def decode(%EdgeRecordV1{}), do: {:error, :telemetry_batch_source_authorization}

  @doc """
  Routes the batch of a fresh primary record after checking its grant is
  still current. Metric records publish first (their deterministic message
  ids make a redelivery after a later failure store once); a failed publish
  is an error so the batch is redelivered. An OCSF, OTel, or discovery
  publish that fails its transport is the same kind of error. Guest spool
  counters are emitted only after the metric publish and that route both
  succeed, so a redelivery does not count the batch twice.
  """
  @impl true
  def publish(%EdgeRecordV1{} = record, {%Batch{} = batch, producer}, opts) do
    agent_id = record.producer_context.origin_principal_id
    apply_current_state? = Keyword.get(opts, :apply_current_state?, true)

    with :ok <- authorize(record, opts),
         {:ok, partition} <- partition(record.network_scope_id, opts),
         :ok <- publish_metrics(record, batch, producer, agent_id, partition, opts),
         :ok <-
           maybe_publish_external_topology(
             apply_current_state?,
             record,
             batch,
             producer,
             agent_id,
             opts
           ),
         :ok <- route_batch(record, batch, producer, agent_id, partition, opts) do
      emit_spool_counters(batch, producer, agent_id)
    else
      {:error, :output_grant_not_current} -> {:refused, :output_grant_not_current}
      {:refused, _reason} = refused -> refused
      {:error, reason} -> {:error, reason}
    end
  end

  defp authorize(record, opts) do
    if Keyword.get(opts, :late_primary?, false) do
      :ok
    else
      context = record.producer_context
      check_grant_fn = Keyword.get(opts, :check_grant_fn, &OutputGrants.check_current/5)

      check_grant_fn.(
        Ecto.UUID.load!(context.producer_assignment_id),
        context.origin_principal_id,
        record.output_contract.contract_id,
        Ecto.UUID.load!(record.network_scope_id),
        context.authority_epoch
      )
    end
  end

  defp maybe_publish_external_topology(false, _record, _batch, _producer, _agent_id, _opts),
    do: :ok

  defp maybe_publish_external_topology(true, record, batch, producer, agent_id, opts),
    do: publish_external_topology(record, batch, producer, agent_id, opts)

  defp publish_metrics(record, batch, producer, agent_id, partition, opts) do
    event_id = Ecto.UUID.load!(record.event_id)

    batch.records
    |> Enum.with_index()
    |> Enum.filter(
      &match?(
        {%TelemetryRecord{payload_kind: :TELEMETRY_PAYLOAD_KIND_SERVICERADAR_METRICS}, _},
        &1
      )
    )
    |> Enum.reduce_while(:ok, fn {telemetry_record, index}, :ok ->
      case publish_metric_record(
             telemetry_record,
             producer,
             agent_id,
             partition,
             event_id,
             index,
             opts
           ) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp publish_metric_record(
         telemetry_record,
         producer,
         agent_id,
         partition,
         event_id,
         index,
         opts
       ) do
    case WireDecode.decode_metric_batch(telemetry_record.payload || "") do
      {:ok, %MetricBatch{schema_version: @schema, metrics: [_ | _]} = metric_batch} ->
        msg_id = derived_msg_id(event_id, index)
        attested = attest(metric_batch, producer, agent_id, partition, msg_id)
        publish_opts = [msg_id: msg_id] ++ Keyword.take(opts, [:request])

        case JetStreamPublish.publish(
               subject(attested),
               MetricBatch.encode(attested),
               publish_opts
             ) do
          :ok -> :ok
          {:error, reason} -> {:error, {:telemetry_metrics_publish_failed, reason}}
        end

      _ ->
        :telemetry.execute([:serviceradar, :plugin_metrics, :decode_failed], %{count: 1}, %{
          agent_id: agent_id,
          producer_id: producer.id
        })

        Logger.warning("Plugin metrics decode failed for telemetry batch record",
          agent_id: agent_id,
          producer_id: producer.id
        )

        :ok
    end
  end

  # The same attestation the gateway stamps for a legacy status push, with
  # the fields only this path knows: the authenticated agent, its partition,
  # and the host-stamped producer. The gateway id and source address a status
  # push carried have no durable-record counterpart and stay unset.
  defp attest(batch, producer, agent_id, partition, ingress_id) do
    resource = batch.resource || %MetricResource{}
    identity = batch.ingest_identity || %IngestIdentity{}
    {service_name, service_type} = metric_service(producer)

    %{
      batch
      | resource: %{
          resource
          | agent_id: agent_id,
            gateway_id: "",
            partition: partition,
            service_name: service_name,
            service_type: service_type
        },
        ingest_identity: %{
          identity
          | source: attested_source(producer),
            payload_kind: @schema,
            producer_id: attested_producer_id(producer, service_name),
            producer_kind: service_type,
            attested_by: agent_id
        },
        ingress_id: ingress_id,
        ingress_timestamp_unix_nano: System.system_time(:nanosecond)
    }
  end

  defp route_batch(record, batch, producer, agent_id, partition, opts) do
    if Enum.any?(batch.records, &(&1.payload_kind in @status_ingestor_kinds)) do
      event_id = Ecto.UUID.load!(record.event_id)

      metadata = %{
        producer_type: if(producer.type == "plugin", do: :plugin, else: :addon),
        producer_id: producer.id,
        partition_id: partition,
        agent_id: agent_id,
        gateway_id: nil,
        source_ip: nil
      }

      route_opts =
        [
          return_transport_errors: true,
          current_state: Keyword.get(opts, :apply_current_state?, true),
          msg_id_for: &derived_msg_id(event_id, &1)
        ] ++ Keyword.take(opts, [:request])

      case StatusIngestor.publish_batch(batch, metadata, route_opts) do
        :ok -> :ok
        {:error, reason} -> {:error, {:telemetry_route_failed, reason}}
      end
    else
      :ok
    end
  end

  defp publish_external_topology(record, batch, producer, agent_id, opts) do
    event_id = Ecto.UUID.load!(record.event_id)

    batch.records
    |> Enum.with_index()
    |> Enum.filter(
      &match?(
        {%TelemetryRecord{payload_kind: :TELEMETRY_PAYLOAD_KIND_EXTERNAL_TOPOLOGY_V1}, _},
        &1
      )
    )
    |> Enum.reduce_while(:ok, fn {telemetry_record, index}, :ok ->
      case publish_external_topology_record(
             telemetry_record,
             producer,
             agent_id,
             event_id,
             index,
             opts
           ) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp publish_external_topology_record(
         telemetry_record,
         producer,
         agent_id,
         event_id,
         index,
         opts
       ) do
    payload = telemetry_record.payload || ""

    if valid_external_topology_payload?(payload) do
      msg_id = derived_msg_id(event_id, index)
      publish_opts = [msg_id: msg_id] ++ Keyword.take(opts, [:request])

      case JetStreamPublish.publish(@external_topology_subject, payload, publish_opts) do
        :ok -> :ok
        {:error, reason} -> {:error, {:telemetry_external_topology_publish_failed, reason}}
      end
    else
      :telemetry.execute([:serviceradar, :plugin_topology, :decode_failed], %{count: 1}, %{
        agent_id: agent_id,
        producer_id: producer.id
      })

      Logger.warning("Plugin external topology validation failed for telemetry batch record",
        agent_id: agent_id,
        producer_id: producer.id
      )

      :ok
    end
  end

  defp valid_external_topology_payload?(payload) when is_binary(payload) do
    if payload != "" and String.valid?(payload) do
      case Jason.decode(payload) do
        {:ok, %{"schema_version" => 1, "generated_at" => generated_at} = map}
        when is_binary(generated_at) ->
          String.trim(generated_at) != "" and
            optional_list?(map["nodes"]) and
            optional_list?(map["edges"]) and
            not Enum.any?(@raw_hop_keys, &Map.has_key?(map, &1))

        _ ->
          false
      end
    else
      false
    end
  end

  defp valid_external_topology_payload?(_payload), do: false

  defp optional_list?(nil), do: true
  defp optional_list?(val), do: is_list(val)

  defp metric_service(%{type: "plugin"}), do: {"plugin-telemetry", "plugin"}
  defp metric_service(%{type: "addon"}), do: {"addon-telemetry", "native-addon"}

  defp attested_source(%{type: "plugin"}), do: "wasm-plugin"
  defp attested_source(%{type: "addon"}), do: "native-addon"

  defp attested_producer_id(%{type: "plugin", id: id}, _service_name), do: id
  defp attested_producer_id(%{type: "addon"}, service_name), do: service_name

  # The producer spool counters the gateway used to emit for a legacy
  # status push, under the same event and measurements.
  defp emit_spool_counters(%Batch{counters: nil}, _producer, _agent_id), do: :ok

  defp emit_spool_counters(%Batch{counters: counters}, producer, agent_id) do
    :telemetry.execute(
      [:serviceradar, :plugin_metrics, :spool],
      %{
        received: counters.received || 0,
        filtered: counters.filtered || 0,
        emitted: counters.emitted || 0,
        dropped: counters.dropped || 0,
        queue_depth: counters.queue_depth || 0
      },
      %{agent_id: agent_id, producer_id: producer.id}
    )
  end

  # Same subject the gateway derives: metrics.timeseries, then the first
  # metric's type and name as safe subject tokens.
  defp subject(%MetricBatch{metrics: [metric | _]}) do
    type = token(metric.metric_type) || "custom"
    name = token(metric.name) || "unknown"
    "metrics.timeseries.#{type}.#{name}"
  end

  defp token(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_-]+/, "_")
    |> String.trim("_")
    |> case do
      "" -> nil
      token -> token
    end
  end

  defp token(_value), do: nil

  # One deterministic message id per published payload in the batch: the same
  # redelivered record derives the same ids, so the stream's duplicate
  # window stores each publish once.
  defp derived_msg_id(event_id, index) do
    <<bytes::binary-size(16), _::binary>> =
      :crypto.hash(
        :sha256,
        "serviceradar.telemetry.batch:" <> event_id <> ":" <> Integer.to_string(index)
      )

    Ecto.UUID.load!(bytes)
  end

  defp partition(network_scope_id, opts) do
    lookup_fn =
      Keyword.get(opts, :partition_lookup_fn, fn scope_id ->
        Partition.get_by_id(scope_id, actor: SystemActor.system(:telemetry_batch_projector))
      end)

    case Ecto.UUID.load(network_scope_id) do
      {:ok, scope_id} ->
        scope_id
        |> lookup_fn.()
        |> classify_partition_lookup()

      :error ->
        {:refused, :telemetry_batch_partition_not_found}
    end
  end

  @doc false
  @spec classify_partition_lookup(term()) ::
          {:ok, String.t()}
          | {:refused, :telemetry_batch_partition_not_found}
          | {:error, {:telemetry_batch_partition_lookup_failed, term()}}
  def classify_partition_lookup({:ok, %Partition{slug: slug}})
      when is_binary(slug) and slug != "", do: {:ok, slug}

  def classify_partition_lookup({:ok, nil}), do: {:refused, :telemetry_batch_partition_not_found}

  def classify_partition_lookup({:ok, _missing}),
    do: {:refused, :telemetry_batch_partition_not_found}

  def classify_partition_lookup({:error, error}) do
    if ash_not_found?(error) do
      {:refused, :telemetry_batch_partition_not_found}
    else
      {:error, {:telemetry_batch_partition_lookup_failed, error}}
    end
  end

  defp ash_not_found?(%Ash.Error.Query.NotFound{}), do: true

  defp ash_not_found?(%{errors: errors}) when is_list(errors) do
    errors != [] and Enum.all?(errors, &ash_not_found?/1)
  end

  defp ash_not_found?(_error), do: false

  defp producer(%Batch{source: source}) do
    metadata = (source && source.metadata) || %{}
    type = metadata |> Map.get(@producer_type_key, "") |> to_string() |> String.trim()
    id = metadata |> Map.get(@producer_id_key, "") |> to_string() |> String.trim()

    if type in ["plugin", "addon"] and id != "" do
      {:ok, %{type: type, id: id}}
    else
      {:error, :telemetry_batch_producer}
    end
  end

  defp check_kinds(records, producer) do
    Enum.reduce_while(records, :ok, fn %TelemetryRecord{payload_kind: kind}, :ok ->
      cond do
        kind not in @routed_kinds ->
          {:halt, {:error, :telemetry_batch_payload_kind}}

        kind == :TELEMETRY_PAYLOAD_KIND_DISCOVERY_V1 and producer.type != "addon" ->
          {:halt, {:error, :telemetry_batch_discovery_producer}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp check(true, _reason), do: :ok
  defp check(false, reason), do: {:error, reason}
end
