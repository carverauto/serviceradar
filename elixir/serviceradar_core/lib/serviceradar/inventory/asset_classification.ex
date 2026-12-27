defmodule ServiceRadar.Inventory.AssetClassification do
  @moduledoc """
  Shared domain contract for passive DPI asset classification.

  Owns the closed `device_class` vocabulary, OCSF `type_id`/`type` mapping,
  bounded protocol/evidence normalization, summary extraction for API/UI
  callers, and manual operator overrides recorded at `manual` provenance rank.
  """

  import Ecto.Query

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Sync.AttributeStrength
  alias ServiceRadar.Repo

  @max_observed_protocols 32
  @max_evidence_entries 16
  @disagreement_confidence_cap 65

  @it_iot_classes ~w(
    printer ip_camera nvr voip_phone pbx network_switch router firewall
    nas media_device speaker mobile tablet laptop desktop server
    iot_sensor medical_iot unknown
  )

  @ot_classes ~w(
    plc rtu ied hmi scada_server bms_controller vfd_drive
    io_adapter opc_ua_server historian engineering_workstation
  )

  @allowed_device_classes MapSet.new(@it_iot_classes ++ @ot_classes)

  @ocsf_mapping %{
    "server" => {"Server", 1},
    "pbx" => {"Server", 1},
    "nvr" => {"Server", 1},
    "scada_server" => {"Server", 1},
    "opc_ua_server" => {"Server", 1},
    "historian" => {"Server", 1},
    "desktop" => {"Desktop", 2},
    "engineering_workstation" => {"Desktop", 2},
    "laptop" => {"Laptop", 3},
    "tablet" => {"Tablet", 4},
    "mobile" => {"Mobile", 5},
    "firewall" => {"Firewall", 9},
    "network_switch" => {"Switch", 10},
    "router" => {"Router", 12},
    "printer" => {"IOT", 7},
    "ip_camera" => {"IOT", 7},
    "voip_phone" => {"IOT", 7},
    "media_device" => {"IOT", 7},
    "speaker" => {"IOT", 7},
    "iot_sensor" => {"IOT", 7},
    "medical_iot" => {"IOT", 7},
    "plc" => {"IOT", 7},
    "rtu" => {"IOT", 7},
    "ied" => {"IOT", 7},
    "hmi" => {"IOT", 7},
    "bms_controller" => {"IOT", 7},
    "vfd_drive" => {"IOT", 7},
    "io_adapter" => {"IOT", 7},
    "nas" => {"Other", 99},
    "unknown" => {"Other", 99}
  }

  @classification_fields ~w(
    device_class
    purdue_level
    vendor_name
    model
    firmware_version
    observed_protocols
    classification_confidence
    classification_pack_version
    classification_rule_id
    classification_reason
    classification_source
    classification_evidence
    disagreement
    os_family
    role
  )

  @doc "All allowed semantic passive `device_class` values."
  @spec allowed_device_classes() :: [String.t()]
  def allowed_device_classes, do: @it_iot_classes ++ @ot_classes

  @doc "IT/IoT subset of allowed `device_class` values."
  @spec it_iot_classes() :: [String.t()]
  def it_iot_classes, do: @it_iot_classes

  @doc "OT/ICS/BMS subset of allowed `device_class` values."
  @spec ot_classes() :: [String.t()]
  def ot_classes, do: @ot_classes

  @doc "Maximum persisted `observed_protocols` entries."
  @spec max_observed_protocols() :: pos_integer()
  def max_observed_protocols, do: @max_observed_protocols

  @doc "Maximum persisted `classification_evidence` entries."
  @spec max_evidence_entries() :: pos_integer()
  def max_evidence_entries, do: @max_evidence_entries

  @doc "Confidence ceiling applied when high-weight evidence families disagree."
  @spec disagreement_confidence_cap() :: pos_integer()
  def disagreement_confidence_cap, do: @disagreement_confidence_cap

  @doc "Classification field keys exposed in APIs and SRQL."
  @spec classification_fields() :: [String.t()]
  def classification_fields, do: @classification_fields

  @doc "True when `value` is a recognized semantic `device_class`."
  @spec valid_device_class?(term()) :: boolean()
  def valid_device_class?(value) when is_binary(value) do
    MapSet.member?(@allowed_device_classes, normalize_token(value))
  end

  def valid_device_class?(_value), do: false

  @doc "Normalizes a `device_class` string, falling back to `\"unknown\"`."
  @spec normalize_device_class(term()) :: String.t()
  def normalize_device_class(value) when is_binary(value) do
    normalized = normalize_token(value)
    if MapSet.member?(@allowed_device_classes, normalized), do: normalized, else: "unknown"
  end

  def normalize_device_class(_value), do: "unknown"

  @doc "Maps a semantic `device_class` to its OCSF `{type, type_id}` tuple."
  @spec ocsf_type_for_class(term()) :: {String.t(), integer()}
  def ocsf_type_for_class(device_class) do
    Map.get(@ocsf_mapping, normalize_device_class(device_class), {"Other", 99})
  end

  @doc "Validates and normalizes a Purdue level integer (`0..5`)."
  @spec normalize_purdue_level(term()) :: 0..5 | nil
  def normalize_purdue_level(level) when is_integer(level) and level in 0..5, do: level

  def normalize_purdue_level(level) when is_binary(level) do
    case Integer.parse(String.trim(level)) do
      {parsed, ""} when parsed in 0..5 -> parsed
      _ -> nil
    end
  end

  def normalize_purdue_level(_level), do: nil

  @doc "Clamps a confidence score to `0..100`."
  @spec normalize_confidence(term()) :: 0..100 | nil
  def normalize_confidence(value) when is_integer(value) do
    value |> max(0) |> min(100)
  end

  def normalize_confidence(value) when is_float(value) do
    value |> round() |> max(0) |> min(100)
  end

  def normalize_confidence(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} -> normalize_confidence(parsed)
      _ -> nil
    end
  end

  def normalize_confidence(_value), do: nil

  @doc "Deduplicates, sorts, and caps observed protocol names at #{@max_observed_protocols}."
  @spec normalize_protocols(term()) :: [String.t()]
  def normalize_protocols(protocols) when is_list(protocols) do
    protocols
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&normalize_token/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.take(@max_observed_protocols)
  end

  def normalize_protocols(_protocols), do: []

  @doc """
  Normalizes and bounds `classification_evidence` to at most #{@max_evidence_entries} entries,
  retaining the highest-weight and most-recent entries.
  """
  @spec normalize_evidence(term()) :: [map()]
  def normalize_evidence(entries) when is_list(entries) do
    entries
    |> Enum.filter(&is_map/1)
    |> Enum.map(&normalize_evidence_entry/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(fn entry ->
      {-(entry["weight"] || 0), -observed_sort_key(entry["observed_at"]), entry["family"] || "",
       entry["rule_id"] || ""}
    end)
    |> Enum.take(@max_evidence_entries)
  end

  def normalize_evidence(_entries), do: []

  defp normalize_evidence_entry(entry) do
    family = get_string(entry, ["family", :family])
    rule_id = get_string(entry, ["rule_id", :rule_id])

    if is_nil(family) and is_nil(rule_id) do
      nil
    else
      %{
        "family" => family || "unknown",
        "signal" => get_string(entry, ["signal", :signal]),
        "rule_id" => rule_id || "",
        "weight" => normalize_confidence(Map.get(entry, "weight", Map.get(entry, :weight))) || 0,
        "asset_class" => normalize_optional_class(entry),
        "vendor_name" => get_string(entry, ["vendor_name", :vendor_name]),
        "observed_at" => normalize_observed_at(entry),
        "disagreement" =>
          Map.get(entry, "disagreement", Map.get(entry, :disagreement, false)) == true
      }
    end
  end

  defp normalize_optional_class(entry) do
    case get_string(entry, ["asset_class", :asset_class, "device_class", :device_class]) do
      nil -> nil
      value -> normalize_device_class(value)
    end
  end

  defp normalize_observed_at(entry) do
    cond do
      is_binary(val = Map.get(entry, "observed_at", Map.get(entry, :observed_at))) ->
        val

      is_integer(
        ns = Map.get(entry, "observed_at_unix_nano", Map.get(entry, :observed_at_unix_nano))
      ) and
          ns > 0 ->
        case DateTime.from_unix(ns, :nanosecond) do
          {:ok, dt} -> DateTime.to_iso8601(dt)
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp observed_sort_key(nil), do: 0

  defp observed_sort_key(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :nanosecond)
      _ -> 0
    end
  end

  @doc """
  Extracts the API-ready passive classification summary from a device struct or map.
  Returns nil-safe defaults for unclassified devices (`observed_protocols: []`,
  `classification_evidence: []`).
  """
  @spec summary(map()) :: map()
  def summary(device) when is_map(device) do
    metadata = Map.get(device, :metadata) || Map.get(device, "metadata") || %{}
    passive = Map.get(metadata, "passive_classification") || %{}

    evidence =
      normalize_evidence(metadata["classification_evidence"] || passive["evidence_sources"])

    disagreement =
      passive["disagreement"] == true or Enum.any?(evidence, &(&1["disagreement"] == true))

    protocols =
      normalize_protocols(metadata["observed_protocols"] || passive["observed_protocols"])

    %{
      "uid" => Map.get(device, :uid) || Map.get(device, "uid"),
      "device_class" => metadata["device_class"] || passive["device_class"],
      "purdue_level" =>
        normalize_purdue_level(metadata["purdue_level"] || passive["purdue_level"]),
      "vendor_name" =>
        Map.get(device, :vendor_name) || Map.get(device, "vendor_name") || passive["vendor_name"],
      "model" => Map.get(device, :model) || Map.get(device, "model") || passive["model"],
      "firmware_version" => metadata["firmware_version"] || passive["firmware_version"],
      "os_family" => metadata["os_family"] || passive["os_family"],
      "role" => metadata["device_role"] || passive["role"],
      "observed_protocols" => protocols,
      "classification_confidence" =>
        normalize_confidence(metadata["classification_confidence"] || passive["confidence"]),
      "classification_pack_version" =>
        metadata["classification_pack_version"] || passive["rule_pack_version"],
      "classification_rule_id" => metadata["classification_rule_id"],
      "classification_reason" => metadata["classification_reason"],
      "classification_source" => metadata["classification_source"],
      "classification_evidence" => evidence,
      "disagreement" => disagreement,
      "attribute_provenance" =>
        Map.get(device, :attribute_provenance) || Map.get(device, "attribute_provenance") || %{}
    }
  end

  @doc """
  Validates manual classification override parameters.
  """
  @spec validate_override_params(map()) :: {:ok, map()} | {:error, String.t()}
  def validate_override_params(params) when is_map(params) do
    with {:ok, device_class} <- validate_optional_class(params["device_class"]),
         {:ok, purdue_level} <- validate_optional_purdue(params["purdue_level"]),
         {:ok, vendor_name} <- validate_optional_text(params["vendor_name"], "vendor_name", 128),
         {:ok, model} <- validate_optional_text(params["model"], "model", 128),
         {:ok, firmware_version} <-
           validate_optional_text(params["firmware_version"], "firmware_version", 128),
         {:ok, reason} <- validate_optional_text(params["reason"], "reason", 256) do
      override =
        %{
          device_class: device_class,
          purdue_level: purdue_level,
          vendor_name: vendor_name,
          model: model,
          firmware_version: firmware_version,
          reason: reason
        }
        |> Enum.reject(fn {k, v} -> k == :reason or is_nil(v) end)
        |> Map.new()

      if map_size(override) == 0 do
        {:error,
         "at least one of device_class, purdue_level, vendor_name, model, or firmware_version is required"}
      else
        {:ok, Map.put(override, :reason, reason || "manual operator override")}
      end
    end
  end

  def validate_override_params(_params), do: {:error, "invalid override payload"}

  @doc """
  Applies a manual classification override at `manual` provenance rank so
  subsequent passive classifications cannot overwrite operator corrections.
  """
  @spec apply_override(String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, :not_found | {:invalid, String.t()} | term()}
  def apply_override(uid, params, opts \\ []) when is_binary(uid) do
    with {:ok, override} <- validate_override_params(params),
         {:ok, device} <- fetch_device(uid, opts) do
      metadata =
        (device.metadata || %{})
        |> maybe_put_meta("device_class", override[:device_class])
        |> maybe_put_meta("purdue_level", override[:purdue_level])
        |> maybe_put_meta("firmware_version", override[:firmware_version])
        |> Map.put("classification_source", "manual")
        |> Map.put("classification_rule_id", "manual_override")
        |> Map.put("classification_confidence", 100)
        |> Map.put("classification_reason", override[:reason])

      provenance = device.attribute_provenance || %{}

      {type, type_id, provenance} =
        case override[:device_class] do
          nil ->
            {device.type, device.type_id, provenance}

          class ->
            {ocsf_type, ocsf_type_id} = ocsf_type_for_class(class)

            {ocsf_type, ocsf_type_id,
             Map.put(provenance, "type", AttributeStrength.tag("type", :manual, "manual"))}
        end

      {vendor_name, model, provenance} =
        if Map.has_key?(override, :vendor_name) or Map.has_key?(override, :model) do
          {
            Map.get(override, :vendor_name, device.vendor_name),
            Map.get(override, :model, device.model),
            Map.put(provenance, "vendor", AttributeStrength.tag("vendor", :manual, "manual"))
          }
        else
          {device.vendor_name, device.model, provenance}
        end

      now = DateTime.utc_now()

      {count, _} =
        Repo.update_all(from(d in Device, where: d.uid == ^uid and is_nil(d.deleted_at)),
          set: [
            type: type,
            type_id: type_id,
            vendor_name: vendor_name,
            model: model,
            metadata: metadata,
            attribute_provenance: provenance,
            modified_time: now
          ]
        )

      if count == 0 do
        {:error, :not_found}
      else
        {:ok,
         summary(%{
           device
           | type: type,
             type_id: type_id,
             vendor_name: vendor_name,
             model: model,
             metadata: metadata,
             attribute_provenance: provenance
         })}
      end
    else
      {:error, reason} when is_binary(reason) -> {:error, {:invalid, reason}}
      error -> error
    end
  end

  defp fetch_device(uid, opts) do
    actor = Keyword.get(opts, :actor) || SystemActor.system(:asset_classification)

    case Device.get_by_uid(uid, false, actor: actor) do
      {:ok, %Device{} = device} -> {:ok, device}
      {:ok, nil} -> {:error, :not_found}
      {:error, %Ash.Error.Query.NotFound{}} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_optional_class(nil), do: {:ok, nil}
  defp validate_optional_class(""), do: {:ok, nil}

  defp validate_optional_class(value) when is_binary(value) do
    normalized = normalize_token(value)

    if MapSet.member?(@allowed_device_classes, normalized) do
      {:ok, normalized}
    else
      {:error, "unsupported device_class #{inspect(value)}"}
    end
  end

  defp validate_optional_class(_value), do: {:error, "device_class must be a string"}

  defp validate_optional_purdue(nil), do: {:ok, nil}
  defp validate_optional_purdue(""), do: {:ok, nil}

  defp validate_optional_purdue(value) do
    case normalize_purdue_level(value) do
      nil -> {:error, "purdue_level must be an integer between 0 and 5"}
      level -> {:ok, level}
    end
  end

  defp validate_optional_text(nil, _field, _max), do: {:ok, nil}
  defp validate_optional_text("", _field, _max), do: {:ok, nil}

  defp validate_optional_text(value, field, max) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" -> {:ok, nil}
      String.length(trimmed) > max -> {:error, "#{field} exceeds maximum length #{max}"}
      true -> {:ok, trimmed}
    end
  end

  defp validate_optional_text(_value, field, _max), do: {:error, "#{field} must be a string"}

  defp maybe_put_meta(map, _key, nil), do: map
  defp maybe_put_meta(map, key, value), do: Map.put(map, key, value)

  defp get_string(map, keys) do
    Enum.find_value(keys, fn key ->
      case Map.get(map, key) do
        value when is_binary(value) ->
          trimmed = String.trim(value)
          if trimmed == "", do: nil, else: trimmed

        _ ->
          nil
      end
    end)
  end

  defp normalize_token(value) do
    value
    |> String.trim()
    |> String.downcase()
  end
end
