defmodule ServiceRadar.Inventory.ClassificationRulePack do
  @moduledoc """
  Loads, verifies, and evaluates the shared versioned JSON passive asset
  classification rule pack alongside `serviceradar-netprobe`.

  Verifies a detached SHA-256 digest over the exact file bytes under bounded
  size and nesting limits. Carries no OUI table; IEEE OUI lookup remains solely
  in `ServiceRadar.Inventory.Sync.MacVendor`.
  """

  alias ServiceRadar.Inventory.AssetClassification
  alias ServiceRadar.Inventory.Identity.Mac

  @default_rule_pack_id "serviceradar-passive-default"
  @max_chain_signals 20
  @max_pack_bytes 2_097_152
  @max_rules 4096
  @max_nesting_depth 12
  @supported_schema_version 1
  @disagreement_authority_threshold 65

  @family_authority %{
    "ot_identity" => 95,
    "snmp" => 90,
    "rtsp_onvif" => 85,
    "dhcp" => 80,
    "ipp_jetdirect" => 78,
    "sip_sdp" => 76,
    "mdns" => 75,
    "ssdp" => 70,
    "nbns" => 65,
    "llmnr" => 63,
    "l7_banner" => 60,
    "tls_ja4" => 55,
    "ssh_hassh" => 50,
    "tcp_p0f" => 45,
    "oui" => 20,
    "l7_protocol" => 15
  }

  @evidence_families ~w(
    ot_identity
    rtsp_onvif
    dhcp
    mdns
    ssdp
    tls_ja4
    ssh_hassh
    tcp_p0f
    oui
  )

  # Distinct, mutually-exclusive device-class ecosystems used to detect mDNS
  # reflectors/proxies (e.g. UniFi/Avahi relaying services across VLANs).
  @mdns_reflector_ecosystems [
    MapSet.new(~w(_ipp._tcp _ipps._tcp _printer._tcp _pdl-datastream._tcp)),
    MapSet.new(~w(_airplay._tcp _raop._tcp _googlecast._tcp _sonos._tcp)),
    MapSet.new(~w(_hap._tcp _hap._udp _matter._tcp _matterd._udp _hue._tcp _meshcop._udp)),
    MapSet.new(~w(_adisk._tcp)),
    MapSet.new(~w(_companion-link._tcp _sleep-proxy._udp))
  ]

  @infra_device_roles MapSet.new(
                        ~w(router gateway switch switch_l2 firewall access_point ap ap_bridge)
                      )
  @infra_device_types MapSet.new(~w(router switch firewall access_point))

  @doc "Default identifier emitted in `metadata.classification_chain.rule_pack_id`."
  @spec default_rule_pack_id() :: String.t()
  def default_rule_pack_id, do: @default_rule_pack_id

  @doc "Maximum number of signal entries stored in `metadata.classification_chain.signals`."
  @spec max_chain_signals() :: pos_integer()
  def max_chain_signals, do: @max_chain_signals

  @doc "Canonical passive evidence family authority ordering map (higher wins)."
  @spec family_authority() :: %{optional(String.t()) => pos_integer()}
  def family_authority, do: @family_authority

  @doc "Ordered list of primary passive evidence families."
  @spec evidence_families() :: [String.t()]
  def evidence_families, do: @evidence_families

  @doc "Maps a 0..100 integer confidence (or 0.0..1.0 float) to its tier string."
  @spec confidence_tier(number() | nil) :: String.t()
  def confidence_tier(nil), do: "none"
  def confidence_tier(conf) when is_float(conf) and conf >= 0.85, do: "high"
  def confidence_tier(conf) when is_float(conf) and conf >= 0.60, do: "medium"
  def confidence_tier(conf) when is_float(conf) and conf > 0.0, do: "low"
  def confidence_tier(conf) when is_integer(conf) and conf >= 85, do: "high"
  def confidence_tier(conf) when is_integer(conf) and conf >= 60, do: "medium"
  def confidence_tier(conf) when is_integer(conf) and conf >= 1, do: "low"
  def confidence_tier(_conf), do: "none"

  @type t :: %{
          schema_version: pos_integer(),
          pack_version: String.t(),
          sha256: String.t(),
          rules: [map()]
        }

  @doc "Loads and verifies the bundled JSON rule pack from `priv/device_enrichment/`."
  @spec load_bundled() :: {:ok, t()} | {:error, term()}
  def load_bundled do
    dir = Path.join([to_string(:code.priv_dir(:serviceradar_core)), "device_enrichment"])
    pack_path = Path.join(dir, "asset_classification_rules.json")
    digest_path = pack_path <> ".sha256"

    with {:ok, raw} <- read_bounded(pack_path),
         {:ok, expected_sha} <- read_digest(digest_path) do
      load_from_json(raw, expected_sha)
    end
  end

  @doc "Parses and validates a JSON rule pack against its detached SHA-256 hex digest."
  @spec load_from_json(binary(), String.t()) :: {:ok, t()} | {:error, term()}
  def load_from_json(raw, expected_sha256) when is_binary(raw) and is_binary(expected_sha256) do
    actual_sha = :sha256 |> :crypto.hash(raw) |> Base.encode16(case: :lower)
    expected = expected_sha256 |> String.trim() |> String.downcase()

    cond do
      byte_size(raw) > @max_pack_bytes ->
        {:error, :pack_too_large}

      expected == "" ->
        {:error, :missing_digest}

      byte_size(actual_sha) != byte_size(expected) or
          not :crypto.hash_equals(actual_sha, expected) ->
        {:error, {:digest_mismatch, %{expected: expected, actual: actual_sha}}}

      true ->
        decode_and_validate(raw, actual_sha)
    end
  end

  defp decode_and_validate(raw, sha256) do
    with {:ok, decoded} <- Jason.decode(raw),
         :ok <- check_depth(decoded, 0),
         :ok <- validate_header(decoded),
         {:ok, rules} <- validate_rules(decoded["rules"]) do
      sorted = Enum.sort_by(rules, fn rule -> {-rule.priority, rule.id} end)

      {:ok,
       %{
         schema_version: decoded["schema_version"],
         pack_version: String.trim(decoded["pack_version"]),
         sha256: sha256,
         rules: sorted
       }}
    end
  end

  @doc """
  Returns true when an mDNS observation looks like a cross-VLAN reflector/proxy
  (such as UniFi or Avahi) rather than a single-purpose endpoint.

  Accepts a normalized evaluation context map, a list of service-type strings,
  or a comma/whitespace-separated service-type string.
  """
  @spec mdns_reflector?(map() | [String.t()] | String.t() | nil) :: boolean()
  def mdns_reflector?(ctx) when is_map(ctx) do
    infra_device_context?(ctx) or
      mdns_reflector?(ctx["mdns_services"] || ctx["mdns.service_types"])
  end

  def mdns_reflector?(services) when is_binary(services) do
    services
    |> String.split(~r/[,\s]+/, trim: true)
    |> mdns_reflector?()
  end

  def mdns_reflector?(services) when is_list(services) do
    normalized =
      services
      |> Enum.filter(&is_binary/1)
      |> Enum.map(fn s -> s |> String.trim() |> String.downcase() end)
      |> Enum.reject(&(&1 == ""))

    ecosystem_count =
      Enum.count(@mdns_reflector_ecosystems, fn ecosystem ->
        Enum.any?(normalized, fn service ->
          MapSet.member?(ecosystem, service) or
            Enum.any?(ecosystem, &String.starts_with?(service, &1 <> "."))
        end)
      end)

    ecosystem_count >= 3
  end

  def mdns_reflector?(_other), do: false

  defp infra_device_context?(ctx) do
    role = normalize_infra_token(ctx["device_role"] || ctx["role"])
    type = normalize_infra_token(ctx["type"] || ctx["device_type"])

    MapSet.member?(@infra_device_roles, role) or MapSet.member?(@infra_device_types, type)
  end

  defp normalize_infra_token(value) when is_binary(value) do
    value
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "_")
    |> String.trim("_")
  end

  defp normalize_infra_token(_value), do: ""

  @doc """
  Evaluates a loaded pack against normalized context signals derived from
  passive DPI observations, SNMP metadata, mDNS, Recog, and `MacVendor` OUI.
  """
  @spec evaluate(t(), map()) :: map() | nil
  def evaluate(%{rules: rules, pack_version: pack_version}, ctx) when is_map(ctx) do
    randomized_mac? = randomized_mac_context?(ctx)
    mdns_reflector? = mdns_reflector?(ctx)

    matches =
      rules
      |> Enum.filter(fn rule ->
        not (randomized_mac? and rule.family == "oui") and
          not (mdns_reflector? and bare_mdns_service_rule?(rule)) and
          rule_matches?(rule, ctx)
      end)
      |> Enum.uniq_by(& &1.family)

    case matches do
      [] ->
        nil

      _ ->
        sorted =
          Enum.sort_by(matches, fn rule ->
            {-Map.get(@family_authority, rule.family, 15), -rule.priority, -rule.confidence,
             rule.id}
          end)

        winner = hd(sorted)
        winning_class = winner.set["asset_class"] || "unknown"
        winning_vendor = winner.set["vendor_name"]
        disagreement? = has_disagreement?(tl(sorted), winning_class, winning_vendor)

        base_confidence = winner.confidence

        corroborated? =
          Enum.any?(tl(sorted), fn r -> (r.set["asset_class"] || "unknown") == winning_class end)

        confidence =
          base_confidence
          |> then(&if(corroborated?, do: min(&1 + 5, 95), else: &1))
          |> then(
            &if(disagreement?,
              do: min(&1, AssetClassification.disagreement_confidence_cap()),
              else: &1
            )
          )

        evidence =
          sorted
          |> Enum.map(fn rule ->
            entry_disagrees? =
              entry_disagrees?(rule, winning_class, winning_vendor)

            %{
              "family" => rule.family,
              "signal" => rule.signal_hint,
              "rule_id" => rule.id,
              "weight" => rule.confidence,
              "asset_class" => rule.set["asset_class"],
              "vendor_name" => rule.set["vendor_name"],
              "disagreement" => entry_disagrees?,
              "observed_at" => ctx["observed_at"]
            }
          end)
          |> AssetClassification.normalize_evidence()

        classification_chain =
          build_chain(
            sorted,
            winner,
            pack_version,
            confidence,
            winning_class,
            winning_vendor,
            ctx
          )

        {ocsf_type, ocsf_type_id} = AssetClassification.ocsf_type_for_class(winning_class)

        %{
          vendor_name: winning_vendor,
          model: winner.set["model"],
          type: winner.set["type"] || ocsf_type,
          type_id: winner.set["type_id"] || ocsf_type_id,
          device_class: AssetClassification.normalize_device_class(winning_class),
          purdue_level: AssetClassification.normalize_purdue_level(winner.set["purdue_level"]),
          os_family: winner.set["os_family"],
          firmware_version: winner.set["firmware_version"],
          role: winner.set["role"],
          rule_id: winner.id,
          confidence: confidence,
          reason: "rule_pack:#{pack_version}:#{winner.id}",
          source: "rule_pack",
          pack_version: pack_version,
          disagreement: disagreement?,
          evidence: evidence,
          classification_chain: classification_chain
        }
    end
  end

  def evaluate(_pack, _ctx), do: nil

  defp randomized_mac_context?(ctx) do
    ctx["mac_randomized"] == true or
      (is_binary(ctx["mac"]) and Mac.locally_administered_mac?(ctx["mac"]))
  end

  defp bare_mdns_service_rule?(%{family: "mdns", id: id}) when is_binary(id) do
    String.starts_with?(id, "mdns-service-")
  end

  defp bare_mdns_service_rule?(%{family: "mdns", match: match}) when is_map(match) do
    is_list(match["mdns_services_contains"]) and map_size(match) == 1
  end

  defp bare_mdns_service_rule?(_rule), do: false

  defp entry_disagrees?(rule, winning_class, winning_vendor) do
    (is_binary(rule.set["asset_class"]) and rule.set["asset_class"] != winning_class) or
      (is_binary(rule.set["vendor_name"]) and is_binary(winning_vendor) and
         String.downcase(rule.set["vendor_name"]) != String.downcase(winning_vendor))
  end

  defp build_chain(sorted, winner, pack_version, confidence, winning_class, winning_vendor, ctx) do
    decided_at = ctx["observed_at"] || DateTime.to_iso8601(DateTime.utc_now())

    signals =
      sorted
      |> Enum.map(fn rule ->
        authority_weight = Map.get(@family_authority, rule.family, 15)

        %{
          "family" => rule.family,
          "signal" => rule.signal_hint || rule.family,
          "value" => signal_value(rule, ctx),
          "rule_id" => rule.id,
          "authority_weight" => Float.round(authority_weight / 100.0, 2),
          "confidence" => Float.round(rule.confidence / 100.0, 2),
          "selected" => rule.id == winner.id,
          "disagreement" => entry_disagrees?(rule, winning_class, winning_vendor),
          "source_agent_id" => ctx["source_agent_id"],
          "interface" => ctx["interface"],
          "observed_at" => ctx["observed_at"]
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()
      end)
      |> Enum.sort_by(fn entry ->
        {-(entry["authority_weight"] || 0.0), -observed_sort_key(entry["observed_at"]),
         entry["family"] || "", entry["rule_id"] || ""}
      end)
      |> Enum.take(@max_chain_signals)

    %{
      "rule_pack_id" => @default_rule_pack_id,
      "rule_pack_version" => pack_version,
      "confidence_tier" => confidence_tier(confidence),
      "winning_family" => winner.family,
      "winning_rule_id" => winner.id,
      "decided_at" => decided_at,
      "signals" => signals
    }
  end

  defp signal_value(%{signal_hint: hint}, ctx) do
    case hint do
      "protocols_contains" -> format_signal_value(ctx["observed_protocols"])
      "dhcp_vendor_class_contains" -> format_signal_value(ctx["dhcp_vendor_class"])
      "dhcp_prl_exact" -> format_signal_value(ctx["dhcp_prl_csv"])
      "ssdp_target_contains" -> format_signal_value(ctx["ssdp_target_type"])
      "ssdp_server_contains" -> format_signal_value(ctx["ssdp_server"])
      "nbns_roles_contains" -> format_signal_value(ctx["nbns_roles"])
      "onvif_types_contains" -> format_signal_value(ctx["onvif_types"])
      "rtsp_server_contains" -> format_signal_value(ctx["rtsp_server"])
      "sip_banner_contains" -> format_signal_value(ctx["sip_banner"])
      "mdns_services_contains" -> format_signal_value(ctx["mdns_services"])
      "p0f_os_family_contains" -> format_signal_value(ctx["p0f_os_family"])
      "ja4_exact" -> format_signal_value(ctx["ja4"])
      "hassh_exact" -> format_signal_value(ctx["hassh"])
      "recog_product_contains" -> format_signal_value(ctx["recog_product"])
      "sys_object_id_prefixes" -> format_signal_value(ctx["sys_object_id"])
      "sys_descr_contains" -> format_signal_value(ctx["sys_descr"])
      _ -> "present"
    end
  end

  defp format_signal_value(nil), do: "present"
  defp format_signal_value(""), do: "present"
  defp format_signal_value([]), do: "present"
  defp format_signal_value(list) when is_list(list), do: list |> Enum.take(5) |> Enum.join(",")
  defp format_signal_value(value) when is_binary(value), do: String.slice(value, 0, 128)
  defp format_signal_value(value), do: value |> to_string() |> String.slice(0, 128)

  defp observed_sort_key(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :nanosecond)
      _ -> 0
    end
  end

  defp observed_sort_key(_iso), do: 0

  defp has_disagreement?(others, winning_class, winning_vendor) do
    Enum.any?(others, fn rule ->
      high_authority? =
        Map.get(@family_authority, rule.family, 15) >= @disagreement_authority_threshold

      class_conflict? =
        is_binary(rule.set["asset_class"]) and rule.set["asset_class"] != winning_class

      vendor_conflict? =
        is_binary(rule.set["vendor_name"]) and is_binary(winning_vendor) and
          String.downcase(rule.set["vendor_name"]) != String.downcase(winning_vendor)

      high_authority? and (class_conflict? or vendor_conflict?)
    end)
  end

  defp rule_matches?(%{enabled: false}, _ctx), do: false

  defp rule_matches?(%{match: m}, ctx) do
    check_contains(m["dhcp_vendor_class_contains"], ctx["dhcp_vendor_class"]) and
      check_exact(m["dhcp_prl_exact"], ctx["dhcp_prl_csv"]) and
      check_contains(m["ssdp_target_contains"], ctx["ssdp_target_type"]) and
      check_contains(m["ssdp_server_contains"], ctx["ssdp_server"]) and
      check_list_contains(m["nbns_roles_contains"], ctx["nbns_roles"]) and
      check_list_contains(m["onvif_types_contains"], ctx["onvif_types"]) and
      check_contains(m["rtsp_server_contains"], ctx["rtsp_server"]) and
      check_contains(m["sip_banner_contains"], ctx["sip_banner"]) and
      check_list_contains(m["mdns_services_contains"], ctx["mdns_services"]) and
      check_contains(m["p0f_os_family_contains"], ctx["p0f_os_family"]) and
      check_exact(m["ja4_exact"], ctx["ja4"]) and
      check_exact(m["hassh_exact"], ctx["hassh"]) and
      check_contains(m["recog_product_contains"], ctx["recog_product"]) and
      check_list_contains(m["protocols_contains"], ctx["observed_protocols"]) and
      check_contains(m["ot_roles_contains"], ctx["ot_role"]) and
      check_contains(m["ot_device_types_contains"], ctx["ot_device_type"]) and
      check_contains(m["ot_families_contains"], ctx["ot_family"]) and
      check_u32_exact(m["ot_vendor_ids_exact"], ctx["ot_vendor_id"]) and
      check_prefix(m["sys_object_id_prefixes"], ctx["sys_object_id"]) and
      check_contains(m["sys_descr_contains"], ctx["sys_descr"])
  end

  defp check_contains(patterns, _value) when patterns in [nil, []], do: true
  defp check_contains(patterns, value), do: contains_any?(value, patterns)

  defp check_exact(patterns, _value) when patterns in [nil, []], do: true
  defp check_exact(patterns, value), do: exact_any?(value, patterns)

  defp check_list_contains(patterns, _values) when patterns in [nil, []], do: true
  defp check_list_contains(patterns, values), do: list_contains_any?(values, patterns)

  defp check_prefix(prefixes, _value) when prefixes in [nil, []], do: true
  defp check_prefix(prefixes, value), do: prefix_any?(value, prefixes)

  defp check_u32_exact(expected, _value) when expected in [nil, []], do: true

  defp check_u32_exact(expected, value) when is_integer(value) and is_list(expected),
    do: value in expected

  defp check_u32_exact(_, _), do: false

  defp contains_any?(value, patterns) when is_binary(value) and is_list(patterns) do
    lower = String.downcase(value)

    Enum.any?(patterns, fn pat ->
      is_binary(pat) and pat != "" and String.contains?(lower, pat)
    end)
  end

  defp contains_any?(_, _), do: false

  defp exact_any?(value, patterns) when is_binary(value) and is_list(patterns) do
    lower = String.downcase(String.trim(value))
    Enum.any?(patterns, fn pat -> is_binary(pat) and lower == String.downcase(pat) end)
  end

  defp exact_any?(_, _), do: false

  defp list_contains_any?(values, patterns) when is_list(values) and is_list(patterns) do
    Enum.any?(values, &contains_any?(&1, patterns))
  end

  defp list_contains_any?(_, _), do: false

  defp prefix_any?(value, prefixes) when is_binary(value) and is_list(prefixes) do
    norm = value |> String.trim() |> String.trim_leading(".")

    Enum.any?(prefixes, fn prefix ->
      is_binary(prefix) and prefix != "" and
        String.starts_with?(norm, String.trim_leading(String.trim(prefix), "."))
    end)
  end

  defp prefix_any?(_, _), do: false

  defp validate_header(%{
         "schema_version" => @supported_schema_version,
         "pack_version" => v,
         "rules" => r
       })
       when is_binary(v) and is_list(r) do
    if String.trim(v) == "", do: {:error, :empty_pack_version}, else: :ok
  end

  defp validate_header(%{"schema_version" => v}), do: {:error, {:unsupported_schema_version, v}}
  defp validate_header(_), do: {:error, :invalid_pack_header}

  defp validate_rules(rules) when length(rules) > @max_rules, do: {:error, :too_many_rules}

  defp validate_rules(rules) do
    rules
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn raw, {:ok, acc, seen} ->
      case normalize_rule(raw, seen) do
        {:ok, rule, seen} -> {:cont, {:ok, [rule | acc], seen}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, acc, _seen} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp normalize_rule(
         %{"id" => id, "family" => family, "confidence" => conf, "match" => match, "set" => set} =
           raw,
         seen
       )
       when is_binary(id) and is_binary(family) and is_integer(conf) and conf in 0..100 and
              is_map(match) and is_map(set) do
    cond do
      String.trim(id) == "" ->
        {:error, :empty_rule_id}

      MapSet.member?(seen, id) ->
        {:error, {:duplicate_rule_id, id}}

      map_size(match) == 0 ->
        {:error, {:empty_match, id}}

      true ->
        normalized_match =
          Map.new(match, fn {k, v} ->
            {k, if(is_list(v), do: Enum.map(v, &normalize_pattern/1), else: v)}
          end)

        {:ok,
         %{
           id: id,
           enabled: Map.get(raw, "enabled", true) == true,
           family: family,
           priority: if(is_integer(raw["priority"]), do: raw["priority"], else: 0),
           confidence: conf,
           match: normalized_match,
           set: set,
           signal_hint: normalized_match |> Map.keys() |> List.first()
         }, MapSet.put(seen, id)}
    end
  end

  defp normalize_rule(_raw, _seen), do: {:error, :invalid_rule_entry}

  defp normalize_pattern(v) when is_binary(v), do: String.downcase(v)
  defp normalize_pattern(v), do: v

  defp check_depth(_value, depth) when depth > @max_nesting_depth, do: {:error, :nesting_too_deep}

  defp check_depth(map, depth) when is_map(map) do
    Enum.reduce_while(map, :ok, fn {_k, v}, :ok ->
      case check_depth(v, depth + 1) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp check_depth(list, depth) when is_list(list) do
    Enum.reduce_while(list, :ok, fn v, :ok ->
      case check_depth(v, depth + 1) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp check_depth(_scalar, _depth), do: :ok

  defp read_bounded(path) do
    case File.stat(path) do
      {:ok, %{size: size}} when size <= @max_pack_bytes -> File.read(path)
      {:ok, %{size: _}} -> {:error, :pack_too_large}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_digest(path) do
    case File.read(path) do
      {:ok, content} ->
        content
        |> String.trim()
        |> String.split(~r/\s+/, parts: 2)
        |> List.first()
        |> case do
          sha when is_binary(sha) and byte_size(sha) == 64 -> {:ok, sha}
          _ -> {:error, :invalid_digest_file}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
