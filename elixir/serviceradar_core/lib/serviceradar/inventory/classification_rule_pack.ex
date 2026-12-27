defmodule ServiceRadar.Inventory.ClassificationRulePack do
  @moduledoc """
  Loads, verifies, and evaluates the shared versioned JSON passive asset
  classification rule pack alongside `serviceradar-netprobe`.

  Verifies a detached SHA-256 digest over the exact file bytes under bounded
  size and nesting limits. Carries no OUI table; IEEE OUI lookup remains solely
  in `ServiceRadar.Inventory.Sync.MacVendor`.
  """

  alias ServiceRadar.Inventory.AssetClassification

  @max_pack_bytes 2_097_152
  @max_rules 4096
  @max_nesting_depth 12
  @supported_schema_version 1

  @family_authority %{
    "ot_identity" => 5,
    "snmp" => 4,
    "rtsp_onvif" => 3,
    "ipp_jetdirect" => 3,
    "sip_sdp" => 3,
    "dhcp" => 3,
    "mdns" => 3,
    "ssdp" => 2,
    "nbns" => 2,
    "llmnr" => 2,
    "l7_banner" => 2,
    "tls_ja4" => 1,
    "ssh_hassh" => 1,
    "tcp_p0f" => 1,
    "oui" => 1,
    "l7_protocol" => 1
  }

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
  Evaluates a loaded pack against normalized context signals derived from
  passive DPI observations, SNMP metadata, mDNS, Recog, and `MacVendor` OUI.
  """
  @spec evaluate(t(), map()) :: map() | nil
  def evaluate(%{rules: rules, pack_version: pack_version}, ctx) when is_map(ctx) do
    matches =
      rules
      |> Enum.filter(&rule_matches?(&1, ctx))
      |> Enum.uniq_by(& &1.family)

    case matches do
      [] ->
        nil

      _ ->
        sorted =
          Enum.sort_by(matches, fn rule ->
            {-Map.get(@family_authority, rule.family, 1), -rule.priority, -rule.confidence,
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
              (is_binary(rule.set["asset_class"]) and rule.set["asset_class"] != winning_class) or
                (is_binary(rule.set["vendor_name"]) and is_binary(winning_vendor) and
                   String.downcase(rule.set["vendor_name"]) != String.downcase(winning_vendor))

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
          evidence: evidence
        }
    end
  end

  def evaluate(_pack, _ctx), do: nil

  defp has_disagreement?(others, winning_class, winning_vendor) do
    Enum.any?(others, fn rule ->
      high_authority? = Map.get(@family_authority, rule.family, 1) >= 2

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
