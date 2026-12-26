defmodule ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner.InventoryDefaults do
  @moduledoc """
  Default CNPG fence lookup, OCSF finding/package-change upsert, and JetStream
  publish adapters for `AnalyticsOwner.apply_inventory/2`.
  """

  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.StateOwners.PromotionAlertOwner

  @package_change_events ~w(added removed version_changed)
  @resolved_statuses ~w(resolved closed fixed not_affected)

  @finding_fence_sql """
  SELECT MAX((unmapped ->> 'finding_version')::bigint)
  FROM platform.ocsf_events
  WHERE (unmapped ->> 'finding_id' = $1::text OR ($2::uuid IS NOT NULL AND id = $2::uuid))
    AND (unmapped ->> 'finding_version') ~ '^[0-9]+$'
  """

  @finding_upsert_sql """
  INSERT INTO platform.ocsf_events (
    id, time, class_uid, category_uid, type_uid, activity_id, activity_name,
    severity_id, status, message, device, unmapped
  )
  VALUES ($1::uuid, $2::timestamptz, $3::int, $4::int, $5::int, $6::int, $7::text,
          $8::int, $9::text, $10::text, $11::jsonb, $12::jsonb)
  ON CONFLICT (id, time) DO UPDATE SET
    class_uid = EXCLUDED.class_uid,
    category_uid = EXCLUDED.category_uid,
    type_uid = EXCLUDED.type_uid,
    activity_id = EXCLUDED.activity_id,
    activity_name = EXCLUDED.activity_name,
    severity_id = EXCLUDED.severity_id,
    status = EXCLUDED.status,
    message = EXCLUDED.message,
    device = EXCLUDED.device,
    unmapped = EXCLUDED.unmapped
  """

  @doc "Reads the maximum committed `finding_version` fence from `platform.ocsf_events`."
  @spec current_fence(String.t(), module()) :: {:ok, non_neg_integer() | nil} | {:error, term()}
  def current_fence(finding_id, repo \\ Repo)

  def current_fence(finding_id, repo) when is_binary(finding_id) do
    case String.trim(finding_id) do
      "" ->
        {:error, {:invalid_finding_id, finding_id}}

      trimmed ->
        uuid_bin = dump_uuid_or_nil(trimmed)

        case repo.query(@finding_fence_sql, [trimmed, uuid_bin]) do
          {:ok, %{rows: [[nil]]}} -> {:ok, nil}
          {:ok, %{rows: [[version]]}} -> {:ok, parse_version(version)}
          {:ok, %{rows: []}} -> {:ok, nil}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  def current_fence(other, _repo), do: {:error, {:invalid_finding_id, other}}

  @doc """
  Derives a canonical RFC 9562 UUIDv7 event ID for an inventory finding or
  package-change signal, accepting both UUID and non-UUID `finding_id` values.
  """
  @spec finding_event_id(String.t(), String.t(), integer() | nil, map()) :: String.t()
  def finding_event_id(finding_id, entity_key, observed_at_ns, meta \\ %{}) do
    case PromotionAlertOwner.uuid_v7_timestamp_ms(finding_id || "") do
      {:ok, _} ->
        finding_id

      :error ->
        ts_ms = finding_ts_ms(finding_id, observed_at_ns, meta)
        deterministic_uuid_v7(ts_ms, "analytics-inv:#{entity_key}:#{finding_id}")
    end
  end

  @doc "Persists an inventory vulnerability finding or package-change lifecycle row."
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
      event_uuid = finding_event_id(finding_id, entity_key, observed_at_ns, meta)
      finding_id = non_empty(get_field(payload, :fence_key)) || finding_id
      kind = producer_kind(meta)

      {class_uid, category_uid, type_uid, activity_id, activity_name, status, message} =
        finding_ocsf_fields(kind, entity_key, meta)

      device_uid = non_empty(get_in(meta, ["device", "uid"])) || non_empty(meta["device_uid"]) ||
          non_empty(meta["device_id"]) || entity_key
      severity_id = parse_severity_id(meta["severity"], meta["severity_id"])

      unmapped =
        meta
        |> unmapped()
        |> Map.put("finding_id", finding_id)
        |> Map.put("entity_key", entity_key)
        |> Map.put("finding_version", version_fence)
        |> Map.put_new("device_uid", device_uid)
        |> Map.put_new("producer_kind", kind)

      params = [
        Ecto.UUID.dump!(event_uuid),
        observed_at,
        class_uid,
        category_uid,
        type_uid,
        activity_id,
        activity_name,
        severity_id,
        status,
        message,
        %{"uid" => device_uid},
        unmapped
      ]

      case repo.query(@finding_upsert_sql, params) do
        {:ok, _} ->
          {:ok,
           %{
             finding_id: finding_id,
             id: event_uuid,
             log_name: non_empty(meta["log_name"]) || get_field(payload, :source_subject),
             time: observed_at,
             class_uid: class_uid,
             category_uid: category_uid,
             type_uid: type_uid,
             activity_id: activity_id,
             activity_name: activity_name,
             severity_id: severity_id,
             status: status,
             message: message,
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
    msg_id = "analytics-inv:#{event.finding_id}:#{event.version_fence}"

    with {:ok, body} <- Jason.encode(event) do
      JetStreamPublish.publish(subject, body, msg_id: msg_id)
    end
  end

  @doc false
  @spec deterministic_uuid_v7(integer(), binary()) :: String.t()
  def deterministic_uuid_v7(ts_ms, seed) when is_integer(ts_ms) and is_binary(seed) do
    clamped = ts_ms |> max(0) |> min(0xFFFF_FFFF_FFFF)

    <<_high4::4, rand_a::12, _top2::2, rand_b::62, _rest::bitstring>> =
      :crypto.hash(:sha256, seed)

    Ecto.UUID.load!(<<clamped::48-big, 7::4, rand_a::12, 2::2, rand_b::62>>)
  end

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

  defp finding_ts_ms(finding_id, observed_at_ns, meta) do
    ref = non_empty(meta["assessment_ref"])
    prefix = finding_id |> String.split(":", parts: 2) |> List.first()

    cond do
      match?({:ok, _}, PromotionAlertOwner.uuid_v7_timestamp_ms(ref)) ->
        {:ok, ts} = PromotionAlertOwner.uuid_v7_timestamp_ms(ref)
        ts

      match?({:ok, _}, PromotionAlertOwner.uuid_v7_timestamp_ms(prefix)) ->
        {:ok, ts} = PromotionAlertOwner.uuid_v7_timestamp_ms(prefix)
        ts

      is_integer(observed_at_ns) and observed_at_ns > 0 ->
        div(observed_at_ns, 1_000_000)

      true ->
        0
    end
  end

  defp dump_uuid_or_nil(value) do
    case Ecto.UUID.dump(value) do
      {:ok, bin} -> bin
      :error -> nil
    end
  end

  defp parse_version(value) when is_integer(value) and value >= 0, do: value

  defp parse_version(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_version(_), do: nil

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
  defp ns_to_datetime(_), do: DateTime.utc_now()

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
