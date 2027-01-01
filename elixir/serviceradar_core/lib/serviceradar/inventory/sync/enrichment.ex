defmodule ServiceRadar.Inventory.Sync.Enrichment do
  @moduledoc """
  Inference of vendor/model/os/type/risk/owner from update payloads and
  SNMP metadata, plus classification metadata merging.
  """

  alias ServiceRadar.Inventory.AssetClassification
  alias ServiceRadar.Inventory.ClassificationRulePack
  alias ServiceRadar.Inventory.Sync.FieldAliases
  alias ServiceRadar.Inventory.Sync.Normalize

  @classification_metadata_keys ~w(
    classification_source
    classification_rule_id
    classification_confidence
    classification_reason
    classification_pack_version
    classification_chain
    device_class
    purdue_level
    os_family
    firmware_version
    observed_protocols
    classification_evidence
  )

  # OS, software and platform product names. They say what runs on a device or
  # which system reported it, not who made it, so they are never written to
  # vendor_name from any channel (fingerprint rule, integration report or
  # explicit metadata). A write whose vendor is one of these does not write its
  # model either (Proxmox discovery's `Proxmox` / `PVE`).
  @not_vendor_evidence MapSet.new(~w(
    linux
    microsoft
    windows
    nginx
    apache
    caddy
    microsoft-iis
    iis
    ansible
    awx
    proxmox
  ))

  @doc """
  The vendor and model one update carries as evidence.

  Returns `%{vendor: v, vendor_class: class, model: m}` where `class` is
  `:hardware`, `:agent_software` (a name that names SNMP agent software, see
  `agent_software_vendor?/1`) or `nil` when no vendor evidence is present. The
  channels are tried in order (explicit metadata, classification rule,
  `sysObjectID`, `sysDescr`); OS, software and platform names are dropped
  (`not_vendor_evidence?/1`), and the first hardware vendor wins over agent
  software whatever channel carried it: the name, not the channel or the
  enterprise number, decides. The MAC OUI is not consulted here; DeviceRecords
  ranks it between the two classes.
  """
  def infer_vendor_and_model(update, classification) do
    metadata = update.metadata || %{}
    passive? = passive_asset_classification_update?(metadata)
    passive = Map.get(metadata, "passive_classification") || %{}

    explicit_vendor = Normalize.first_meaningful_string(metadata, FieldAliases.vendor_aliases())
    ruled_vendor = Map.get(classification, :vendor_name)
    passive_vendor = if passive?, do: Normalize.get_string(passive, ["vendor_name"])
    sys_object_id = sys_object_id_from_metadata(metadata)
    sys_descr = sys_descr_from_metadata(metadata)

    candidates =
      [
        explicit_vendor,
        ruled_vendor,
        passive_vendor,
        vendor_from_sys_object_id(sys_object_id),
        vendor_from_sys_descr(sys_descr)
      ]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.reject(&not_vendor_evidence?/1)

    {vendor, vendor_class} =
      case Enum.find(candidates, &(not agent_software_vendor?(&1))) do
        nil ->
          case candidates do
            [agent | _] -> {agent, :agent_software}
            [] -> {nil, nil}
          end

        hardware ->
          # Passive asset classification vendor writes stay strictly at :oui
          # (strength: 2) so they never outrank authoritative hardware or manual
          # writers, while full detail lives in metadata.passive_classification.
          if passive? and explicit_vendor in [nil, ""] do
            {hardware, :oui}
          else
            {hardware, :hardware}
          end
      end

    passive_model =
      if passive? and not not_vendor_evidence?(passive_vendor),
        do: Normalize.get_string(passive, ["model"])

    model =
      infer_model(
        metadata,
        if(not_vendor_evidence?(explicit_vendor), do: nil, else: :explicit),
        if(not_vendor_evidence?(ruled_vendor),
          do: passive_model,
          else: Map.get(classification, :model) || passive_model
        )
      )

    %{vendor: vendor, vendor_class: vendor_class, model: model}
  end

  defp passive_asset_classification_update?(metadata) when is_map(metadata) do
    String.downcase(to_string(metadata["identity_source"] || "")) ==
      "netprobe_asset_classification" or
      (is_map(metadata["passive_classification"]) and
         map_size(metadata["passive_classification"]) > 0)
  end

  defp passive_asset_classification_update?(_metadata), do: false

  @doc "True for an OS, software or platform name, which is not vendor evidence."
  def not_vendor_evidence?(value) when is_binary(value),
    do: MapSet.member?(@not_vendor_evidence, value |> String.trim() |> String.downcase())

  def not_vendor_evidence?(_value), do: false

  # `explicit` is :explicit when the update's explicit model may be used, nil when
  # it rode on a vendor that is not vendor evidence; likewise the rule's model.
  defp infer_model(metadata, explicit, ruled_model) do
    explicit_model =
      if explicit == :explicit,
        do: Normalize.first_meaningful_string(metadata, FieldAliases.model_aliases())

    cond do
      explicit_model not in [nil, ""] ->
        explicit_model

      ruled_model not in [nil, ""] ->
        ruled_model

      (sys_descr = sys_descr_from_metadata(metadata)) not in [nil, ""] ->
        sys_descr
        |> parse_model_from_sys_descr()
        |> Kernel.||(
          parse_model_from_sys_name(
            Normalize.get_string(metadata, ["sys_name", "snmp_name", "sysName"])
          )
        )
        |> reject_not_vendor_evidence()

      true ->
        metadata
        |> Normalize.get_string(["sys_name", "snmp_name", "sysName"])
        |> parse_model_from_sys_name()
        |> reject_not_vendor_evidence()
    end
  end

  defp reject_not_vendor_evidence(model),
    do: if(not_vendor_evidence?(model), do: nil, else: model)

  def infer_os(metadata, vendor_name, classification) when is_map(metadata) do
    explicit_name =
      Normalize.get_string(metadata, [
        "os_name",
        "os",
        "operating_system",
        "osName"
      ])

    routeros_version =
      Normalize.get_string(metadata, ["routeros_version", "os_version", "version"])

    sys_descr = sys_descr_from_metadata(metadata)
    classified_family = Map.get(classification, :os_family)

    os =
      cond do
        explicit_name not in [nil, ""] ->
          %{"name" => explicit_name}

        routeros_metadata?(metadata, vendor_name, sys_descr) ->
          %{"name" => "RouterOS"}

        classified_family not in [nil, ""] ->
          %{"family" => classified_family}

        true ->
          %{}
      end

    os
    |> maybe_put_map_value("version", routeros_version)
    |> empty_map_to_nil()
  end

  def infer_os(_metadata, _vendor_name, _classification), do: nil

  def infer_hw_info(metadata) when is_map(metadata) do
    nested = Normalize.get_map(metadata, ["hw_info", :hw_info])

    %{}
    |> maybe_put_map_value(
      "serial_number",
      Normalize.get_string(nested, ["serial_number", "serial"]) ||
        Normalize.get_string(metadata, ["serial_number", "serial"])
    )
    |> maybe_put_map_value(
      "cpu_architecture",
      Normalize.get_string(metadata, ["cpu_architecture", "architecture_name", "architecture"])
    )
    |> maybe_put_map_value(
      "processor",
      Normalize.get_string(nested, ["processor"]) || Normalize.get_string(metadata, ["processor"])
    )
    |> maybe_put_map_value(
      "memory_bytes",
      Normalize.get_value(nested, ["memory_bytes", "memory"]) ||
        Normalize.get_value(metadata, ["memory_bytes", "memory"])
    )
    |> maybe_put_map_value(
      "total_ports",
      Normalize.get_value(nested, ["total_ports"]) ||
        Normalize.get_value(metadata, ["total_ports"])
    )
    |> maybe_put_map_value(
      "free_ports",
      Normalize.get_value(nested, ["free_ports"]) || Normalize.get_value(metadata, ["free_ports"])
    )
    |> maybe_put_map_value(
      "driver_name",
      Normalize.get_string(nested, ["driver_name"]) ||
        Normalize.get_string(metadata, ["driver_name"])
    )
    |> maybe_put_map_value(
      "firmware_version",
      Normalize.get_string(nested, ["firmware_version"]) ||
        Normalize.get_string(metadata, ["firmware_version"])
    )
    |> maybe_put_map_value(
      "rom_version",
      Normalize.get_string(nested, ["rom_version"]) ||
        Normalize.get_string(metadata, ["rom_version"])
    )
    |> maybe_put_map_value(
      "chassis_serials",
      Normalize.get_value(nested, ["chassis_serials"]) ||
        Normalize.get_value(metadata, ["chassis_serials"])
    )
    |> empty_map_to_nil()
  end

  def infer_hw_info(_metadata), do: nil

  def infer_risk_score(metadata) when is_map(metadata) do
    metadata
    |> Normalize.get_string(["risk_score", "risk_level"])
    |> parse_int_value()
  end

  def infer_risk_score(_metadata), do: nil

  def infer_risk_level(metadata) when is_map(metadata) do
    case infer_risk_score(metadata) do
      score when is_integer(score) and score >= 90 -> "Critical"
      score when is_integer(score) and score >= 70 -> "High"
      score when is_integer(score) and score >= 40 -> "Medium"
      score when is_integer(score) and score >= 1 -> "Low"
      _ -> nil
    end
  end

  def infer_risk_level(_metadata), do: nil

  def infer_owner(update, metadata) do
    explicit_owner =
      update.metadata
      |> Normalize.get_map(["owner", :owner])
      |> case do
        map when is_map(map) and map_size(map) > 0 -> map
        _ -> nil
      end

    cond do
      is_map(explicit_owner) ->
        explicit_owner

      (owner_name = Normalize.get_string(metadata, ["sys_owner", "sys_contact", "sysContact"])) not in [
        nil,
        ""
      ] ->
        %{"name" => owner_name}

      true ->
        nil
    end
  end

  defp vendor_from_sys_descr(nil), do: nil

  defp vendor_from_sys_descr(sys_descr) when is_binary(sys_descr) do
    sys_descr = String.downcase(sys_descr)

    Enum.find_value(FieldAliases.vendor_tokens(), fn {token, vendor} ->
      if String.contains?(sys_descr, token), do: vendor
    end)
  end

  @sys_object_id_vendor_prefixes [
    {"1.3.6.1.4.1.41112", "Ubiquiti"},
    {"1.3.6.1.4.1.4413", "Ubiquiti"},
    {"1.3.6.1.4.1.10002", "Ubiquiti"},
    {"1.3.6.1.4.1.9", "Cisco"},
    {"1.3.6.1.4.1.2636", "Juniper"},
    {"1.3.6.1.4.1.30065", "Arista"},
    {"1.3.6.1.4.1.6527", "Nokia"},
    {"1.3.6.1.4.1.14988", "MikroTik"},
    {"1.3.6.1.4.1.2011", "Huawei"},
    {"1.3.6.1.4.1.8072", "Net-SNMP"}
  ]

  # Entries of the table above whose name is SNMP agent software, not a hardware
  # vendor. Only marks names: a hardware vendor from sysDescr or a classification
  # rule outranks it even under the 8072 enterprise.
  @agent_software_vendors MapSet.new(["net-snmp"])

  @doc """
  True for a vendor name that names SNMP agent software rather than the
  hardware it runs on (the agent-software entries of
  `@sys_object_id_vendor_prefixes`, such as Net-SNMP under enterprise 8072).
  """
  def agent_software_vendor?(value) when is_binary(value),
    do: MapSet.member?(@agent_software_vendors, value |> String.trim() |> String.downcase())

  def agent_software_vendor?(_value), do: false

  defp vendor_from_sys_object_id(nil), do: nil

  defp vendor_from_sys_object_id(sys_object_id) when is_binary(sys_object_id) do
    normalized =
      sys_object_id
      |> String.trim()
      |> String.trim_leading(".")

    Enum.find_value(@sys_object_id_vendor_prefixes, fn {prefix, vendor} ->
      if String.starts_with?(normalized, prefix), do: vendor
    end)
  end

  defp parse_model_from_sys_descr(sys_descr) when is_binary(sys_descr) do
    cleaned = String.trim(sys_descr)

    cond do
      cleaned == "" ->
        nil

      String.contains?(cleaned, ",") ->
        cleaned
        |> String.split(",", parts: 2)
        |> List.first()
        |> normalize_model_token()

      true ->
        cleaned
        |> String.split()
        |> List.first()
        |> normalize_model_token()
    end
  end

  defp normalize_model_token(nil), do: nil

  defp normalize_model_token(model) when is_binary(model) do
    token =
      model
      |> String.trim()
      |> String.trim_trailing(".")

    if token == "", do: nil, else: token
  end

  defp parse_model_from_sys_name(nil), do: nil

  defp parse_model_from_sys_name(sys_name) when is_binary(sys_name) do
    sys_name
    |> String.trim()
    |> case do
      "" -> nil
      value -> normalize_model_token(value)
    end
  end

  defp sys_descr_from_metadata(metadata) do
    Normalize.get_string(metadata, [
      "sys_descr",
      "snmp_description",
      "sysDescr",
      "sys_description",
      "sysDescr"
    ])
  end

  defp sys_object_id_from_metadata(metadata) do
    Normalize.get_string(metadata, ["sys_object_id", "sysObjectID", "sys_objectid", "sysObjectId"])
  end

  defp routeros_metadata?(metadata, vendor_name, sys_descr) do
    Normalize.get_string(metadata, ["routeros_version"]) not in [nil, ""] or
      vendor_name == "MikroTik" or
      (is_binary(sys_descr) and String.contains?(String.downcase(sys_descr), "routeros"))
  end

  @doc """
  The device type one update carries, with the channel it came from:
  `{type, type_id, evidence}` where `evidence` is `:rule` (a classification
  rule), `:reported` (an explicit type or role the source reported), `:snmp`
  (inferred from SNMP system fields) or `nil` when there is no type.
  `AttributeStrength.type_tier/2` ranks it.
  """
  def infer_device_type(update, classification) do
    metadata = update.metadata || %{}
    explicit_type = infer_explicit_type(metadata)
    ruled_type = Map.get(classification, :type)
    ruled_type_id = Map.get(classification, :type_id)
    role = infer_role(metadata)

    cond do
      ruled_type not in [nil, ""] and is_integer(ruled_type_id) ->
        {ruled_type, ruled_type_id, :rule}

      explicit_type != nil ->
        with_evidence(explicit_type, :reported)

      (role_type = role_type(role)) != nil ->
        with_evidence(role_type, :reported)

      (passive_class = get_in(metadata, ["passive_classification", "device_class"])) not in [
        nil,
        "",
        "unknown"
      ] ->
        {type, type_id} = AssetClassification.ocsf_type_for_class(passive_class)
        {type, type_id, :rule}

      true ->
        case infer_device_type_from_snmp(metadata) do
          {nil, _type_id} -> {nil, 0, nil}
          {type, type_id} -> {type, type_id, :snmp}
        end
    end
  end

  defp with_evidence({type, type_id}, evidence), do: {type, type_id, evidence}

  defp role_type("router"), do: {"Router", 12}
  defp role_type("switch_l2"), do: {"Switch", 10}
  defp role_type("ap_bridge"), do: {"Access Point", 99}
  defp role_type("hypervisor"), do: {"Hypervisor", 99}
  defp role_type(role) when role in ["virtual-guest", "virtual_guest"], do: {"Virtual", 6}
  defp role_type(_role), do: nil

  defp infer_explicit_type(metadata) do
    explicit = Normalize.first_meaningful_string(metadata, FieldAliases.device_type_aliases())

    if explicit in [nil, ""] do
      nil
    else
      explicit_type_tuple(explicit)
    end
  end

  defp explicit_type_tuple(explicit) do
    normalized =
      explicit
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "_")
      |> String.trim("_")

    cond do
      normalized in ["server", "server_system"] ->
        {"Server", 1}

      normalized in ["desktop", "desktop_computer", "workstation"] ->
        {"Desktop", 2}

      normalized in ["laptop", "notebook"] ->
        {"Laptop", 3}

      normalized in ["tablet", "ipad"] ->
        {"Tablet", 4}

      normalized in ["mobile", "mobile_phone", "phone", "smartphone", "mobile_device"] ->
        {"Mobile", 5}

      normalized in ["browser", "web_browser"] ->
        {"Browser", 8}

      normalized in ["firewall", "network_firewall"] ->
        {"Firewall", 9}

      normalized in ["router", "gateway"] ->
        {"Router", 12}

      normalized in ["switch", "switch_l2"] ->
        {"Switch", 10}

      normalized in ["access_point", "access point", "ap", "wireless_ap"] ->
        {"Access Point", 99}

      normalized in ["hypervisor", "virtualization_host", "virtualization host"] ->
        {"Hypervisor", 99}

      normalized in ["virtual", "vm", "virtual_machine", "virtual_guest", "lxc", "container"] ->
        {"Virtual", 6}

      normalized in ["iot", "io_t", "internet_of_things"] ->
        {"IOT", 7}

      normalized in ["hub"] ->
        {"Hub", 11}

      normalized in ["ids", "intrusion_detection_system"] ->
        {"IDS", 13}

      normalized in ["ips", "intrusion_prevention_system"] ->
        {"IPS", 14}

      normalized in ["load_balancer", "loadbalancer"] ->
        {"Load Balancer", 15}

      true ->
        {explicit, 99}
    end
  end

  defp infer_role(metadata) do
    metadata
    |> Normalize.get_string(["device_role", "_device_role"])
    |> to_string()
    |> String.downcase()
  end

  defp infer_device_type_from_snmp(metadata) do
    sys_descr = String.downcase(to_string(sys_descr_from_metadata(metadata) || ""))
    sys_object_id = normalize_sys_object_id(sys_object_id_from_metadata(metadata))

    sys_name =
      String.downcase(
        to_string(Normalize.get_string(metadata, ["sys_name", "snmp_name", "sysName"]) || "")
      )

    ip_forwarding =
      parse_int_value(Normalize.get_string(metadata, ["ip_forwarding", "ipForwarding"]))

    has_router_token? =
      contains_any_token?(sys_descr, sys_name, ["router", "gateway", "udm", "edgerouter"])

    has_switch_token? =
      contains_any_token?(sys_descr, sys_name, [
        "switch",
        "usw",
        "ethernet switch",
        "srlinux",
        "7220 ixr",
        "7250 ixr"
      ]) or nokia_srlinux_oid?(sys_object_id)

    has_ap_token? =
      contains_any_token?(sys_descr, sys_name, [
        "access point",
        "uap",
        "u6-",
        "wireless",
        "nanohd"
      ])

    cond do
      has_ap_token? ->
        {"Access Point", 99}

      has_switch_token? ->
        {"Switch", 10}

      has_router_token? or ip_forwarding == 1 ->
        {"Router", 12}

      true ->
        {nil, 0}
    end
  end

  defp normalize_sys_object_id(oid) when is_binary(oid),
    do: oid |> String.trim() |> String.trim_leading(".")

  defp normalize_sys_object_id(_), do: ""

  defp nokia_srlinux_oid?(oid) when is_binary(oid),
    do: String.starts_with?(oid, "1.3.6.1.4.1.6527.1.20")

  defp nokia_srlinux_oid?(_), do: false

  defp contains_any_token?(sys_descr, sys_name, tokens) do
    Enum.any?(tokens, fn token ->
      String.contains?(sys_descr, token) || String.contains?(sys_name, token)
    end)
  end

  defp parse_int_value(nil), do: nil

  defp parse_int_value(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  def merge_classification_metadata(metadata, classification) do
    classification = if is_map(classification), do: classification, else: %{}
    existing_passive = if is_map(metadata), do: Map.get(metadata, "passive_classification")
    existing_protocols = if is_map(metadata), do: Map.get(metadata, "observed_protocols")
    existing_evidence = if is_map(metadata), do: Map.get(metadata, "classification_evidence")
    existing_class = if is_map(metadata), do: Map.get(metadata, "device_class")
    existing_purdue = if is_map(metadata), do: Map.get(metadata, "purdue_level")
    existing_firmware = if is_map(metadata), do: Map.get(metadata, "firmware_version")
    existing_os_family = if is_map(metadata), do: Map.get(metadata, "os_family")

    existing_pack_version =
      if is_map(metadata), do: Map.get(metadata, "classification_pack_version")

    existing_chain = if is_map(metadata), do: Map.get(metadata, "classification_chain")

    new_chain = Map.get(classification, :classification_chain)
    new_pack_version = Map.get(classification, :pack_version)
    new_class = Map.get(classification, :device_class)

    stale_mdns? =
      stale_mdns_service_chain?(existing_chain) and
        mdns_reflector_or_infra?(metadata, classification)

    existing_evidence =
      if stale_mdns?,
        do: reject_mdns_service_evidence(existing_evidence),
        else: existing_evidence

    {existing_chain, existing_pack_version, existing_class} =
      if stale_mdns? and not non_bare_mdns_chain?(new_chain) do
        {nil, nil, nil}
      else
        {existing_chain, existing_pack_version, if(stale_mdns?, do: nil, else: existing_class)}
      end

    metadata = strip_classification_metadata(metadata)

    metadata =
      case Map.get(classification, :rule_id) do
        nil ->
          metadata

        rule_id ->
          metadata
          |> Map.put("classification_source", Map.get(classification, :source))
          |> Map.put("classification_rule_id", rule_id)
          |> Map.put("classification_confidence", Map.get(classification, :confidence))
          |> Map.put("classification_reason", Map.get(classification, :reason))
      end

    protocols =
      AssetClassification.normalize_protocols(
        List.wrap(existing_protocols) ++ List.wrap(Map.get(classification, :observed_protocols))
      )

    evidence =
      AssetClassification.normalize_evidence(
        List.wrap(Map.get(classification, :evidence)) ++ List.wrap(existing_evidence)
      )

    final_chain = new_chain || existing_chain

    final_pack_version =
      case final_chain do
        nil -> new_pack_version
        _ -> new_pack_version || existing_pack_version
      end

    metadata
    |> maybe_put_map_value("passive_classification", existing_passive)
    |> maybe_put_map_value("classification_pack_version", final_pack_version)
    |> maybe_put_map_value("classification_chain", final_chain)
    |> maybe_put_map_value("device_class", new_class || existing_class)
    |> maybe_put_map_value(
      "purdue_level",
      AssetClassification.normalize_purdue_level(
        Map.get(classification, :purdue_level) || existing_purdue
      )
    )
    |> maybe_put_map_value("os_family", Map.get(classification, :os_family) || existing_os_family)
    |> maybe_put_map_value(
      "firmware_version",
      Map.get(classification, :firmware_version) || existing_firmware
    )
    |> maybe_put_non_empty_list("observed_protocols", protocols)
    |> maybe_put_non_empty_list("classification_evidence", evidence)
  end

  defp stale_mdns_service_chain?(%{"winning_rule_id" => "mdns-service-" <> _}), do: true
  defp stale_mdns_service_chain?(_chain), do: false

  defp non_bare_mdns_chain?(chain) when is_map(chain), do: not stale_mdns_service_chain?(chain)
  defp non_bare_mdns_chain?(_chain), do: false

  defp mdns_reflector_or_infra?(metadata, classification) when is_map(metadata) do
    nested_mdns =
      case Map.get(metadata, "mdns") do
        %{} = map -> map
        _ -> %{}
      end

    device_role =
      Map.get(metadata, "device_role") ||
        Map.get(metadata, "_device_role") ||
        Map.get(metadata, "role") ||
        Map.get(classification, :role)

    device_type =
      Map.get(metadata, "type") ||
        Map.get(metadata, "device_type") ||
        Map.get(classification, :type)

    mdns_services =
      Map.get(metadata, "mdns.service_types") ||
        Map.get(metadata, "mdns_services") ||
        Map.get(nested_mdns, "service_types")

    ambiguous_model =
      Map.get(metadata, "mdns.ambiguous_model") ||
        Map.get(nested_mdns, "ambiguous_model")

    truthy_flag?(ambiguous_model) or
      ClassificationRulePack.mdns_reflector?(%{
        "device_role" => device_role,
        "type" => device_type,
        "mdns.service_types" => mdns_services
      })
  end

  defp mdns_reflector_or_infra?(_metadata, _classification), do: false

  defp truthy_flag?(true), do: true

  defp truthy_flag?(value) when is_binary(value),
    do: value |> String.trim() |> String.downcase() == "true"

  defp truthy_flag?(_value), do: false

  defp reject_mdns_service_evidence(evidence) do
    evidence
    |> List.wrap()
    |> Enum.reject(fn
      %{"rule_id" => "mdns-service-" <> _} -> true
      _ -> false
    end)
  end

  defp maybe_put_non_empty_list(map, _key, []), do: map
  defp maybe_put_non_empty_list(map, key, list), do: Map.put(map, key, list)

  def strip_classification_metadata(metadata) when is_map(metadata) do
    Enum.reduce(@classification_metadata_keys, metadata, &Map.delete(&2, &1))
  end

  def strip_classification_metadata(_metadata), do: %{}

  @doc """
  Merges `incoming` metadata into `existing`, deep-merging nested `"dpi"`
  (per protocol) and `"passive_fingerprint"` (per protocol, `os`, and `recog`
  protocol) maps so observations accumulate across protocols instead of
  overwriting earlier ones.
  """
  def merge_device_metadata(existing, incoming) when is_map(existing) and is_map(incoming) do
    existing
    |> Map.merge(incoming)
    |> merge_nested_key("dpi", existing, incoming, &merge_dpi_map/2)
    |> merge_nested_key(
      "passive_fingerprint",
      existing,
      incoming,
      &merge_passive_fingerprint_map/2
    )
  end

  def merge_device_metadata(existing, _incoming) when is_map(existing), do: existing
  def merge_device_metadata(_existing, incoming) when is_map(incoming), do: incoming
  def merge_device_metadata(_existing, _incoming), do: %{}

  defp merge_nested_key(merged, key, existing, incoming, merge_fn) do
    case {Map.get(existing, key), Map.get(incoming, key)} do
      {existing_map, incoming_map} when is_map(existing_map) and is_map(incoming_map) ->
        Map.put(merged, key, merge_fn.(existing_map, incoming_map))

      _ ->
        merged
    end
  end

  defp merge_dpi_map(existing, incoming) do
    Map.merge(existing, incoming, fn _protocol, existing_val, incoming_val ->
      if is_map(existing_val) and is_map(incoming_val) do
        merge_protocol_entry(existing_val, incoming_val, "last_observed_at")
      else
        if is_nil(incoming_val), do: existing_val, else: incoming_val
      end
    end)
  end

  defp merge_passive_fingerprint_map(existing, incoming) do
    Map.merge(existing, incoming, fn
      "recog", existing_recog, incoming_recog
      when is_map(existing_recog) and is_map(incoming_recog) ->
        Map.merge(existing_recog, incoming_recog, fn _proto, ex_proto, in_proto ->
          if is_map(ex_proto) and is_map(in_proto) do
            merge_non_nil_map(ex_proto, in_proto)
          else
            if is_nil(in_proto), do: ex_proto, else: in_proto
          end
        end)

      _key, existing_val, incoming_val
      when is_map(existing_val) and is_map(incoming_val) ->
        merge_protocol_entry(existing_val, incoming_val, "observed_at")

      _key, existing_val, incoming_val ->
        if is_nil(incoming_val), do: existing_val, else: incoming_val
    end)
  end

  defp merge_protocol_entry(existing, incoming, ts_key) do
    base =
      if Map.keys(incoming) == ["observed"] do
        existing
      else
        Map.delete(existing, "observed")
      end

    merged = merge_non_nil_map(base, incoming)

    case latest_iso8601(Map.get(existing, ts_key), Map.get(incoming, ts_key)) do
      nil -> merged
      latest -> Map.put(merged, ts_key, latest)
    end
  end

  defp merge_non_nil_map(existing, incoming) do
    Enum.reduce(incoming, existing, fn
      {_k, nil}, acc -> acc
      {k, v}, acc -> Map.put(acc, k, v)
    end)
  end

  defp latest_iso8601(nil, incoming), do: incoming
  defp latest_iso8601(existing, nil), do: existing

  defp latest_iso8601(existing, incoming) when is_binary(existing) and is_binary(incoming) do
    case {DateTime.from_iso8601(existing), DateTime.from_iso8601(incoming)} do
      {{:ok, existing_dt, _}, {:ok, incoming_dt, _}} ->
        if DateTime.after?(existing_dt, incoming_dt), do: existing, else: incoming

      _ ->
        incoming
    end
  end

  defp latest_iso8601(_existing, incoming), do: incoming

  defp maybe_put_map_value(map, _key, value) when value in [nil, ""], do: map
  defp maybe_put_map_value(map, key, value), do: Map.put(map, key, value)

  defp empty_map_to_nil(map) when is_map(map) and map_size(map) == 0, do: nil
  defp empty_map_to_nil(map), do: map

  def merge_inferred_map(explicit, inferred) when is_map(explicit) and is_map(inferred),
    do: Map.merge(inferred, explicit)

  def merge_inferred_map(explicit, _inferred) when is_map(explicit) and map_size(explicit) > 0,
    do: explicit

  def merge_inferred_map(_explicit, inferred), do: inferred
end
