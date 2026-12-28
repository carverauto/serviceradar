defmodule ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner.InventoryDefaults do
  @moduledoc """
  Default CNPG fence lookup/upsert and JetStream lifecycle publish adapters for
  `AnalyticsOwner.apply_inventory/2`.

  Fencing state lives in the primary-key-indexed control-plane table
  `platform.analytics_inventory_fences`, never in the `platform.ocsf_events`
  telemetry hypertable. The OCSF lifecycle event itself is published to
  JetStream (`events.analytics.inventory.lifecycle`) so the telemetry writer
  persists it to the single active telemetry store (StarRocks or CNPG).
  """

  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.Repo

  @package_change_events ~w(added removed version_changed)
  @resolved_statuses ~w(resolved closed fixed not_affected)

  @finding_fence_sql """
  SELECT version_fence
  FROM platform.analytics_inventory_fences
  WHERE finding_id = $1::text
  """

  @finding_upsert_sql """
  INSERT INTO platform.analytics_inventory_fences (
    finding_id, version_fence, last_event_id, last_status, last_log_name, last_observed_at, updated_at
  )
  VALUES ($1::text, $2::bigint, $3::uuid, $4::text, $5::text, $6::timestamptz, now())
  ON CONFLICT (finding_id) DO UPDATE SET
    version_fence = GREATEST(platform.analytics_inventory_fences.version_fence, EXCLUDED.version_fence),
    last_event_id = CASE
      WHEN EXCLUDED.version_fence >= platform.analytics_inventory_fences.version_fence
      THEN EXCLUDED.last_event_id
      ELSE platform.analytics_inventory_fences.last_event_id
    END,
    last_status = CASE
      WHEN EXCLUDED.version_fence >= platform.analytics_inventory_fences.version_fence
      THEN EXCLUDED.last_status
      ELSE platform.analytics_inventory_fences.last_status
    END,
    last_log_name = CASE
      WHEN EXCLUDED.version_fence >= platform.analytics_inventory_fences.version_fence
      THEN COALESCE(EXCLUDED.last_log_name, platform.analytics_inventory_fences.last_log_name)
      ELSE platform.analytics_inventory_fences.last_log_name
    END,
    last_observed_at = CASE
      WHEN EXCLUDED.version_fence >= platform.analytics_inventory_fences.version_fence
      THEN EXCLUDED.last_observed_at
      ELSE platform.analytics_inventory_fences.last_observed_at
    END,
    updated_at = now()
  """

  @doc "Reads the committed `version_fence` from `platform.analytics_inventory_fences`."
  @spec current_fence(String.t(), module()) :: {:ok, non_neg_integer() | nil} | {:error, term()}
  def current_fence(finding_id, repo \\ Repo)

  def current_fence(finding_id, repo) when is_binary(finding_id) do
    case String.trim(finding_id) do
      "" ->
        {:error, {:invalid_finding_id, finding_id}}

      trimmed ->
        case repo.query(@finding_fence_sql, [trimmed]) do
          {:ok, %{rows: [[nil]]}} -> {:ok, nil}
          {:ok, %{rows: [[version]]}} -> {:ok, parse_version(version)}
          {:ok, %{rows: []}} -> {:ok, nil}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  def current_fence(other, _repo), do: {:error, {:invalid_finding_id, other}}

  @doc "Advances the finding fence in `platform.analytics_inventory_fences` and builds the OCSF lifecycle event."
  @spec upsert_finding(map(), module()) :: {:ok, map()} | {:error, term()}
  def upsert_finding(payload, repo \\ Repo) when is_map(payload) do
    finding_id = non_empty(get_field(payload, :finding_id))
    entity_key = non_empty(get_field(payload, :entity_key))

    if is_nil(finding_id) or is_nil(entity_key) do
      {:error, {:invalid_finding_id, finding_id}}
    else
      version_fence = get_field(payload, :version_fence) || 0
      observed_at_ns = get_field(payload, :observed_at_ns)
      observed_at = ns_to_datetime(observed_at_ns)
      meta = decode_json(get_field(payload, :payload_json))
      finding_id = non_empty(get_field(payload, :fence_key)) || finding_id

      seed =
        <<"analytics-inv:", byte_size(entity_key)::32, entity_key::binary, finding_id::binary,
          version_fence::64>>

      event_uuid = deterministic_uuid_v7(DateTime.to_unix(observed_at, :millisecond), seed)
      log_name = non_empty(meta["log_name"]) || get_field(payload, :source_subject)
      kind = producer_kind(meta)

      {class_uid, category_uid, type_uid, activity_id, activity_name, status, message} =
        finding_ocsf_fields(kind, entity_key, meta)

      device_uid =
        non_empty(nested_get(meta, ["device", "uid"])) || non_empty(meta["device_uid"]) ||
          non_empty(meta["device_id"]) || entity_key

      severity_id = parse_severity_id(meta["severity"], meta["severity_id"])

      log_provider =
        non_empty(meta["provider"]) || non_empty(meta["source"]) || "endpoint_inventory"

      event_type = non_empty(meta["event_type"]) || kind
      metadata = inventory_metadata(kind, device_uid, finding_id, message, log_provider, meta)

      unmapped =
        meta
        |> unmapped()
        |> Map.put("finding_id", finding_id)
        |> Map.put("entity_key", entity_key)
        |> Map.put("finding_version", version_fence)
        |> Map.put_new("device_uid", device_uid)
        |> Map.put_new("producer_kind", kind)

      params = [
        finding_id,
        version_fence,
        Ecto.UUID.dump!(event_uuid),
        status,
        log_name,
        observed_at
      ]

      case repo.query(@finding_upsert_sql, params) do
        {:ok, _} ->
          {:ok,
           %{
             finding_id: finding_id,
             id: event_uuid,
             log_name: log_name,
             time: observed_at,
             class_uid: class_uid,
             category_uid: category_uid,
             type_uid: type_uid,
             activity_id: activity_id,
             activity_name: activity_name,
             severity_id: severity_id,
             severity: severity_name(severity_id),
             source: log_provider,
             source_type: log_provider,
             event_type: event_type,
             status: status,
             status_detail:
               non_empty(meta["status_detail"]) || non_empty(meta["transition_reason"]),
             message: message,
             log_provider: log_provider,
             log_level: non_empty(meta["level"]),
             log_version: non_empty(meta["version"]) || "1.7.0",
             metadata: metadata,
             device: %{uid: device_uid},
             unmapped: unmapped,
             version_fence: version_fence,
             producer_kind: kind
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc "Publishes an inventory lifecycle event to JetStream and waits for PubAck."
  @spec publish_event(String.t(), map()) :: :ok | {:error, term()}
  def publish_event(subject, event) when is_binary(subject) and is_map(event) do
    msg_id = "analytics-inv:#{event.id}"

    with {:ok, body} <- Jason.encode(event) do
      JetStreamPublish.publish(subject, body, msg_id: msg_id)
    end
  end

  @doc false
  @spec deterministic_uuid_v7(integer(), binary()) :: String.t()
  def deterministic_uuid_v7(ts_ms, seed) when is_integer(ts_ms) and is_binary(seed),
    do: ServiceRadar.TelemetryWriter.StateOwners.DeterministicUUID.v7(ts_ms, seed)

  @doc false
  @spec nested_get(term(), [term()]) :: term()
  def nested_get(value, []), do: value

  def nested_get(map, [key | rest]) when is_map(map) and not is_struct(map) do
    map |> Map.get(key) |> nested_get(rest)
  end

  def nested_get(_non_map, _keys), do: nil

  def unmapped(%{"unmapped" => fields} = meta) when is_map(fields),
    do: Map.merge(Map.delete(meta, "unmapped"), fields)

  def unmapped(meta), do: meta

  defp producer_kind(meta) do
    explicit = non_empty(meta["producer_kind"])
    event_type = non_empty(meta["event_type"])

    cond do
      explicit -> explicit
      event_type in @package_change_events -> "package_change"
      true -> "vulnerability_assessment"
    end
  end

  defp finding_ocsf_fields("package_change", entity_key, meta) do
    event_type = non_empty(meta["event_type"]) || "changed"
    status = non_empty(meta["status"]) || event_type
    message = non_empty(meta["message"]) || "Inventory package change #{entity_key}"
    {1008, 1, 100_801, 1, "Causal Signal", status, message}
  end

  defp finding_ocsf_fields(_kind, entity_key, meta) do
    status = non_empty(meta["status"] || meta["finding_status"]) || "open"
    normalized = String.downcase(String.trim(status))

    {type_uid, activity_id, activity_name} =
      if normalized in @resolved_statuses,
        do: {200_203, 3, "Close"},
        else: {200_202, 2, "Update"}

    message = non_empty(meta["message"]) || "Inventory vulnerability #{entity_key}"
    {2002, 2, type_uid, activity_id, activity_name, status, message}
  end

  defp parse_version(value) when is_integer(value) and value >= 0, do: value

  defp parse_version(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_version(_), do: nil

  @doc "Maps an OCSF `severity_id` integer to its human-readable label."
  @spec severity_name(integer() | term()) :: String.t()
  def severity_name(0), do: "Unknown"
  def severity_name(1), do: "Informational"
  def severity_name(2), do: "Low"
  def severity_name(3), do: "Medium"
  def severity_name(4), do: "High"
  def severity_name(5), do: "Critical"
  def severity_name(6), do: "Fatal"
  def severity_name(_), do: "Unknown"

  defp inventory_metadata(kind, device_uid, finding_id, message, source_type, meta) do
    ocsf_class =
      if kind == "package_change", do: "event_log_activity", else: "vulnerability_finding"

    existing_finding_info =
      case meta["finding_info"] do
        %{} = info when not is_struct(info) -> info
        _ -> %{}
      end

    finding_info =
      existing_finding_info
      |> Map.put_new("uid", finding_id)
      |> Map.put_new("title", message)

    %{
      "primary_domain" => "security",
      "event_type" => non_empty(meta["event_type"]) || kind,
      "service_radar" => %{
        "source_type" => source_type,
        "addon_id" => "endpoint-inventory",
        "device_uid" => device_uid,
        "ocsf_class" => ocsf_class
      },
      "finding_info" => finding_info
    }
  end

  defp parse_severity_id(_label, id) when is_integer(id) and id >= 0, do: id
  defp parse_severity_id(label, _) when label in ["critical", "Critical"], do: 5
  defp parse_severity_id(label, _) when label in ["high", "High"], do: 4
  defp parse_severity_id(label, _) when label in ["medium", "Medium"], do: 3
  defp parse_severity_id(label, _) when label in ["low", "Low"], do: 2
  defp parse_severity_id(_, _), do: 1

  defp decode_json(json) when is_binary(json) and json != "" do
    case Jason.decode(json) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp decode_json(_), do: %{}

  defp ns_to_datetime(ns) when is_integer(ns) and ns > 0, do: DateTime.from_unix!(ns, :nanosecond)
  defp ns_to_datetime(_), do: DateTime.from_unix!(0)

  defp non_empty(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty(_), do: nil

  defp get_field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
