defmodule ServiceRadar.Inventory.Sync.SourcePolicy do
  @moduledoc """
  Source-aware identifier policy: which sources are observers (their
  agent_id must not become a device identifier), when MACs are eligible,
  and the effective identifier set for an update.
  """
  alias ServiceRadar.Identity.AliasPolicy
  alias ServiceRadar.Inventory.Identity.Address
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Inventory.IdentityReconciler

  @agent_self_report_source "agent-self-report"

  @doc """
  The source string an agent uses when reporting about ITSELF.

  First-party by construction: the agent is the subject of the update, not an
  observer of some other host, so its `agent_id` is allowed to anchor the device.
  Observer sources that carry an `agent_id` are describing another host they saw,
  which is why `observer_agent_source?/1` demotes them; `agent_host_statement?/1`
  covers enrichment-only statements about the agent's own host.
  """
  @spec agent_self_report_source() :: String.t()
  def agent_self_report_source, do: @agent_self_report_source

  @doc """
  True when the update is an agent reporting about itself.

  Kept as a named predicate rather than an inline string compare so the three
  properties this source depends on are testable as a set: it must not be an
  observer, it must not be enrichment-only, and its `agent_id` must be admitted.
  `observer_agent_source?/1` is a positive list, so a new source is first-party
  by DEFAULT -- which means nothing would fail loudly if someone later swept this
  one into `enrichment_only_source?/1` and silently removed its ability to create
  a device. The tests around this predicate are that alarm.
  """
  @spec agent_self_report_source?(map()) :: boolean()
  def agent_self_report_source?(update) when is_map(update) do
    String.downcase(to_string(update.source || "")) == @agent_self_report_source
  end

  def agent_self_report_source?(_update), do: false

  @doc """
  True when the update describes the reporting agent's OWN host.

  netprobe's process listing is the one such source: it lists the sockets open on
  the machine the agent runs on. Its attested `agent_id` therefore names the
  device, unlike every other netprobe source, whose `agent_id` names whoever
  overheard the device.

  It is recognised by `identity_source` alone, because the listing shares
  `source: "passive-netprobe"` with fingerprints and DPI, and those describe
  other hosts. An update that lost its `identity_source` is treated as one of
  them.

  Unlike `agent_self_report_source?/1` it stays in `enrichment_only_source?/1`: a
  listing adds detail to the agent's device and never creates one.
  """
  @spec agent_host_statement?(map() | term()) :: boolean()
  def agent_host_statement?(update) when is_map(update) do
    metadata = update.metadata || %{}
    String.downcase(to_string(metadata["identity_source"] || "")) == "netprobe_process"
  end

  def agent_host_statement?(_update), do: false

  def valid_ip?(value) when is_binary(value), do: String.trim(value) != ""
  def valid_ip?(_value), do: false

  def include_agent_identifier?(update, ids) do
    ids.agent_id not in [nil, ""] and not observer_agent_source?(update)
  end

  @doc """
  Return the identifier types that may be looked up and registered for an
  update.

  Integration admission belongs to the extractor (`Ids`), so lookup and
  registration share its decision without a second provider-specific veto.
  """
  def identifier_types(update, ids) do
    Ids.identifier_priority()
    |> Enum.reject(&(&1 == :mac))
    |> Enum.reject(&(&1 == :agent_id and not include_agent_identifier?(update, ids)))
    |> Enum.reject(
      &(&1 == :integration_id and Ids.get_identifier_values(:integration_id, ids) == [])
    )
  end

  def include_mac_identifier?(update) do
    metadata = update.metadata || %{}

    cond do
      passive_census_source?(update) -> census_anchorable_mac?(metadata)
      mapper_like_source?(update) -> mapper_primary_mac?(metadata)
      true -> true
    end
  end

  @doc """
  True for the netprobe passive L2 device census (ARP/NDP sightings).

  The census sees whatever is on the wire, which is excellent evidence that
  something was present and poor evidence of what it durably is.
  """
  def passive_census_source?(update) when is_map(update) do
    source = String.downcase(to_string(update.source || ""))
    metadata = update.metadata || %{}
    identity_source = String.downcase(to_string(metadata["identity_source"] || ""))

    source in ["passive-census", "netprobe-census"] or
      identity_source in ["passive_census", "netprobe_census"]
  end

  def passive_census_source?(_update), do: false

  @doc """
  True for sources that may only ENRICH a device that already exists.

  netprobe mDNS is the first of these. An mDNS announcement is a claim a host
  makes about itself on a multicast group anyone can join: it is good evidence
  about what a device *is*, and no evidence that the device is on this segment,
  at that address, or reachable at all. The census already establishes presence
  from ARP/NDP, which is unforgeable in the way that matters here -- it is the
  device answering for its own address rather than describing itself.

  So an enrichment-only update whose MAC resolves to no known device is
  DISCARDED rather than used to mint one. Without that rule a single spoofed
  announcement creates a device, and the resulting record has a name, a model
  and a type but no sighting behind any of them.

  This is a stricter rule than `include_mac_identifier?/1` expresses. That
  predicate decides whether a MAC may be *used*; this one decides whether the
  update may bring a device into existence at all, which no metadata check can
  answer.

  `passive-netprobe` (TCP/TLS/HTTP fingerprints and DPI) belongs here for a
  second, sharper reason, and being listed here fixes a REPRODUCED over-merge.
  The agent stamps the COLLECTOR's `agent_id` on every fingerprint update, both
  top-level and in metadata. `agent_id` is first in `Ids.identifier_priority/0`,
  so while this source was unclassified it was also absent from
  `observer_agent_source?/1` -- which is exactly the predicate that demotes a
  collector's own id from an identifying attribute to an observation. Every
  fingerprinted host therefore strong-matched the collector's OWN device.
  Reproduced against a real database in
  `test/serviceradar/inventory/sync_ingestor_passive_netprobe_identity_test.exs`:
  collector and host came back with one shared uid.

  Listing it here fixes both halves at once, because `observer_agent_source?/1`
  covers every enrichment-only source except a statement about the agent's own
  host (`agent_host_statement?/1`): the collector's id stops
  identifying the host, AND a fingerprint can no longer mint a device. That
  second half matters as much as the first -- a fingerprint's only subject key
  is an IP, and an IP-keyed device with nothing anchoring it is the IP-squatting
  failure. A SYN fingerprint says what something at an address looks like; the
  census says something is there. Only the census may create.
  """
  def enrichment_only_source?(update) when is_map(update) do
    source = String.downcase(to_string(update.source || ""))
    metadata = update.metadata || %{}
    identity_source = String.downcase(to_string(metadata["identity_source"] || ""))

    source in ["netprobe-mdns", "passive-mdns", "passive-netprobe"] or
      identity_source in [
        "netprobe_mdns",
        "netprobe_fingerprint",
        "netprobe_dpi",
        "netprobe_process",
        "netprobe_asset_classification"
      ]
  end

  def enrichment_only_source?(_update), do: false

  @doc """
  True when this update may bring a device into existence.

  This is the "is there enough evidence to justify a row?" question. Some
  sources (`enrichment_only_source?/1`) may never create, regardless of
  payload. Some observations are the wrong *kind of evidence* even from a
  source that otherwise may: an RFC 5227 ARP probe is a MAC asking whether an
  address is free, and must not mint a `platform.ocsf_devices` row.

  The judgement is per source, not global. An AWX host addressed only by DNS
  name is real inventory with no IP to record; refusing it would drop the
  row. The ARP probe is the opposite case. Proxmox, NetBox, and hypervisor
  enrichment already skip address-less records at the producer; this copies
  that rule so a slipped payload cannot mint the row they refused.

  SyncIngestor consults this BEFORE BatchResolver mints a uid, so a "no"
  cannot be bypassed by the raw-Ecto writer that follows.

  Passive census creation requires a parseable, non-loopback, non-unspecified
  address and either an eligible MAC identifier or an IP accepted by
  `AliasPolicy.valid_alias_ip?/1`. A link-local address therefore needs an
  eligible MAC; a rotating MAC alone cannot anchor that sighting.
  """
  @spec sufficient_to_create?(map() | term()) :: boolean()
  def sufficient_to_create?(update) when is_map(update) do
    cond do
      enrichment_only_source?(update) -> false
      passive_census_source?(update) -> census_may_create?(update)
      ip_required_source?(update) and not valid_ip?(ip_of(update)) -> false
      true -> true
    end
  end

  def sufficient_to_create?(_update), do: false

  # A census sighting may mint a device only when it saw an address a device can
  # actually HOLD, and carries something able to anchor the row. Both halves
  # reuse a predicate that already exists; the create gate simply never
  # consulted either one.
  #
  # First half -- `valid_ip?/1` asks only whether the string is non-empty, which
  # is why the previous ARP-probe rule let two probe shapes through:
  #
  #   * `::` is the source address of an IPv6 DAD neighbour solicitation, and
  #     `0.0.0.0` is an RFC 5227 ARP probe that spells its zero sender address
  #     out instead of leaving the field blank. Both ask the same "is this
  #     address free?" question the blank case is already refused for; they just
  #     do not arrive as an empty string. `Address.rank/1` scores them 0, along
  #     with loopback and anything unparseable.
  #
  # Second half -- a link-local address IS held, so it clears the first half.
  # What it cannot do is identify: `AliasPolicy` bars `fe80::/10` and
  # `169.254/16` as identity evidence for THIS source (a vendor shipping a fixed
  # `fe80::1` would otherwise merge every router into one device), and
  # `include_mac_identifier?/1` bars a rotating MAC from anchoring. A sighting
  # that fails both mints a device with no identifier at all, so nothing can
  # ever match it again and the next rotation mints another -- the anchorless
  # failure `census_anchorable_mac?/1` exists to prevent, reached around the
  # side by a link-local address. NDP runs on link-local by design, so this is
  # the census's normal traffic, not an edge case.
  #
  # A link-local sighting with a burned-in MAC still creates: the MAC anchors
  # it, and refusing it would drop a real IPv6-only host from inventory.
  defp census_may_create?(update) do
    ip = ip_of(update)

    Address.rank(ip) > 0 and
      (include_mac_identifier?(update) or AliasPolicy.valid_alias_ip?(ip))
  end

  # Producers that already refuse an empty IP. Defense in depth: if an
  # address-less payload still reaches SyncIngestor, do not mint a row.
  defp ip_required_source?(update) do
    source = String.downcase(to_string(update.source || ""))
    source in ["proxmox", "netbox", "hypervisor_enrichment"]
  end

  defp ip_of(update), do: Map.get(update, :ip, Map.get(update, "ip"))

  # A randomized MAC must never anchor a canonical device.
  #
  # iOS and Android rotate their MAC per SSID, so a passive census would mint a
  # fresh device on every rotation -- the anchorless-device and IP-squatting
  # failure mode, at far higher volume than any sweep produces.
  #
  # This predicate decides lookup and registration, and only for the census.
  # The uid is decided in `Ids`: a locally administered MAC is never a strong
  # identifier (`Ids.has_strong_identifier?/1`), so an update whose only MAC is
  # one is named by its address (`Ids.generate_deterministic_device_id/1`) on
  # every path, and a census sighting of a randomized MAC is address-only.
  # Other sources still register a locally administered MAC (medium
  # confidence), so an existing VM or container device they already hold keeps
  # resolving through that identifier row (`BatchResolver`, `Resolver`).
  defp census_anchorable_mac?(metadata) when is_map(metadata) do
    case metadata["mac"] || metadata["identity_mac"] do
      nil -> false
      mac -> not Mac.locally_administered_mac?(mac)
    end
  end

  defp census_anchorable_mac?(_metadata), do: false

  @doc """
  True when the update's address is an observation: the source saw the device
  at that address, so the address may move to it from a stale holder.

  An address is evidence, not identity, and it follows the device observed at
  it. That rule needs a fresh sighting: after DHCP churn the existing holder of
  the address is the stale one. These sources report where a device was seen:

    * Armis, which reports the address it observed the device at;
    * the passive census (ARP/NDP), the device answering for its own address;
    * mapper/SNMP discovery, which polled the device at the address;
    * an agent reporting about itself.

  Declarative inventories (AWX, NetBox, Proxmox, hypervisor enrichment,
  generic integrations) are not on this list: their address is configuration,
  which can lag the network, so it never takes a live address from its holder.
  """
  @spec observed_address_source?(map() | term()) :: boolean()
  def observed_address_source?(update) when is_map(update) do
    metadata = update.metadata || %{}
    integration_type = String.downcase(to_string(metadata["integration_type"] || ""))

    integration_type == "armis" or
      String.downcase(to_string(update.source || "")) == "armis" or
      passive_census_source?(update) or
      mapper_like_source?(update) or
      agent_self_report_source?(update)
  end

  def observed_address_source?(_update), do: false

  def mapper_like_source?(update) do
    source = String.downcase(update.source || "")
    metadata = update.metadata || %{}
    identity_source = String.downcase(to_string(metadata["identity_source"] || ""))

    source in ["mapper", "sweep", "network_discovery"] or
      identity_source in ["mapper_ip_seed", "mapper_primary_mac_seed"]
  end

  @doc """
  True when `agent_id` on the update names the OBSERVER rather than the device
  being described.

  The passive census is the strongest case of this: the collector never touches
  the devices it reports, it only overhears their ARP/NDP on the wire. Letting
  its `agent_id` register as a device identifier would give every device on the
  segment the same identifier and collapse them onto one another -- the same
  over-merge failure that `mapper` and `sweep` are excluded here to avoid.

  mDNS is the same collector overhearing the same wire, so it is covered here
  too. The process listing comes from that collector as well, but describes its
  own host, so there the `agent_id` IS the device's (`agent_host_statement?/1`).
  """
  def observer_agent_source?(update) do
    source = String.downcase(to_string(update.source || ""))

    mapper_like_source?(update) or
      passive_census_source?(update) or
      (enrichment_only_source?(update) and not agent_host_statement?(update)) or
      source in ["armis", "snmp", "snmp-metrics", "snmp_metrics"]
  end

  defp mapper_primary_mac?(metadata) when is_map(metadata) do
    kind =
      metadata
      |> Map.get("identity_mac_kind", "")
      |> to_string()
      |> String.downcase()

    kind in ["primary", "management", "chassis"]
  end

  defp mapper_primary_mac?(_metadata), do: false

  def effective_identifiers(update) do
    ids = IdentityReconciler.extract_strong_identifiers(update)

    if observer_agent_source?(update) do
      # Observer agent_id identifies the scanner/poller, not the discovered endpoint.
      %{ids | agent_id: nil}
    else
      ids
    end
  end
end
