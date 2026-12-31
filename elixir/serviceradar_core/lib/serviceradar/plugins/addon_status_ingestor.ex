defmodule ServiceRadar.Plugins.AddonStatusIngestor do
  @moduledoc """
  Ingests per-add-on status from the agent capability status payload (issue 3425,
  task 7.2).

  The agent reports each supervised add-on as an `addon:<id>` entry in the
  `sidecars` array of its `agent` capability status (service_name "agent"). This
  decodes that payload and upserts a ServiceRadar.Plugins.AddonStatus row per add-on
  so Edge Ops can reconcile desired assignments against observed state.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Plugins.AddonStatus

  require Logger

  @addon_prefix "addon:"
  @max_identifier_bytes 256
  @max_error_bytes 65_536
  @max_detail_keys 32
  @max_detail_key_bytes 64
  @max_detail_value_bytes 256
  @valid_dispositions ["permanent_failure", "transient_failure"]
  @secret_detail_key_regex ~r/(secret|password|passwd|token|creds|credential|private_key|key_pem|cert_pem|ca_pem|api_key|authorization)/i

  @doc """
  Ingests add-on statuses from a forwarded agent service status map (atom-keyed,
  as built by the agent gateway). A non-add-on or undecodable payload is a no-op.
  """
  @spec ingest(map()) :: :ok
  def ingest(status) when is_map(status) do
    agent_uid = status[:agent_id] || status["agent_id"]

    with true <- is_binary(agent_uid) and agent_uid != "",
         {:ok, payload} <- decode_message(status[:message] || status["message"], agent_uid),
         sidecars when is_list(sidecars) <- Map.get(payload, "sidecars", []) do
      actor = SystemActor.system(:addon_status_ingestor)
      reported_at = DateTime.truncate(DateTime.utc_now(), :microsecond)

      sidecars
      |> Enum.filter(&addon_sidecar?/1)
      |> Enum.each(&upsert_addon_status(&1, agent_uid, reported_at, actor))

      :ok
    else
      _ -> :ok
    end
  rescue
    error ->
      Logger.warning("AddonStatusIngestor failed: #{inspect(error)}")
      :ok
  end

  def ingest(_status), do: :ok

  defp decode_message(message, agent_uid) when is_binary(message) do
    case Jason.decode(message) do
      {:ok, payload} when is_map(payload) ->
        {:ok, payload}

      {:error, error} ->
        :telemetry.execute(
          [:serviceradar, :plugins, :addon_status_ingestor, :decode_failed],
          %{count: 1, bytes: byte_size(message)},
          %{agent_uid: agent_uid}
        )

        Logger.warning(
          "AddonStatusIngestor failed to decode agent capability status for #{agent_uid} (#{byte_size(message)} bytes): #{inspect(error)}"
        )

        :error

      _other ->
        :error
    end
  end

  defp decode_message(message, _agent_uid) when is_map(message), do: {:ok, message}
  defp decode_message(_message, _agent_uid), do: :error

  defp addon_sidecar?(%{"name" => name}) when is_binary(name),
    do: String.starts_with?(name, @addon_prefix)

  defp addon_sidecar?(_sidecar), do: false

  defp upsert_addon_status(sidecar, agent_uid, reported_at, actor) do
    addon_id = sidecar |> Map.get("name", "") |> String.replace_prefix(@addon_prefix, "")
    state = sidecar |> Map.get("state", "") |> to_string()

    if addon_id != "" and byte_size(addon_id) <= @max_identifier_bytes and state != "" do
      state = bounded_identifier(state, agent_uid, addon_id, :state) || "[unknown]"

      attrs = %{
        agent_uid: agent_uid,
        addon_id: addon_id,
        state: state,
        # Degraded is a running add-on that reported something to fix, such as
        # a configured capture interface absent on its host.
        active: state in ["running", "degraded"],
        degradation_reason:
          bounded_error(
            Map.get(sidecar, "last_error") || Map.get(sidecar, "lastError"),
            agent_uid,
            addon_id,
            :degradation_reason
          ),
        pid: positive_integer_or_nil(Map.get(sidecar, "pid")),
        restart_count:
          non_negative_integer(
            Map.get(sidecar, "restart_count") || Map.get(sidecar, "restartCount")
          ),
        last_health_at:
          unix_nanos_to_datetime(
            Map.get(sidecar, "last_health_at") || Map.get(sidecar, "lastHealthAt")
          ),
        version: bounded_identifier(Map.get(sidecar, "version"), agent_uid, addon_id, :version),
        arch: bounded_identifier(Map.get(sidecar, "arch"), agent_uid, addon_id, :arch),
        desired_version:
          bounded_identifier(
            Map.get(sidecar, "desired_version") || Map.get(sidecar, "desiredVersion"),
            agent_uid,
            addon_id,
            :desired_version
          ),
        apply_error:
          bounded_error(
            Map.get(sidecar, "apply_error") || Map.get(sidecar, "applyError"),
            agent_uid,
            addon_id,
            :apply_error
          ),
        apply_disposition:
          bounded_disposition(
            Map.get(sidecar, "apply_disposition") || Map.get(sidecar, "applyDisposition"),
            agent_uid,
            addon_id
          ),
        apply_observed_at:
          unix_nanos_to_datetime(
            Map.get(sidecar, "apply_observed_at") || Map.get(sidecar, "applyObservedAt")
          ),
        details: sanitize_details(Map.get(sidecar, "details")),
        reported_at: reported_at
      }

      AddonStatus
      |> Ash.Changeset.for_create(:report, attrs, actor: actor)
      |> Ash.create(actor: actor)
      |> case do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.warning("AddonStatus upsert failed for #{addon_id}: #{inspect(error)}")
      end
    end
  end

  defp bounded_identifier(value, agent_uid, addon_id, field) do
    case blank_to_nil(value) do
      nil ->
        nil

      trimmed when byte_size(trimmed) <= @max_identifier_bytes ->
        trimmed

      trimmed ->
        emit_invalid_field(agent_uid, addon_id, field, :overflowed, byte_size(trimmed))
        "[overflow:#{byte_size(trimmed)}_bytes]"
    end
  end

  defp bounded_error(value, agent_uid, addon_id, field) do
    case blank_to_nil(value) do
      nil ->
        nil

      trimmed when byte_size(trimmed) <= @max_error_bytes ->
        trimmed

      trimmed ->
        emit_invalid_field(agent_uid, addon_id, field, :overflowed, byte_size(trimmed))
        "[overflow:#{byte_size(trimmed)}_bytes]"
    end
  end

  defp bounded_disposition(value, agent_uid, addon_id) do
    case blank_to_nil(value) do
      nil ->
        nil

      trimmed when trimmed in @valid_dispositions ->
        trimmed

      trimmed when byte_size(trimmed) > @max_identifier_bytes ->
        emit_invalid_field(
          agent_uid,
          addon_id,
          :apply_disposition,
          :overflowed,
          byte_size(trimmed)
        )

        "[overflow:#{byte_size(trimmed)}_bytes]"

      _trimmed ->
        emit_invalid_field(agent_uid, addon_id, :apply_disposition, :unknown, 0)
        "[unknown]"
    end
  end

  @doc """
  Sanitizes optional add-on health `details` to a bounded scalar map while
  dropping any secret-named keys or PEM-bearing values.
  """
  @spec sanitize_details(term()) :: map()
  def sanitize_details(details) when is_map(details) do
    details
    |> Enum.reduce_while([], fn {raw_key, raw_value}, acc ->
      if length(acc) >= @max_detail_keys do
        {:halt, acc}
      else
        case sanitize_detail_entry(raw_key, raw_value) do
          {:ok, entry} -> {:cont, [entry | acc]}
          :drop -> {:cont, acc}
        end
      end
    end)
    |> Map.new()
  end

  def sanitize_details(_details), do: %{}

  defp sanitize_detail_entry(raw_key, raw_value) do
    with key when is_binary(key) <- normalize_detail_key(raw_key),
         false <- Regex.match?(@secret_detail_key_regex, key),
         {:ok, value} <- sanitize_detail_value(raw_value) do
      {:ok, {key, value}}
    else
      _ -> :drop
    end
  end

  defp normalize_detail_key(key) when is_binary(key) do
    trimmed = String.trim(key)

    if trimmed != "" and byte_size(trimmed) <= @max_detail_key_bytes do
      trimmed
    end
  end

  defp normalize_detail_key(key) when is_atom(key),
    do: key |> Atom.to_string() |> normalize_detail_key()

  defp normalize_detail_key(_key), do: nil

  defp sanitize_detail_value(value) when is_boolean(value) or is_nil(value), do: {:ok, value}
  defp sanitize_detail_value(value) when is_integer(value) or is_float(value), do: {:ok, value}

  defp sanitize_detail_value(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      String.contains?(trimmed, "-----BEGIN ") -> :drop
      byte_size(trimmed) <= @max_detail_value_bytes -> {:ok, trimmed}
      true -> :drop
    end
  end

  defp sanitize_detail_value(_value), do: :drop

  defp emit_invalid_field(agent_uid, addon_id, field, kind, bytes) do
    :telemetry.execute(
      [:serviceradar, :plugins, :addon_status_ingestor, :invalid_field],
      %{count: 1, bytes: bytes},
      %{agent_uid: agent_uid, addon_id: addon_id, field: field, kind: kind}
    )
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  defp positive_integer_or_nil(value) when is_integer(value) and value > 0, do: value
  defp positive_integer_or_nil(_value), do: nil

  defp non_negative_integer(value) when is_integer(value) and value >= 0, do: value
  defp non_negative_integer(_value), do: 0

  defp unix_nanos_to_datetime(value) when is_integer(value) and value > 0 do
    case DateTime.from_unix(value, :nanosecond) do
      {:ok, dt} -> DateTime.truncate(dt, :microsecond)
      _ -> nil
    end
  end

  defp unix_nanos_to_datetime(_value), do: nil
end
