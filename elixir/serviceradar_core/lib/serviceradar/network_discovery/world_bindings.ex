defmodule ServiceRadar.NetworkDiscovery.WorldBindings do
  @moduledoc """
  Feeds the world builder bounded pages of interface ownership, never rates.

  Read the control-plane inventory at one statement snapshot. Include every
  candidate before checking uniqueness so filtering an inactive port cannot
  turn a multi-NIC guest into a single-NIC guest. A port whose index has more
  than one owner cannot be bound or measured, but it still competes for its
  name and hardware address. So does a port without a usable index. An unnamed
  port reports no contested index. Device IDs and host IDs are authoritative.
  Display labels, IP addresses and VM numbers alone are not.
  """

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Inventory.Preparations.ExcludeSupersededLegacyIdentities
  alias ServiceRadar.Repo

  @batch_size 500
  @old_guest ExcludeSupersededLegacyIdentities.superseded_sql(
               :guest,
               "g.provider",
               "g.provider_ref"
             )
  @old_host ExcludeSupersededLegacyIdentities.superseded_sql(
              :host,
              "h.provider",
              "h.provider_ref"
            )

  @sql """
  WITH observed AS (
    SELECT i.*, CASE WHEN i.if_index BETWEEN 1 AND 2147483647 THEN i.if_index END AS usable_index
    FROM platform.discovered_interfaces i
    WHERE i.timestamp BETWEEN $1::timestamptz - interval '1 day' AND $1
  ), ports AS (
    SELECT i.device_id, i.usable_index AS if_index, COALESCE(i.if_name, '') AS if_name, i.if_phys_address,
           i.interface_kind, i.if_oper_status, i.timestamp,
           i.interface_kind = 'physical' AND i.if_oper_status = 1
             AND COALESCE(i.if_name, '') !~* '^(br|vmbr)([0-9]+|[-_].+)$|[.][0-9]+$|^wg' AS physical,
           i.if_oper_status = 1 AND i.if_name LIKE 'wg%' AS tunnel,
           count(*) OVER (PARTITION BY i.device_id, i.usable_index) AS owners
    FROM observed i
    JOIN platform.ocsf_devices d ON d.uid = i.device_id AND d.deleted_at IS NULL
  ), guest_nics AS (
    SELECT h.device_uid AS host, g.device_uid AS guest,
           CASE g.guest_type WHEN 'vm' THEN 'tap' WHEN 'container' THEN 'veth' END
             || g.vmid::text || 'i' || substring(n.metadata->>'config_key' FROM 4) AS port_name,
           count(*) OVER (PARTITION BY g.device_uid) AS configured,
           n.active, n."exists", n.device_uid, n.host_id, g.host_id AS owner_id
    FROM platform.virtualization_guests g
    JOIN platform.virtualization_hosts h ON h.id = g.host_id AND h.provider = g.provider
    JOIN platform.virtualization_network_interfaces n ON n.guest_id = g.id AND n.provider = g.provider
    JOIN platform.ocsf_devices d ON d.uid = g.device_uid AND d.deleted_at IS NULL
    WHERE g.provider = 'proxmox' AND g.status = 'running' AND h.status = 'online'
      AND g.vmid > 0 AND h.device_uid <> g.device_uid
      AND g.observed_at BETWEEN $1::timestamptz - interval '30 minutes' AND $1
      AND h.observed_at BETWEEN $1::timestamptz - interval '30 minutes' AND $1
      AND n.observed_at = g.observed_at
      AND n.metadata->>'config_key' ~ '^net[0-9]+$'
      AND NOT #{@old_guest} AND NOT #{@old_host}
  ), guest_ports AS (
    SELECT p.device_id, p.if_index, p.if_name, n.guest, p.owners,
           count(*) OVER (PARTITION BY p.device_id, n.guest) AS candidates
    FROM guest_nics n
    JOIN ports p ON p.device_id = n.host AND p.if_name = n.port_name
    WHERE n.configured = 1 AND n.host_id = n.owner_id AND n.device_uid = n.guest
      AND n.active IS NOT FALSE AND n."exists" IS NOT FALSE
      AND p.interface_kind = 'virtual' AND p.if_oper_status = 1
      AND p.timestamp >= $1::timestamptz - interval '30 minutes'
  )
  SELECT 'physical', device_id, if_index, if_name, if_phys_address
  FROM ports
  WHERE if_index IS NOT NULL AND owners = 1 AND physical AND if_name <> ''
  UNION ALL
  SELECT 'tunnel', device_id, if_index, if_name, NULL
  FROM ports
  WHERE if_index IS NOT NULL AND owners = 1 AND tunnel
  UNION ALL
  SELECT 'ambiguous', device_id, CASE WHEN owners > 1 THEN if_index END,
         CASE WHEN physical OR tunnel THEN if_name ELSE '' END,
         CASE WHEN physical THEN if_phys_address END
  FROM ports
  WHERE (if_index IS NOT NULL AND owners > 1)
     OR (if_index IS NULL AND (physical OR tunnel))
     OR (physical AND if_name = '')
  UNION ALL
  SELECT 'guest', device_id, if_index, if_name, guest
  FROM guest_ports
  WHERE if_index IS NOT NULL AND owners = 1 AND candidates = 1
  """

  @doc "The callback acknowledges each page or stops the publication on error."
  def stream(callback, now \\ DateTime.utc_now()) when is_function(callback, 1) do
    case Repo.transaction(fn -> read_pages(callback, now) end) do
      {:ok, :ok} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp read_pages(callback, now) do
    Repo
    |> SQL.stream(@sql, [now], max_rows: @batch_size)
    |> Enum.each(fn %{rows: rows} ->
      case callback.(Enum.map(rows, &decode_binding/1)) do
        :ok -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp decode_binding(["physical", device, index, name, address]),
    do: {:physical, device, index, name, address}

  defp decode_binding(["tunnel", device, index, name, nil]), do: {:tunnel, device, index, name}

  defp decode_binding(["ambiguous", device, index, name, address]),
    do: {:ambiguous, device, index, name, address}

  defp decode_binding(["guest", host, index, name, guest]), do: {:guest, host, index, name, guest}
end
