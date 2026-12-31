defmodule ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.MetadataGroups do
  @moduledoc false

  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Values
  alias ServiceRadarWebNGWeb.SnmpDisplay

  def metadata_summary_groups(row) do
    metadata = Values.row_metadata(row)
    sources = metadata_discovery_source_set(row)

    Enum.reject(
      [
        metadata_group("Integration", "hero-arrow-path-rounded-square", [
          metadata_item("Type", Values.metadata_lookup(metadata, "integration_type")),
          metadata_item("Query label", Values.metadata_lookup(metadata, "query_label")),
          metadata_item("Sync service", Values.metadata_lookup(metadata, "sync_service_id"),
            mono: true,
            href: Values.metadata_lookup(metadata, "sync_service_path")
          ),
          metadata_item("Sync run", Values.metadata_lookup(metadata, "sync_run_id"), mono: true),
          metadata_item(
            "Source device ID",
            Values.metadata_first_value(metadata, ["source_device_id", "integration_id"]),
            mono: true
          )
        ]),
        metadata_vendor_group(
          "UniFi",
          "hero-wifi",
          metadata,
          [
            metadata_item("Controller", Values.metadata_lookup(metadata, "controller_name")),
            metadata_item("Role", Values.metadata_lookup(metadata, "device_role")),
            metadata_item("Bridge ports", Values.metadata_lookup(metadata, "bridge_port_count"))
          ],
          ["controller_name", "controller_url", "unifi_api_names", "unifi_api_urls"]
        ),
        metadata_group("SNMP", "hero-radio", [
          metadata_item("Name", Values.metadata_first_value(metadata, ["snmp_name", "sys_name"])),
          metadata_item(
            "Location",
            Values.metadata_first_value(metadata, ["snmp_location", "sys_location"])
          ),
          metadata_item(
            "Contact",
            Values.metadata_first_value(metadata, ["snmp_owner", "sys_owner", "sys_contact"])
          ),
          metadata_item("Object ID", Values.metadata_lookup(metadata, "sys_object_id"), oid: true, mono: true),
          metadata_item(
            "Uptime",
            Values.metadata_uptime(Values.metadata_first_value(metadata, ["uptime", "sys_uptime", "snmp_uptime"]))
          ),
          metadata_item(
            "Description",
            Values.metadata_first_value(metadata, ["snmp_description", "sys_descr"])
          )
        ]),
        metadata_vendor_group(
          "MikroTik",
          "hero-cpu-chip",
          metadata,
          [
            metadata_item("API names", Values.metadata_lookup(metadata, "mikrotik_api_names"))
          ],
          ["mikrotik_api_names", "mikrotik_api_urls"]
        ),
        proxmox_metadata_group(metadata),
        metadata_group("Discovery", "hero-map", [
          metadata_item("Discovery ID", Values.metadata_lookup(metadata, "discovery_id"), mono: true),
          metadata_item(
            "Discovery time",
            Values.metadata_timestamp(Values.metadata_lookup(metadata, "discovery_time")),
            mono: true
          ),
          metadata_item("Mapper job", Values.metadata_lookup(metadata, "mapper_job_name")),
          metadata_item("Mapper job ID", Values.metadata_lookup(metadata, "mapper_job_id"), mono: true)
        ]),
        metadata_group("Classification", "hero-tag", [
          metadata_item("Source", Values.metadata_lookup(metadata, "classification_source")),
          metadata_item("Confidence", Values.metadata_lookup(metadata, "classification_confidence")),
          metadata_item("Reason", Values.metadata_lookup(metadata, "classification_reason"))
        ]),
        armis_metadata_group(metadata, sources),
        netbox_metadata_group(metadata, sources),
        device_descriptor_group(metadata),
        metadata_group("Sweep", "hero-signal", [
          metadata_item("Available count", Values.metadata_lookup(metadata, "scan_available_count")),
          metadata_item("Unavailable count", Values.metadata_lookup(metadata, "scan_unavailable_count")),
          metadata_item("Availability", Values.metadata_lookup(metadata, "scan_availability_percent"))
        ])
      ],
      &(&1.items == [])
    )
  end

  defp metadata_group(title, icon, items, opts \\ []) do
    %{
      title: title,
      icon: icon,
      logo: Keyword.get(opts, :logo),
      items: Enum.reject(items, &is_nil/1)
    }
  end

  defp metadata_vendor_group(title, icon, metadata, items, source_keys) do
    if metadata_source_evidence?(metadata, source_keys) do
      metadata_group(title, icon, items)
    else
      metadata_group(title, icon, [])
    end
  end

  defp proxmox_metadata_group(metadata) when is_map(metadata) do
    if proxmox_metadata_evidence?(metadata) do
      metadata_group(
        "Proxmox",
        "hero-cube-transparent",
        [
          metadata_item("Candidate", Values.metadata_lookup(metadata, "proxmox_candidate")),
          metadata_item("Evidence", Values.metadata_lookup(metadata, "proxmox_candidate_evidence")),
          metadata_item("Service", Values.metadata_lookup(metadata, "proxmox_candidate_service")),
          metadata_item("Port", Values.metadata_lookup(metadata, "proxmox_candidate_port")),
          metadata_item("Title", Values.metadata_lookup(metadata, "proxmox_candidate_title"))
        ],
        logo: :proxmox
      )
    else
      metadata_group("Proxmox", "hero-cube-transparent", [], logo: :proxmox)
    end
  end

  # ---------------------------------------------------------------------------
  # Integration-provenance gating
  #
  # Armis/NetBox cards must only render for devices that genuinely came from
  # those systems. Provenance is proven by a source-specific metadata key
  # (e.g. `armis_device_id`, `netbox_device_id`), an `integration_type` match,
  # or membership in the device's authoritative `discovery_sources` array — NOT
  # by generic look-alike fields (`source_device_id`, `device_role`, `status`,
  # `device_type`) that every discovery source populates. Those generic fields
  # are surfaced under the neutral "Device" group instead, so the label always
  # matches reality.
  # ---------------------------------------------------------------------------

  defp proxmox_metadata_evidence?(metadata) when is_map(metadata) do
    Values.truthy?(Values.metadata_lookup(metadata, "proxmox_candidate")) or
      Values.metadata_present?(Values.metadata_lookup(metadata, "proxmox_candidate_evidence")) or
      metadata_source_evidence?(metadata, ["proxmox_candidate", "proxmox_api"])
  end

  defp armis_metadata_group(metadata, sources) when is_map(metadata) do
    if integration_provenance?(metadata, sources, "armis", ["armis_device_id", "armis_id"]) do
      metadata_group(
        "Armis",
        "hero-shield-check",
        [
          metadata_item(
            "Device ID",
            Values.metadata_first_value(metadata, ["armis_device_id", "armis_id"]),
            mono: true,
            external_href: Values.metadata_lookup(metadata, "armis_device_url")
          ),
          metadata_item(
            "Type",
            Values.metadata_first_value(metadata, ["armis_type", "device_type", "type"])
          ),
          metadata_item(
            "Category",
            Values.metadata_first_value(metadata, ["armis_category", "category"])
          ),
          metadata_item(
            "Boundaries",
            Values.metadata_first_value(metadata, ["armis_boundary_names", "boundary_names"])
          ),
          metadata_item("Risk level", Values.metadata_lookup(metadata, "armis_risk_level")),
          metadata_item(
            "Risk score",
            Values.metadata_first_value(metadata, ["armis_risk_score", "risk_score"])
          ),
          metadata_item(
            "Tags",
            Values.metadata_first_value(metadata, ["armis_tags", "source_tags", "tags"])
          ),
          metadata_item(
            "Visibility",
            Values.metadata_first_value(metadata, ["armis_visibility", "visibility"])
          ),
          metadata_item(
            "Purdue level",
            Values.metadata_first_value(metadata, ["armis_purdue_level", "purdue_level"])
          ),
          metadata_item(
            "Serial numbers",
            Values.metadata_first_value(metadata, [
              "armis_serial_numbers",
              "serial_numbers",
              "serial_number"
            ])
          )
        ],
        logo: :armis
      )
    else
      metadata_group("Armis", "hero-shield-check", [], logo: :armis)
    end
  end

  defp netbox_metadata_group(metadata, sources) when is_map(metadata) do
    netbox_keys = ["netbox_device_id", "netbox_id", "netbox_role", "netbox_device_type", "netbox_tags"]

    if integration_provenance?(metadata, sources, "netbox", netbox_keys) do
      metadata_group(
        "NetBox",
        "hero-server-stack",
        [
          metadata_item(
            "Device ID",
            Values.metadata_first_value(metadata, ["netbox_device_id", "netbox_id"]),
            mono: true
          ),
          metadata_item(
            "Site",
            Values.summarize_json_metadata(Values.metadata_first_value(metadata, ["site", "site_name", "site_slug"]))
          ),
          metadata_item(
            "Tenant",
            Values.summarize_json_metadata(Values.metadata_first_value(metadata, ["tenant", "tenant_name", "account"]))
          ),
          metadata_item(
            "Role",
            Values.metadata_first_value(metadata, ["netbox_role", "device_role", "role", "device_role_name"])
          ),
          metadata_item("Status", Values.metadata_first_value(metadata, ["status", "device_status"])),
          metadata_item(
            "Platform",
            Values.metadata_first_value(metadata, ["platform", "platform_name"])
          ),
          metadata_item(
            "Rack",
            Values.summarize_json_metadata(Values.metadata_first_value(metadata, ["rack", "rack_name"]))
          ),
          metadata_item(
            "Location",
            Values.summarize_json_metadata(Values.metadata_first_value(metadata, ["location", "location_name"]))
          ),
          metadata_item("Tags", Values.metadata_first_value(metadata, ["netbox_tags", "tags"]))
        ],
        logo: :netbox
      )
    else
      metadata_group("NetBox", "hero-server-stack", [], logo: :netbox)
    end
  end

  # Neutral home for generic device descriptors that any discovery source may
  # populate. These are NOT integration provenance, so they never imply Armis /
  # NetBox / etc. — they simply describe the device. Hardware/OS and identity
  # fields live here too so we do not split the same facts across a second
  # "Inventory" card.
  defp device_descriptor_group(metadata) when is_map(metadata) do
    metadata_group("Device", "hero-computer-desktop", [
      metadata_item(
        "Role",
        Values.metadata_first_value(metadata, ["device_role", "role", "device_role_name"])
      ),
      metadata_item("Type", Values.metadata_first_value(metadata, ["device_type", "type"])),
      metadata_item("Status", Values.metadata_first_value(metadata, ["status", "device_status"])),
      metadata_item("Manufacturer", Values.metadata_lookup(metadata, "manufacturer")),
      metadata_item("Model", Values.metadata_lookup(metadata, "model")),
      metadata_item("OS", Values.metadata_lookup(metadata, "operating_system")),
      metadata_item("Identity source", Values.metadata_lookup(metadata, "identity_source")),
      metadata_item("Identity state", Values.metadata_lookup(metadata, "identity_state"))
    ])
  end

  defp integration_provenance?(metadata, sources, name, specific_keys) when is_map(metadata) and is_list(specific_keys) do
    MapSet.member?(sources, name) or
      integration_type_matches?(metadata, name) or
      Enum.any?(specific_keys, fn key -> Values.metadata_present?(Values.metadata_lookup(metadata, key)) end)
  end

  defp integration_provenance?(_metadata, _sources, _name, _specific_keys), do: false

  defp integration_type_matches?(metadata, name) when is_map(metadata) do
    case Values.metadata_lookup(metadata, "integration_type") do
      value when is_binary(value) -> String.downcase(value) == name
      _ -> false
    end
  end

  # Build the authoritative set of discovery sources for this device from the
  # top-level `discovery_sources` array (DIRE-merged). Accepts a decoded list,
  # atom values, or a raw Postgres text-array literal ("{armis,sweep}").
  defp metadata_discovery_source_set(row) when is_map(row) do
    row
    |> Map.get("discovery_sources", Map.get(row, :discovery_sources))
    |> normalize_discovery_sources()
    |> MapSet.new()
  end

  defp metadata_discovery_source_set(_row), do: MapSet.new()

  defp normalize_discovery_sources(list) when is_list(list) do
    list
    |> Enum.map(&normalize_discovery_source/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_discovery_sources(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.trim_leading("{")
    |> String.trim_trailing("}")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim(&1, "\""))
    |> normalize_discovery_sources()
  end

  defp normalize_discovery_sources(_value), do: []

  defp normalize_discovery_source(value) when is_binary(value), do: value |> String.trim() |> String.downcase()

  defp normalize_discovery_source(value) when is_atom(value) and not is_nil(value),
    do: value |> Atom.to_string() |> String.downcase()

  defp normalize_discovery_source(_value), do: ""

  defp metadata_source_evidence?(metadata, source_keys) when is_map(metadata) and is_list(source_keys) do
    metadata
    |> metadata_source_names()
    |> Enum.any?(fn source ->
      Enum.any?(source_keys, fn key -> String.contains?(source, metadata_source_token(key)) end)
    end)
  end

  defp metadata_source_evidence?(_metadata, _source_keys), do: false

  defp metadata_source_names(metadata) when is_map(metadata) do
    metadata
    |> Map.take(["source", "classification_source", "integration_type", "identity_source"])
    |> Map.values()
    |> Enum.flat_map(&metadata_source_name_values/1)
    |> Enum.map(&String.downcase/1)
  end

  defp metadata_source_name_values(value) when is_binary(value), do: [value]

  defp metadata_source_name_values(values) when is_list(values) do
    values
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp metadata_source_name_values(_), do: []

  defp metadata_source_token(key) when is_binary(key) do
    key
    |> String.split("_", parts: 2)
    |> List.first()
  end

  def metadata_item(label, value, opts \\ []) do
    if Values.metadata_present?(value) do
      %{
        label: label,
        value:
          if(match?(%DateTime{}, value) or match?(%NaiveDateTime{}, value),
            do: value,
            else: Values.format_metadata_value(value)
          ),
        oid: Keyword.get(opts, :oid, false),
        oid_name: if(opts[:oid], do: SnmpDisplay.object_name(value)),
        mono: Keyword.get(opts, :mono, false),
        href: Keyword.get(opts, :href),
        external_href: Keyword.get(opts, :external_href)
      }
    end
  end
end
