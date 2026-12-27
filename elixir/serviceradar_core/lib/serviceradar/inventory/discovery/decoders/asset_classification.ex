defmodule ServiceRadar.Inventory.Discovery.Decoders.AssetClassification do
  @moduledoc """
  Decodes a `serviceradar.netprobe.asset_classification.v1` payload into
  enrichment-only device observations.

  Registered `:enrichment_only` with `subject: :observed_host` and
  `SourcePolicy.observer_agent_source?/1` enforced so the reporting collector's
  `agent_id` never collapses observed peers onto the collector device.

  Identity safety rules enforced here:
    * Never sets `agent_id`, `gateway_id`, `partition`, or `source` from payload
      bytes -- `DiscoveryIngestor` stamps those from attested status metadata.
    * Locally administered (randomized) MAC addresses are stripped so they can
      never anchor a canonical device or trigger a merge.
    * Optional `captured_hostname` is passed strictly as a display attribute at
      `:observed` strength, never as an identity or merge key.
    * `observed_protocols` (max 32) and `classification_evidence` (max 16) are
      bounded before entering `SyncIngestorQueue`.
  """

  alias ServiceRadar.Inventory.AssetClassification
  alias ServiceRadar.Inventory.Identity.Mac

  @schema "serviceradar.netprobe.asset_classification.v1"
  @max_payload_bytes 4_194_304

  @type observation :: %{optional(String.t()) => term()}
  @type stats :: %{atom() => non_neg_integer()}

  @spec decode(binary()) :: {:ok, [observation()], stats()} | {:error, term()}
  def decode(payload) when is_binary(payload) do
    if byte_size(payload) > @max_payload_bytes do
      {:error, :payload_too_large}
    else
      with {:ok, decoded} <- safe_decode_json(payload),
           :ok <- validate_envelope_schema(decoded),
           {:ok, raw_observations} <- extract_observations(decoded) do
        {observations, stats} = translate(raw_observations, decoded)
        {:ok, observations, stats}
      end
    end
  end

  def decode(_payload), do: {:error, :invalid_payload}

  defp safe_decode_json(payload) do
    case Jason.decode(payload) do
      {:ok, map} when is_map(map) -> {:ok, map}
      {:ok, _} -> {:error, :invalid_payload_shape}
      {:error, reason} -> {:error, {:decode_failed, Exception.message(reason)}}
    end
  end

  defp validate_envelope_schema(%{"schema" => @schema}), do: :ok
  defp validate_envelope_schema(%{"schema" => other}), do: {:error, {:unexpected_schema, other}}
  defp validate_envelope_schema(_), do: :ok

  defp extract_observations(%{"observations" => list}) when is_list(list), do: {:ok, list}
  defp extract_observations(_), do: {:error, :missing_observations}

  defp translate(raw_observations, batch) do
    batch_pack_version = trim(batch["rule_pack_version"])
    batch_pack_sha256 = trim(batch["rule_pack_sha256"])

    {acc, stats} =
      Enum.reduce(
        raw_observations,
        {[],
         %{
           entries: 0,
           observations: 0,
           skipped_no_anchor: 0,
           randomized_mac_stripped: 0
         }},
        fn raw, {acc, stats} ->
          stats = Map.update!(stats, :entries, &(&1 + 1))

          case translate_one(raw, batch_pack_version, batch_pack_sha256) do
            {:ok, obs, stripped?} ->
              stats =
                stats
                |> Map.update!(:observations, &(&1 + 1))
                |> maybe_bump(:randomized_mac_stripped, stripped?)

              {[obs | acc], stats}

            {:skip, reason, stripped?} ->
              stats =
                stats
                |> Map.update(reason, 1, &(&1 + 1))
                |> maybe_bump(:randomized_mac_stripped, stripped?)

              {acc, stats}
          end
        end
      )

    {Enum.reverse(acc), stats}
  end

  defp translate_one(raw, batch_pack_version, batch_pack_sha256) when is_map(raw) do
    raw_mac = trim(raw["mac"])
    ip = trim(raw["ip"])
    {mac, stripped?} = sanitize_mac(raw_mac)

    if mac == "" and ip == "" do
      {:skip, :skipped_no_anchor, stripped?}
    else
      device_class =
        AssetClassification.normalize_device_class(raw["asset_class"] || raw["device_class"])

      purdue_level = AssetClassification.normalize_purdue_level(raw["purdue_level"])
      confidence = AssetClassification.normalize_confidence(raw["confidence"]) || 0
      protocols = AssetClassification.normalize_protocols(raw["observed_protocols"])
      evidence = AssetClassification.normalize_evidence(raw["evidence_sources"])

      disagreement? =
        raw["disagreement"] == true or Enum.any?(evidence, &(&1["disagreement"] == true))

      pack_version = non_empty(raw["rule_pack_version"], batch_pack_version)
      pack_sha256 = non_empty(raw["rule_pack_sha256"], batch_pack_sha256)
      captured_hostname = non_empty(raw["captured_hostname"], nil)

      passive_classification =
        %{
          "device_class" => device_class,
          "purdue_level" => purdue_level,
          "vendor_name" => non_empty(raw["vendor_name"], nil),
          "model" => non_empty(raw["model"], nil),
          "os_family" => non_empty(raw["os_family"], nil),
          "firmware_version" => non_empty(raw["firmware_version"], nil),
          "role" => non_empty(raw["role"], nil),
          "confidence" => confidence,
          "disagreement" => disagreement?,
          "observed_protocols" => protocols,
          "matched_rule_ids" => normalize_rule_ids(raw["matched_rule_ids"]),
          "evidence_sources" => evidence,
          "rule_pack_version" => pack_version,
          "rule_pack_sha256" => pack_sha256,
          "observed_at_unix_nano" => raw["observed_at_unix_nano"]
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()

      metadata =
        %{
          "passive_classification" => passive_classification,
          "device_class" => device_class,
          "observed_protocols" => protocols,
          "classification_confidence" => confidence,
          "classification_evidence" => evidence,
          "classification_source" => "netprobe_asset_classification"
        }
        |> maybe_put("purdue_level", purdue_level)
        |> maybe_put("firmware_version", non_empty(raw["firmware_version"], nil))
        |> maybe_put("os_family", non_empty(raw["os_family"], nil))
        |> maybe_put("device_role", non_empty(raw["role"], nil))
        |> maybe_put("classification_pack_version", pack_version)
        |> maybe_put("classification_rule_id", first_rule_id(raw["matched_rule_ids"]))
        |> maybe_put("classification_reason", rule_reason(raw["matched_rule_ids"], pack_version))
        |> maybe_put("mac", non_empty(mac, nil))
        |> maybe_put("interface_index", raw["interface_index"])

      obs =
        %{"metadata" => metadata}
        |> maybe_put("ip", non_empty(ip, nil))
        |> maybe_put("mac", non_empty(mac, nil))
        |> maybe_put("hostname", captured_hostname)

      {:ok, obs, stripped?}
    end
  end

  defp translate_one(_raw, _batch_pack_version, _batch_pack_sha256),
    do: {:skip, :skipped_no_anchor, false}

  defp sanitize_mac(""), do: {"", false}

  defp sanitize_mac(mac) do
    if Mac.locally_administered_mac?(mac) do
      {"", true}
    else
      {mac, false}
    end
  end

  defp normalize_rule_ids(ids) when is_list(ids) do
    ids
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.take(AssetClassification.max_evidence_entries())
  end

  defp normalize_rule_ids(_), do: []

  defp first_rule_id(ids) do
    ids |> normalize_rule_ids() |> List.first()
  end

  defp rule_reason(ids, pack_version) do
    case first_rule_id(ids) do
      nil ->
        nil

      rule_id when is_binary(pack_version) and pack_version != "" ->
        "rule_pack:#{pack_version}:#{rule_id}"

      rule_id ->
        "rule:#{rule_id}"
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_bump(stats, _key, false), do: stats
  defp maybe_bump(stats, key, true), do: Map.update!(stats, key, &(&1 + 1))

  defp non_empty(value, fallback) do
    case trim(value) do
      "" -> fallback
      trimmed -> trimmed
    end
  end

  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()
end
