defmodule ServiceRadar.Inventory.DeviceEnrichmentRules do
  @moduledoc """
  Rule-based device enrichment for vendor/type/model classification.

  Rules are loaded from:
  1) Built-in defaults: priv/device_enrichment/rules/*.yaml
  2) Optional filesystem overrides: /var/lib/serviceradar/rules/device-enrichment/*.yaml
  """

  alias ServiceRadar.Cluster.ClusterRPC
  alias ServiceRadar.Inventory.AssetClassification
  alias ServiceRadar.Inventory.ClassificationRulePack
  alias ServiceRadar.YAMLDocument

  require Logger

  @persistent_term_key {__MODULE__, :rules}
  @rule_pack_key {__MODULE__, :rule_pack}
  @default_rules_dir "/var/lib/serviceradar/rules/device-enrichment"

  # A rule file of up to 1 MiB stays well inside each of these.
  @yaml_limits [max_heap_words: 32_000_000, timeout_ms: 15_000, max_decoded_bytes: 4_194_304]

  @passive_match_keys ~w(
    passive_fingerprint.tcp.signature
    passive_fingerprint.tcp.os_family
    passive_fingerprint.tcp.os_name
    passive_fingerprint.os.family
    passive_fingerprint.os.name
    passive_fingerprint.tls.ja4
    passive_fingerprint.tls.ja4s
    passive_fingerprint.http.server
    passive_fingerprint.http.user_agent
    metadata.passive_fingerprint.tcp.signature
    metadata.passive_fingerprint.tcp.os_family
    metadata.passive_fingerprint.tcp.os_name
    metadata.passive_fingerprint.os.family
    metadata.passive_fingerprint.os.name
    metadata.passive_fingerprint.tls.ja4
    metadata.passive_fingerprint.tls.ja4s
    metadata.passive_fingerprint.http.server
    metadata.passive_fingerprint.http.user_agent
  )
  # Selectors exposed by netprobe's mDNS identification stream.
  #
  # `mdns.model` is present ONLY when the MAC advertised exactly one product.
  # The agent-side translator withholds it otherwise (see
  # MdnsSnapshotToDiscoveredDevices), which is what makes "refuse to type an
  # ambiguous device" a property of the data rather than a rule someone has to
  # remember to write. Service-type rules can still fire on an ambiguous
  # device, and should: `_ipp._tcp` says printer no matter which printer.
  @mdns_match_keys ~w(
    mdns.service_types
    mdns.model
    mdns.txt.md
    mdns.txt.am
    mdns.txt.ty
    mdns.txt.usb_mdl
    mdns.txt.usb_mfg
    mdns.txt.manufacturer
    mdns.txt.vendor
    metadata.mdns.service_types
    metadata.mdns.model
    metadata.mdns.txt.md
    metadata.mdns.txt.am
    metadata.mdns.txt.ty
    metadata.mdns.txt.usb_mdl
    metadata.mdns.txt.usb_mfg
    metadata.mdns.txt.manufacturer
    metadata.mdns.txt.vendor
  )
  @allowed_match_keys ~w(sys_descr sys_name hostname model source sys_object_id_prefixes ip_forwarding) ++
                        @passive_match_keys ++ @mdns_match_keys
  @allowed_set_keys ~w(vendor_name model type type_id model_from_sys_descr_prefix os_family os.family)

  @type classification :: %{
          vendor_name: String.t() | nil,
          model: String.t() | nil,
          type: String.t() | nil,
          type_id: integer() | nil,
          os_family: String.t() | nil,
          rule_id: String.t() | nil,
          confidence: integer() | nil,
          reason: String.t() | nil,
          source: String.t() | nil
        }
  @type normalized_rule :: %{
          id: String.t(),
          enabled: boolean(),
          priority: integer(),
          match: map(),
          set: map(),
          confidence: integer(),
          reason: String.t(),
          source: String.t()
        }

  @spec classify(map()) :: classification()
  def classify(update) when is_map(update) do
    ctx = build_context(update)

    yaml_result =
      rules()
      |> Enum.find(&matches_rule?(&1, ctx))
      |> apply_rule(ctx)

    pack_result =
      case rule_pack() do
        nil -> nil
        pack -> ClassificationRulePack.evaluate(pack, rule_pack_context(update, ctx, yaml_result))
      end

    fuse_classifications(yaml_result, pack_result, ctx)
  end

  @doc "Returns metadata about the loaded shared JSON classification rule pack, if available."
  @spec rule_pack_info() ::
          %{pack_version: String.t(), sha256: String.t(), rule_count: non_neg_integer()} | nil
  def rule_pack_info do
    case rule_pack() do
      %{pack_version: version, sha256: sha256, rules: rules} ->
        %{pack_version: version, sha256: sha256, rule_count: length(rules)}

      _ ->
        nil
    end
  end

  @spec reload() :: :ok
  def reload do
    :persistent_term.erase(@persistent_term_key)
    :persistent_term.erase(@rule_pack_key)
    :ok
  end

  @spec reload_cluster() ::
          {:ok, [node()]} | {:error, %{reloaded: [node()], failed: [{node(), term()}]}}
  def reload_cluster do
    targets =
      case discover_core_nodes() do
        [] -> [Node.self()]
        nodes -> nodes
      end

    {reloaded, failed} =
      Enum.reduce(targets, {[], []}, fn node, {ok_acc, err_acc} ->
        result =
          if node == Node.self() do
            reload()
          else
            ClusterRPC.call_unwrap(node, __MODULE__, :reload, [], timeout: 5_000)
          end

        case result do
          :ok -> {[node | ok_acc], err_acc}
          {:error, reason} -> {ok_acc, [{node, reason} | err_acc]}
          other -> {ok_acc, [{node, other} | err_acc]}
        end
      end)

    reloaded = Enum.reverse(reloaded)
    failed = Enum.reverse(failed)

    if failed == [] do
      {:ok, reloaded}
    else
      {:error, %{reloaded: reloaded, failed: failed}}
    end
  end

  @doc "Decodes a rule file, or an import of one, within fixed limits."
  @spec decode_yaml(binary()) :: {:ok, term()} | {:error, term()}
  def decode_yaml(content) when is_binary(content) do
    with {:error, :bounded} <- YAMLDocument.decode(content, @yaml_limits),
         do: {:error, "does not decode within the memory, time and size limits"}
  end

  @spec parse_and_validate_yaml(binary(), keyword()) ::
          {:ok, [normalized_rule()]} | {:error, [String.t()]}
  def parse_and_validate_yaml(content, opts \\ []) when is_binary(content) do
    source = Keyword.get(opts, :source, "filesystem")
    file = Keyword.get(opts, :file, "<inline>")

    case decode_yaml(content) do
      {:ok, parsed} -> validate_rule_document(parsed, source: source, file: file)
      {:error, reason} -> {:error, ["YAML parse error: #{inspect(reason)}"]}
    end
  end

  @spec validate_rule_document(term(), keyword()) ::
          {:ok, [normalized_rule()]} | {:error, [String.t()]}
  def validate_rule_document(parsed, opts \\ []) do
    source = Keyword.get(opts, :source, "filesystem")
    file = Keyword.get(opts, :file, "<inline>")
    rules = extract_rules(parsed)

    if rules == [] do
      {:error, ["rules must be a non-empty list"]}
    else
      {normalized, errors} = normalize_rules(rules, source, file)
      validate_rule_document_result(normalized, errors)
    end
  end

  defp normalize_rules(rules, source, file) do
    Enum.reduce(rules, {[], []}, fn rule, {ok_acc, err_acc} ->
      case normalize_rule_result(rule, source, file) do
        {:ok, normalized_rule} -> {[normalized_rule | ok_acc], err_acc}
        {:error, message} -> {ok_acc, [message | err_acc]}
      end
    end)
  end

  defp validate_rule_document_result(normalized, []), do: {:ok, Enum.reverse(normalized)}
  defp validate_rule_document_result(_normalized, errors), do: {:error, Enum.reverse(errors)}

  defp rules do
    case :persistent_term.get(@persistent_term_key, :missing) do
      :missing ->
        loaded = load_rules()
        :persistent_term.put(@persistent_term_key, loaded)
        loaded

      loaded ->
        loaded
    end
  end

  defp rule_pack do
    case :persistent_term.get(@rule_pack_key, :missing) do
      :missing ->
        loaded =
          case ClassificationRulePack.load_bundled() do
            {:ok, pack} ->
              pack

            {:error, reason} ->
              Logger.warning("Asset classification rule pack unavailable: #{inspect(reason)}")
              nil
          end

        :persistent_term.put(@rule_pack_key, loaded)
        loaded

      loaded ->
        loaded
    end
  end

  defp rule_pack_context(update, ctx, yaml_result) do
    metadata = Map.get(update, :metadata) || %{}
    passive = Map.get(metadata, "passive_classification") || %{}
    pf = Map.get(metadata, "passive_fingerprint") || %{}
    pf_ssh = Map.get(pf, "ssh") || %{}
    pf_dhcp = Map.get(pf, "dhcp") || %{}
    dpi_keys = metadata |> Map.get("dpi") |> then(&if(is_map(&1), do: Map.keys(&1), else: []))

    protocols =
      AssetClassification.normalize_protocols(
        List.wrap(metadata["observed_protocols"]) ++
          List.wrap(passive["observed_protocols"]) ++
          dpi_keys
      )

    mdns_services =
      case Map.get(ctx, "mdns.service_types") do
        list when is_list(list) -> list
        value when is_binary(value) -> String.split(value, ~r/[,\s]+/, trim: true)
        _ -> []
      end

    prl =
      passive["dhcp_prl_csv"] ||
        metadata["dhcp_prl_csv"] ||
        format_prl(pf_dhcp["parameter_request_list"])

    %{
      "sys_descr" => Map.get(ctx, "sys_descr_raw"),
      "sys_object_id" => Map.get(ctx, "sys_object_id"),
      "device_role" => Map.get(ctx, "device_role"),
      "type" => Map.get(ctx, "type") || Map.get(yaml_result, :type),
      "dhcp_vendor_class" =>
        passive["captured_vendor_class"] || metadata["dhcp_vendor_class"] ||
          pf_dhcp["vendor_class"],
      "dhcp_prl_csv" => prl,
      "ssdp_target_type" => passive["ssdp_target_type"] || metadata["ssdp_target_type"],
      "ssdp_server" => passive["ssdp_server"] || metadata["ssdp_server"],
      "nbns_roles" => List.wrap(passive["nbns_roles"]),
      "onvif_types" => List.wrap(passive["onvif_types"]),
      "rtsp_server" => passive["rtsp_server"],
      "sip_banner" => passive["sip_banner"],
      "mdns_services" => mdns_services,
      "p0f_os_family" => Map.get(ctx, "passive_fingerprint.tcp.os_family"),
      "ja4" => Map.get(ctx, "passive_fingerprint.tls.ja4"),
      "hassh" => passive["hassh"] || pf_ssh["hassh"],
      "recog_product" => passive["recog_product"],
      "observed_protocols" => protocols,
      "mac_vendor" => metadata["mac_vendor"],
      "mac" => Map.get(update, :mac) || metadata["mac"],
      "mac_randomized" => metadata["mac_randomized"] == true || pf_dhcp["mac_randomized"] == true,
      "source_agent_id" => Map.get(update, :agent_id) || metadata["agent_id"],
      "interface" => metadata["passive_fingerprint.interface"] || pf_dhcp["interface"],
      "observed_at" => metadata["passive_fingerprint.observed_at"] || pf_dhcp["observed_at"]
    }
  end

  defp format_prl(list) when is_list(list), do: Enum.join(list, ",")
  defp format_prl(value) when is_binary(value), do: value
  defp format_prl(_value), do: nil

  defp fuse_classifications(yaml_result, nil, _ctx), do: yaml_result

  defp fuse_classifications(%{rule_id: nil}, pack_result, _ctx) do
    %{
      vendor_name: pack_result.vendor_name,
      model: pack_result.model,
      type: pack_result.type,
      type_id: pack_result.type_id,
      os_family: pack_result.os_family,
      device_class: pack_result.device_class,
      purdue_level: pack_result.purdue_level,
      firmware_version: pack_result.firmware_version,
      rule_id: pack_result.rule_id,
      confidence: pack_result.confidence,
      reason: pack_result.reason,
      source: pack_result.source,
      pack_version: pack_result.pack_version,
      evidence: pack_result.evidence,
      classification_chain: pack_result.classification_chain,
      disagreement: pack_result.disagreement
    }
  end

  defp fuse_classifications(yaml_result, pack_result, _ctx) do
    yaml_conf = yaml_result.confidence || 0

    yaml_evidence = [
      %{
        "family" => "yaml_rule",
        "signal" => yaml_result.source,
        "rule_id" => yaml_result.rule_id,
        "weight" => yaml_conf,
        "disagreement" => false
      }
    ]

    merged_evidence =
      AssetClassification.normalize_evidence(pack_result.evidence ++ yaml_evidence)

    # Built-in and operator YAML rules keep precedence over the shared JSON
    # rule pack for single-valued type/vendor/model outputs; the rule pack
    # contributes semantic device_class, purdue_level, firmware, pack version,
    # classification_chain, and fused evidence additively.
    yaml_result
    |> Map.put(:device_class, pack_result.device_class)
    |> Map.put(:purdue_level, pack_result.purdue_level)
    |> Map.put(:firmware_version, pack_result.firmware_version)
    |> Map.put(:pack_version, pack_result.pack_version)
    |> Map.put(:evidence, merged_evidence)
    |> Map.put(:classification_chain, pack_result.classification_chain)
    |> Map.put(:disagreement, pack_result.disagreement)
  end

  defp load_rules do
    builtin_files = Path.wildcard(Path.join([priv_rules_dir(), "*.yaml"]))
    override_files = Path.wildcard(Path.join([rules_dir(), "*.yaml"]))

    builtin_rules = load_rule_files(builtin_files, "builtin")
    override_rules = load_rule_files(override_files, "filesystem")

    merged =
      (builtin_rules ++ override_rules)
      |> Enum.reduce(%{}, fn rule, acc -> Map.put(acc, rule.id, rule) end)
      |> Map.values()
      |> Enum.sort_by(fn rule -> {-rule.priority, rule.id} end)

    Logger.info(
      "Device enrichment rules loaded: total=#{length(merged)} builtin=#{length(builtin_rules)} filesystem=#{length(override_rules)}"
    )

    merged
  end

  defp load_rule_files(files, source_label) do
    Enum.flat_map(files, fn file ->
      case YamlElixir.read_from_file(file) do
        {:ok, parsed} ->
          parsed
          |> extract_rules()
          |> Enum.map(&normalize_rule(&1, source_label, file))
          |> Enum.reject(&is_nil/1)

        {:error, reason} ->
          Logger.warning("Skipping invalid enrichment rule file #{file}: #{inspect(reason)}")
          []
      end
    end)
  rescue
    e ->
      Logger.warning("Failed to load enrichment rules: #{inspect(e)}")
      []
  end

  defp extract_rules(%{"rules" => rules}) when is_list(rules), do: rules
  defp extract_rules(%{rules: rules}) when is_list(rules), do: rules
  defp extract_rules(list) when is_list(list), do: list
  defp extract_rules(_), do: []

  defp normalize_rule(rule, source_label, file) do
    case normalize_rule_result(rule, source_label, file) do
      {:ok, normalized_rule} ->
        normalized_rule

      {:error, reason} ->
        Logger.warning(reason)
        nil
    end
  end

  defp normalize_rule_result(rule, source_label, file) do
    id = get_string(rule, ["id", :id])
    match = get_map(rule, ["match", :match])
    set = get_map(rule, ["set", :set])
    confidence = get_int(rule, ["confidence", :confidence], 50)

    case normalize_rule_errors(id, confidence, match, set, file) do
      :ok ->
        {:ok,
         %{
           id: id,
           enabled: get_bool(rule, ["enabled", :enabled], true),
           priority: get_int(rule, ["priority", :priority], 0),
           match: match,
           set: set,
           confidence: confidence,
           reason: get_string(rule, ["reason", :reason]) || "rule:#{id}",
           source: source_label
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_rule_errors(nil, _confidence, _match, _set, file),
    do: {:error, "Skipping enrichment rule without id in #{file}"}

  defp normalize_rule_errors("", _confidence, _match, _set, file),
    do: {:error, "Skipping enrichment rule without id in #{file}"}

  defp normalize_rule_errors(id, confidence, _match, _set, file)
       when not (is_integer(confidence) and confidence >= 0 and confidence <= 100),
       do:
         {:error,
          "Skipping enrichment rule #{id} in #{file}: confidence must be an integer between 0 and 100"}

  defp normalize_rule_errors(id, _confidence, match, set, file) do
    with :ok <- validate_match(match),
         :ok <- validate_set(set) do
      :ok
    else
      {:error, reason} ->
        {:error, "Skipping enrichment rule #{id} in #{file}: #{reason}"}
    end
  end

  defp validate_match(match) when is_map(match) do
    all = get_map(match, ["all", :all])
    any = get_map(match, ["any", :any])

    cond do
      map_size(match) == 0 ->
        {:error, "match must be a non-empty map"}

      map_size(all) == 0 and map_size(any) == 0 ->
        {:error, "match must include non-empty all and/or any conditions"}

      true ->
        case validate_match_branch(all, "match.all") do
          :ok -> validate_match_branch(any, "match.any")
          error -> error
        end
    end
  end

  defp validate_match(_), do: {:error, "match must be a map"}

  defp validate_match_branch(branch, _label) when branch == %{}, do: :ok

  defp validate_match_branch(branch, label) when is_map(branch) do
    Enum.reduce_while(branch, :ok, fn {key, value}, _acc ->
      normalized_key = normalize_key(key)

      cond do
        normalized_key not in @allowed_match_keys ->
          {:halt, {:error, "#{label} contains unsupported key #{inspect(key)}"}}

        invalid_match_value?(normalized_key, value) ->
          {:halt,
           {:error,
            "#{label}.#{normalized_key} must be a scalar or list of scalars (sys_object_id_prefixes and ip_forwarding support lists)"}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp invalid_match_value?(_key, value) do
    invalid_scalar_or_list?(value, &(is_integer(&1) or is_binary(&1) or is_atom(&1)))
  end

  defp validate_set(set) when is_map(set) do
    cond do
      map_size(set) == 0 ->
        {:error, "set must be a non-empty map"}

      Enum.any?(Map.keys(set), &(normalize_key(&1) not in @allowed_set_keys)) ->
        invalid =
          set
          |> Map.keys()
          |> Enum.map(&normalize_key/1)
          |> Enum.filter(&(&1 not in @allowed_set_keys))
          |> Enum.uniq()
          |> Enum.join(", ")

        {:error, "set contains unsupported keys: #{invalid}"}

      Enum.empty?(Map.keys(set)) ->
        {:error, "set must include at least one supported output field"}

      true ->
        :ok
    end
  end

  defp validate_set(_), do: {:error, "set must be a map"}

  defp invalid_scalar_or_list?(value, validator) when is_list(value) do
    value == [] or Enum.any?(value, &(not validator.(&1)))
  end

  defp invalid_scalar_or_list?(value, validator), do: not validator.(value)

  defp matches_rule?(%{enabled: false}, _ctx), do: false

  defp matches_rule?(%{id: "mdns-service-" <> _}, %{"mdns_reflector" => true}), do: false

  defp matches_rule?(rule, ctx) do
    match = rule.match || %{}

    if map_size(match) == 0 do
      false
    else
      all_match?(ctx, get_map(match, ["all", :all])) and
        any_match?(ctx, get_map(match, ["any", :any]))
    end
  end

  defp all_match?(_ctx, all) when all in [%{}, []], do: true

  defp all_match?(ctx, all) when is_map(all) do
    Enum.all?(all, fn {key, expected} ->
      matches_condition?(ctx, key, expected)
    end)
  end

  defp any_match?(_ctx, any) when any in [%{}, []], do: true

  defp any_match?(ctx, any) when is_map(any) do
    Enum.any?(any, fn {key, expected} ->
      matches_condition?(ctx, key, expected)
    end)
  end

  defp matches_condition?(ctx, key, expected) do
    normalized_key = normalize_key(key)
    value = Map.get(ctx, normalized_key)

    cond do
      is_list(expected) ->
        case normalized_key do
          "sys_object_id_prefixes" ->
            Enum.any?(expected, &matches_prefix?(Map.get(ctx, "sys_object_id"), to_string(&1)))

          _ ->
            contains_any?(value, expected)
        end

      is_binary(expected) ->
        case normalized_key do
          "sys_object_id_prefixes" ->
            matches_prefix?(Map.get(ctx, "sys_object_id"), expected)

          _ ->
            contains_token?(value, expected)
        end

      is_integer(expected) ->
        value == expected

      true ->
        false
    end
  end

  defp contains_any?(value, expected) when is_binary(value) and is_list(expected) do
    expected
    |> Enum.map(&to_string/1)
    |> Enum.any?(&contains_token?(value, &1))
  end

  defp contains_any?(value, expected) when is_integer(value) and is_list(expected) do
    Enum.any?(expected, fn candidate ->
      case Integer.parse(to_string(candidate)) do
        {parsed, ""} -> parsed == value
        _ -> false
      end
    end)
  end

  defp contains_any?(_, _), do: false

  defp contains_token?(value, token) when is_binary(value) and is_binary(token) do
    String.contains?(String.downcase(value), String.downcase(String.trim(token)))
  end

  defp contains_token?(_, _), do: false

  defp matches_prefix?(nil, _prefix), do: false
  defp matches_prefix?("", _prefix), do: false

  defp matches_prefix?(value, prefix) when is_binary(value) and is_binary(prefix) do
    normalized_value = value |> String.trim() |> String.trim_leading(".")
    normalized_prefix = prefix |> String.trim() |> String.trim_leading(".")
    String.starts_with?(normalized_value, normalized_prefix)
  end

  defp apply_rule(nil, _ctx),
    do: %{
      vendor_name: nil,
      model: nil,
      type: nil,
      type_id: nil,
      os_family: nil,
      rule_id: nil,
      confidence: nil,
      reason: nil,
      source: nil
    }

  defp apply_rule(rule, ctx) do
    set = rule.set || %{}
    model = extract_model(set, ctx)

    %{
      vendor_name: get_string(set, ["vendor_name", :vendor_name]),
      model: model,
      type: get_string(set, ["type", :type]),
      type_id: get_int(set, ["type_id", :type_id], nil),
      os_family: get_string(set, ["os_family", :os_family, "os.family"]),
      rule_id: rule.id,
      confidence: rule.confidence,
      reason: rule.reason,
      source: rule.source
    }
  end

  defp extract_model(set, ctx) do
    explicit = get_string(set, ["model", :model])

    if explicit in [nil, ""] do
      model_from_prefix(set, ctx)
    else
      explicit
    end
  end

  defp model_from_prefix(set, ctx) do
    case get_string(set, ["model_from_sys_descr_prefix", :model_from_sys_descr_prefix]) do
      nil ->
        nil

      prefix ->
        normalized_prefix = String.trim(prefix)

        if normalized_prefix == "" do
          nil
        else
          sys_descr = Map.get(ctx, "sys_descr_raw", "")
          extract_model_from_prefix(sys_descr, normalized_prefix)
        end
    end
  end

  defp extract_model_from_prefix(sys_descr, prefix)
       when is_binary(sys_descr) and is_binary(prefix) do
    downcased_descr = String.downcase(sys_descr)
    downcased_prefix = String.downcase(prefix)

    case :binary.match(downcased_descr, downcased_prefix) do
      {start, _len} ->
        sys_descr
        |> String.slice((start + String.length(prefix))..-1//1)
        |> to_string()
        |> String.trim()
        |> case do
          "" -> nil
          value -> value
        end
        |> String.split(~r/\s+Linux/i, parts: 2)
        |> List.first()
        |> String.split(",", parts: 2)
        |> List.first()
        |> String.trim()
        |> case do
          "" -> nil
          value -> value
        end

      :nomatch ->
        nil
    end
  end

  defp extract_model_from_prefix(_sys_descr, _prefix), do: nil

  defp build_context(update) do
    metadata = Map.get(update, :metadata) || %{}
    sys_descr_raw = get_string(metadata, ["sys_descr", "sysDescr", "sys_description"]) || ""
    sys_name = get_string(metadata, ["sys_name", "sysName"]) || ""

    sys_object_id =
      get_string(metadata, ["sys_object_id", "sysObjectID", "sys_objectid", "sysObjectId"]) || ""

    passive_context = passive_fingerprint_context(metadata)
    mdns = mdns_context(metadata)
    device_role = get_string(metadata, ["device_role", "_device_role"])

    device_type =
      get_string(metadata, ["type", "device_type"]) || get_string(update, [:type, "type"])

    mdns_reflector? =
      ClassificationRulePack.mdns_reflector?(%{
        "mdns_services" => Map.get(mdns, "mdns.service_types"),
        "device_role" => device_role,
        "type" => device_type
      })

    Map.merge(
      %{
        "sys_descr" => String.downcase(sys_descr_raw),
        "sys_descr_raw" => sys_descr_raw,
        "sys_name" => String.downcase(sys_name),
        "sys_object_id" => sys_object_id,
        "device_role" => device_role,
        "type" => device_type,
        "mdns_reflector" => mdns_reflector?,
        "hostname" => String.downcase(to_string(Map.get(update, :hostname) || "")),
        "model" =>
          String.downcase(
            to_string(get_string(metadata, ["model", "device_model", "model_name"]) || "")
          ),
        "ip_forwarding" =>
          metadata |> get_string(["ip_forwarding", "ipForwarding"]) |> parse_int(),
        "source" => String.downcase(to_string(Map.get(update, :source) || ""))
      },
      Map.merge(passive_context, mdns)
    )
  end

  # The agent writes mDNS evidence as FLAT metadata keys ("mdns.service_types"),
  # so each selector is read from the flat key first and from a nested `mdns`
  # map second. The nested form is not what netprobe produces; it is here so a
  # hand-written or imported payload behaves the same way, exactly as the
  # passive-fingerprint context does.
  #
  # TXT keys keep the case the device sent (usb_MFG), while rule selectors are
  # matched case-insensitively -- so the mapping from one to the other is done
  # here rather than left to whoever writes a rule.
  defp mdns_context(metadata) when is_map(metadata) do
    nested = get_map(metadata, ["mdns", :mdns])
    txt = get_map(nested, ["txt", :txt])

    duplicate_metadata_selector_keys(%{
      "mdns.service_types" =>
        mdns_value(metadata, nested, "mdns.service_types", ["service_types"]),
      "mdns.model" => mdns_value(metadata, nested, "mdns.model", ["model"]),
      "mdns.txt.md" => mdns_value(metadata, txt, "mdns.txt.md", ["md"]),
      "mdns.txt.am" => mdns_value(metadata, txt, "mdns.txt.am", ["am"]),
      "mdns.txt.ty" => mdns_value(metadata, txt, "mdns.txt.ty", ["ty"]),
      "mdns.txt.usb_mdl" => mdns_value(metadata, txt, "mdns.txt.usb_MDL", ["usb_MDL", "usb_mdl"]),
      "mdns.txt.usb_mfg" => mdns_value(metadata, txt, "mdns.txt.usb_MFG", ["usb_MFG", "usb_mfg"]),
      "mdns.txt.manufacturer" =>
        mdns_value(metadata, txt, "mdns.txt.manufacturer", ["manufacturer"]),
      "mdns.txt.vendor" => mdns_value(metadata, txt, "mdns.txt.vendor", ["vendor"])
    })
  end

  defp mdns_context(_metadata), do: %{}

  defp mdns_value(metadata, nested_map, flat_key, nested_keys) do
    get_string(metadata, [flat_key]) || get_string(nested_map, nested_keys)
  end

  defp passive_fingerprint_context(metadata) when is_map(metadata) do
    nested = get_map(metadata, ["passive_fingerprint", :passive_fingerprint])
    tcp = get_map(nested, ["tcp", :tcp])
    os = get_map(nested, ["os", :os])
    tls = get_map(nested, ["tls", :tls])
    http = get_map(nested, ["http", :http])

    tcp_os_family =
      passive_value(metadata, tcp, "passive_fingerprint.tcp.os_family", ["os_family"])

    os_family =
      passive_value(metadata, os, "passive_fingerprint.os.family", ["family"])

    tcp_os_name =
      passive_value(metadata, tcp, "passive_fingerprint.tcp.os_name", ["os_name"])

    os_name =
      passive_value(metadata, os, "passive_fingerprint.os.name", ["name"])

    duplicate_metadata_selector_keys(%{
      "passive_fingerprint.tcp.signature" =>
        passive_value(metadata, tcp, "passive_fingerprint.tcp.signature", [
          "signature",
          "p0f_signature"
        ]),
      "passive_fingerprint.tcp.os_family" => tcp_os_family || os_family,
      "passive_fingerprint.tcp.os_name" => tcp_os_name || os_name,
      "passive_fingerprint.os.family" => os_family || tcp_os_family,
      "passive_fingerprint.os.name" => os_name || tcp_os_name,
      "passive_fingerprint.tls.ja4" =>
        passive_value(metadata, tls, "passive_fingerprint.tls.ja4", ["ja4"]),
      "passive_fingerprint.tls.ja4s" =>
        passive_value(metadata, tls, "passive_fingerprint.tls.ja4s", ["ja4s"]),
      "passive_fingerprint.http.server" =>
        passive_value(metadata, http, "passive_fingerprint.http.server", ["server"]),
      "passive_fingerprint.http.user_agent" =>
        passive_value(metadata, http, "passive_fingerprint.http.user_agent", ["user_agent"])
    })
  end

  defp passive_fingerprint_context(_metadata), do: %{}

  defp passive_value(metadata, nested_protocol, flat_key, nested_keys) do
    get_string(metadata, [flat_key]) || get_string(nested_protocol, nested_keys)
  end

  defp duplicate_metadata_selector_keys(passive_context) do
    Enum.reduce(passive_context, passive_context, fn {key, value}, acc ->
      Map.put(acc, "metadata." <> key, value)
    end)
  end

  defp parse_int(nil), do: nil

  defp parse_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp parse_int(value) when is_integer(value), do: value
  defp parse_int(_), do: nil

  defp get_string(map, keys) do
    case get_value(map, keys) do
      nil ->
        nil

      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed == "", do: nil, else: trimmed

      value when is_atom(value) ->
        trimmed = value |> Atom.to_string() |> String.trim()
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  end

  defp get_int(map, keys, default) do
    case get_value(map, keys) do
      value when is_integer(value) ->
        value

      value when is_binary(value) ->
        case Integer.parse(value) do
          {parsed, ""} -> parsed
          _ -> default
        end

      _ ->
        default
    end
  end

  defp get_bool(map, keys, default) do
    case get_value(map, keys) do
      value when is_boolean(value) -> value
      "true" -> true
      "false" -> false
      _ -> default
    end
  end

  defp get_map(map, keys) do
    case get_value(map, keys) do
      value when is_map(value) -> value
      _ -> %{}
    end
  end

  defp get_value(map, keys) do
    Enum.find_value(keys, fn key ->
      case map do
        %{^key => value} -> value
        _ -> nil
      end
    end)
  end

  defp normalize_key(key) when is_atom(key), do: key |> Atom.to_string() |> normalize_key()

  defp normalize_key(key) when is_binary(key),
    do: key |> String.downcase() |> String.replace("-", "_")

  defp rules_dir do
    case Application.get_env(:serviceradar_core, :device_enrichment_rules_dir, @default_rules_dir) do
      nil -> @default_rules_dir
      "" -> @default_rules_dir
      dir -> dir
    end
  end

  defp priv_rules_dir do
    priv_dir =
      :serviceradar_core
      |> :code.priv_dir()
      |> to_string()

    Path.join([priv_dir, "device_enrichment", "rules"])
  end

  defp discover_core_nodes do
    [Node.self() | Node.list()]
    |> Enum.filter(fn node ->
      node
      |> to_string()
      |> String.starts_with?("serviceradar_core@")
    end)
    |> Enum.uniq()
  end
end
