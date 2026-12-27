defmodule ServiceRadar.TelemetryWriter.StateOwners.PromotionAlertOwner do
  @moduledoc """
  Core state owner for `STATE_FAMILY_PROMOTION_ALERT`.

  Applies `serviceradar.writer.v1.PromotionAlertRequest` idempotently by the
  deterministic RFC 9562 UUIDv7 fire key that `partition::fire_key_uuidv7`
  derives in `rust/telemetry-proto`:

      ts_ms    = uuid_v7_timestamp_ms(event_id) || fallback_ts_ms
      name     = <<byte_size(rule_id)::32-big, rule_id, byte_size(event_id)::32-big, event_id>>
      digest   = SHA-256(PROMOTION_ALERT_NAMESPACE <> name)
      fire_key = <<ts_ms::48-big, 7::4, digest_rand_a::12, 2::2, digest_rand_b::62>>

  `PROMOTION_ALERT_NAMESPACE` is `b06a7de9-f7ea-5731-b298-5737fa0dc4db`
  (UUIDv5(NAMESPACE_OID, "serviceradar.promotion_alert.fire_key.v1")).

  The alert is created through `ServiceRadar.Monitoring.AlertGenerator.from_event/2`
  (the `:trigger` action, its out-of-service gate and `AlertNotifier`) and its
  `platform.alerts.fire_key` column is stamped in the same transaction. The
  transaction holds a per-fire-key advisory lock and the column carries a
  partial unique index, so concurrent redeliveries create **exactly one** alert.
  Notifications are sent only after the transaction commits.
  """

  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Monitoring.AlertGenerator

  @promotion_alert_namespace <<0xB0, 0x6A, 0x7D, 0xE9, 0xF7, 0xEA, 0x57, 0x31, 0xB2, 0x98, 0x57,
                               0x37, 0xFA, 0x0D, 0xC4, 0xDB>>

  @lock_prefix "serviceradar:promotion-alert-fire-key:"
  @max_uuid_v7_ts_ms 0xFFFF_FFFF_FFFF

  @type outcome :: :created | :duplicate | :skipped
  @type result :: {:ok, outcome(), map()} | {:error, term()}

  @doc "The frozen `PROMOTION_ALERT_NAMESPACE` UUID bytes shared with Rust."
  @spec namespace() :: <<_::128>>
  def namespace, do: @promotion_alert_namespace

  @doc "Extracts the 48-bit Unix millisecond timestamp from an RFC 9562 UUIDv7 string."
  @spec uuid_v7_timestamp_ms(String.t()) :: {:ok, non_neg_integer()} | :error
  def uuid_v7_timestamp_ms(uuid) when is_binary(uuid) do
    case Ecto.UUID.dump(uuid) do
      {:ok, <<ts_ms::48-big, 7::4, _::12, 2::2, _::62>>} -> {:ok, ts_ms}
      _ -> :error
    end
  end

  def uuid_v7_timestamp_ms(_), do: :error

  @doc """
  Computes the deterministic lowercase RFC 9562 UUIDv7 fire key for a promotion
  rule and event. Uses the timestamp embedded in `event_id` when it parses as a
  UUIDv7, otherwise falls back to `fallback_ts_ms` (clamped to 48-bit unsigned).
  """
  @spec fire_key(String.t(), String.t(), integer()) :: String.t()
  def fire_key(promotion_rule_id, event_id, fallback_ts_ms \\ 0)
      when is_binary(promotion_rule_id) and is_binary(event_id) and is_integer(fallback_ts_ms) do
    ts_ms =
      case uuid_v7_timestamp_ms(event_id) do
        {:ok, embedded} -> embedded
        :error -> clamp_ts_ms(fallback_ts_ms)
      end

    name = [
      <<byte_size(promotion_rule_id)::32-big>>,
      promotion_rule_id,
      <<byte_size(event_id)::32-big>>,
      event_id
    ]

    <<_high4::4, rand_a::12, _top2::2, rand_b::62, _rest::bitstring>> =
      :crypto.hash(:sha256, [@promotion_alert_namespace | name])

    format_uuid(<<ts_ms::48-big, 7::4, rand_a::12, 2::2, rand_b::62>>)
  end

  @doc """
  Applies a `PromotionAlertRequest` payload map idempotently.

  ## Options

    * `:repo` - repo module (default `ServiceRadar.Repo`).
    * `:alert_creator` - `fn event, opts -> {:ok, alert} | {:ok, alert, notifications} | {:ok, :skipped} | {:error, term()} end`
      (defaults to `&ServiceRadar.Monitoring.AlertGenerator.from_event/2`; it is
      called with `return_notifications?: true` inside the transaction).
    * `:actor` - optional Ash actor forwarded to `AlertGenerator`.
  """
  @spec apply(map(), keyword()) :: result()
  def apply(payload, opts \\ []) when is_map(payload) do
    with {:ok, rule_id} <- fetch_required_string(payload, :promotion_rule_id),
         {:ok, event_id} <- fetch_required_string(payload, :event_id),
         fallback_ts_ms = ns_to_ms(get_field(payload, :event_timestamp_ns)),
         expected_key = fire_key(rule_id, event_id, fallback_ts_ms),
         :ok <- validate_fire_key(payload, expected_key) do
      create_once(expected_key, get_field(payload, :device_uid), opts, fn uid ->
        alert_creator = Keyword.get(opts, :alert_creator, &AlertGenerator.from_event/2)
        event = build_event(payload, event_id)
        alert_config = build_alert_config(payload, expected_key, rule_id, event_id)

        creator_opts =
          maybe_put_opt(
            [alert: alert_config, device_uid: uid, return_notifications?: true],
            :actor,
            Keyword.get(opts, :actor)
          )

        alert_creator.(event, creator_opts)
      end)
    end
  end

  def create_once(key, hint, opts, create) do
    repo = Keyword.get(opts, :repo, ServiceRadar.Repo)

    fn ->
      repo.transaction(fn ->
        lock_fire_key(repo, key)

        case existing_alert(repo, key) do
          {:ok, id} -> {:duplicate, %{id: id, fire_key: key}}
          :not_found -> create_alert(repo, key, create.(device_uid(repo, non_empty_or_nil(hint))))
        end
      end)
    end
    |> NotificationQueue.with_queue()
    |> case do
      {:ok, {outcome, alert}} -> {:ok, outcome, %{fire_key: key, alert: alert}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp device_uid(_repo, nil), do: nil

  defp device_uid(repo, hint) do
    sql = "SELECT uid FROM platform.ocsf_devices WHERE uid = $1 AND deleted_at IS NULL FOR KEY SHARE"

    with uid when is_binary(uid) <- ServiceRadar.EventWriter.DeviceCorrelation.resolve(%{device_uid: hint}),
         %{rows: [[live]]} <- repo.query!(sql, [uid]) do
      live
    else
      _ -> nil
    end
  end

  defp lock_fire_key(repo, fire_key) do
    repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      @lock_prefix <> fire_key
    ])
  end

  defp existing_alert(repo, fire_key) do
    case repo.query!("SELECT id FROM platform.alerts WHERE fire_key = $1::uuid LIMIT 1", [
           Ecto.UUID.dump!(fire_key)
         ]) do
      %{rows: [[id]]} -> {:ok, Ecto.UUID.load!(id)}
      %{rows: []} -> :not_found
    end
  end

  defp create_alert(repo, fire_key, result) do
    case result do
      {:ok, :skipped} ->
        {:skipped, nil}

      {:ok, alert, notifications} ->
        stamp_fire_key(repo, alert, fire_key)
        NotificationQueue.notify_after_commit(List.wrap(notifications))
        {:created, alert}

      {:ok, alert} ->
        stamp_fire_key(repo, alert, fire_key)
        {:created, alert}

      {:error, reason} ->
        repo.rollback({:alert_creation_failed, reason})
    end
  end

  defp stamp_fire_key(repo, alert, fire_key) do
    alert_id = get_field(alert, :id)

    case repo.query!(
           "UPDATE platform.alerts SET fire_key = $1::uuid WHERE id = $2::uuid AND fire_key IS NULL",
           [Ecto.UUID.dump!(fire_key), Ecto.UUID.dump!(alert_id)]
         ) do
      %{num_rows: 1} -> :ok
      _ -> repo.rollback({:fire_key_stamp_failed, alert_id})
    end
  end

  defp build_event(payload, event_id) do
    %{
      id: event_id,
      time: ns_to_datetime(get_field(payload, :event_timestamp_ns)),
      severity_id: non_negative_or(get_field(payload, :severity_id), 4),
      severity: non_empty_or_nil(get_field(payload, :severity)) || "High",
      message:
        non_empty_or_nil(get_field(payload, :description)) ||
          non_empty_or_nil(get_field(payload, :title)) || "",
      log_name: non_empty_or_nil(get_field(payload, :service_name)),
      log_provider: "promotion_rule"
    }
  end

  defp build_alert_config(payload, fire_key, rule_id, event_id) do
    base_override = decode_json_map(get_field(payload, :alert_config_json))

    metadata =
      base_override
      |> Map.get("metadata", %{})
      |> ensure_map()
      |> Map.merge(%{
        "fire_key" => fire_key,
        "promotion_rule_id" => rule_id,
        "event_id" => event_id
      })
      |> maybe_put_map("service_name", non_empty_or_nil(get_field(payload, :service_name)))

    base_override
    |> maybe_put_default("title", non_empty_or_nil(get_field(payload, :title)))
    |> maybe_put_default("description", non_empty_or_nil(get_field(payload, :description)))
    |> Map.put("metadata", metadata)
  end

  defp validate_fire_key(payload, expected_key) do
    case get_field(payload, :fire_key) do
      nil -> :ok
      "" -> :ok
      ^expected_key -> :ok
      provided -> {:error, {:fire_key_mismatch, %{expected: expected_key, provided: provided}}}
    end
  end

  defp format_uuid(
         <<a::binary-size(4), b::binary-size(2), c::binary-size(2), d::binary-size(2),
           e::binary-size(6)>>
       ) do
    Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))
  end

  defp fetch_required_string(map, key) do
    case get_field(map, key) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, {:missing_required_field, key}}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, {:missing_required_field, key}}
    end
  end

  defp get_field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp non_empty_or_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty_or_nil(_), do: nil

  defp non_negative_or(value, _default) when is_integer(value) and value >= 0, do: value
  defp non_negative_or(_value, default), do: default

  defp ns_to_ms(ns) when is_integer(ns) and ns > 0, do: div(ns, 1_000_000)
  defp ns_to_ms(_), do: 0

  defp clamp_ts_ms(ts) when ts < 0, do: 0
  defp clamp_ts_ms(ts) when ts > @max_uuid_v7_ts_ms, do: @max_uuid_v7_ts_ms
  defp clamp_ts_ms(ts), do: ts

  defp ns_to_datetime(ns) when is_integer(ns) and ns > 0 do
    DateTime.from_unix!(ns, :nanosecond)
  end

  defp ns_to_datetime(_), do: DateTime.utc_now()

  defp decode_json_map(json) when is_binary(json) and json != "" do
    case Jason.decode(json) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp decode_json_map(map) when is_map(map), do: map
  defp decode_json_map(_), do: %{}

  defp ensure_map(value) when is_map(value), do: value
  defp ensure_map(_), do: %{}

  defp maybe_put_map(map, _key, nil), do: map
  defp maybe_put_map(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_default(map, _key, nil), do: map
  defp maybe_put_default(map, key, value), do: Map.put_new(map, key, value)

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)
end
