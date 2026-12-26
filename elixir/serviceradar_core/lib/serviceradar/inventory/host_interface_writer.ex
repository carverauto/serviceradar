defmodule ServiceRadar.Inventory.HostInterfaceWriter do
  @moduledoc """
  Refreshes control-plane interface ownership from indexed Sysmon observations.
  Only the reporting agent's live device link can supply the device ID. Never
  promote a name lookup back into fresh evidence for that same lookup.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Repo

  require Ash.Expr
  require Logger

  @mac ~r/\A(?:[a-f0-9]{2}:){5}[a-f0-9]{2}\z/
  @statuses %{
    "up" => 1,
    "down" => 2,
    "testing" => 3,
    "unknown" => 4,
    "dormant" => 5,
    "notpresent" => 6,
    "lowerlayerdown" => 7
  }

  @doc false
  @spec eligible_rows([map()], %{String.t() => String.t()}) ::
          {[map()], %{String.t() => String.t()}}
  def eligible_rows(_rows, devices) when map_size(devices) == 0, do: {[], %{}}

  def eligible_rows(rows, devices) do
    now = DateTime.utc_now()
    eligible = Enum.filter(rows, &(not is_nil(observation(&1, devices, now))))
    agent_ids = eligible |> Enum.map(& &1.agent_id) |> Enum.uniq()
    {eligible, Map.take(devices, agent_ids)}
  end

  @doc "Observe original decoded points, before attribution can fill a missing index."
  def write_rows(_rows, devices) when map_size(devices) == 0, do: :ok

  def write_rows(rows, devices) do
    now = DateTime.utc_now()

    rows
    |> Enum.reduce(%{}, fn row, ports ->
      case observation(row, devices, now) do
        nil -> ports
        port -> Map.update(ports, {port.device_id, port.if_index}, port, &newest(&1, port))
      end
    end)
    |> Map.values()
    |> Enum.reject(& &1[:conflict])
    |> persist()
  rescue
    error ->
      Logger.warning("Host interface inventory refresh failed", error: inspect(error.__struct__))
      :ok
  end

  defp observation(
         %{
           agent_host_metric: true,
           agent_id: agent,
           device_id: nil,
           if_index: index,
           metric_type: "sysmon.network",
           metric_name: "network.bytes_recv",
           timestamp: time,
           tags: %{"interface" => name},
           metadata:
             %{
               "interface_kind" => kind,
               "oper_state" => state,
               "kind" => "sum",
               "temporality" => "cumulative"
             } = metadata
         } = row,
         devices,
         now
       )
       when is_integer(index) and index in 1..2_147_483_647 and is_binary(name) and
              byte_size(name) in 1..255 do
    with uid when is_binary(uid) <- Map.get(devices, agent),
         true <- DateTime.compare(time, now) != :gt and DateTime.diff(now, time) <= 900,
         status when is_integer(status) <- Map.get(@statuses, state),
         {:ok, mac} <- address(kind, name, metadata) do
      seen = DateTime.truncate(time, :second)

      Map.merge(
        %{
          device_id: uid,
          agent_id: agent,
          gateway_id: row.gateway_id,
          partition: row.partition || "default",
          timestamp: seen,
          created_at: seen,
          interface_uid: "ifindex:#{index}",
          if_index: index,
          if_name: name,
          if_oper_status: status,
          interface_kind: kind,
          if_phys_address: mac,
          metadata: %{"source" => "sysmon"}
        },
        Interface.initial_oper_status_timestamps(status, seen)
      )
    else
      _ -> nil
    end
  end

  defp observation(_row, _devices, _now), do: nil

  defp address("physical", _, %{"interface_mac" => mac}) when is_binary(mac) do
    if Regex.match?(@mac, mac) and not is_nil(Mac.normalize_mac(mac)) and
         not Mac.multicast_mac?(mac),
       do: {:ok, mac}
  end

  defp address("virtual", name, _), do: if(Interface.guest_port_name?(name), do: {:ok, nil})
  defp address("tunnel", _, _), do: {:ok, nil}
  defp address(_, _, _), do: nil

  defp newest(left, right) do
    case DateTime.compare(left.timestamp, right.timestamp) do
      :gt -> left
      :lt -> right
      :eq when left == right -> left
      :eq -> Map.put(left, :conflict, true)
    end
  end

  defp persist([]), do: :ok

  defp persist(ports) do
    # Retain aliases, speed, discovery metadata and first-seen time. A
    # different mapper identity at this index must be reconciled by discovery.
    condition =
      Ash.Expr.expr(
        timestamp < upsert_conflict(:timestamp) and
          (timestamp < ago(5, :minute) or is_nil(if_oper_status) or
             if_oper_status != upsert_conflict(:if_oper_status) or
             if_name != upsert_conflict(:if_name) or
             ((get_path(metadata, ["source"]) == "sysmon" or is_nil(if_phys_address)) and
                fragment(
                  "? IS DISTINCT FROM ?",
                  if_phys_address,
                  upsert_conflict(:if_phys_address)
                )) or
             interface_kind != upsert_conflict(:interface_kind)) and
          (get_path(metadata, ["source"]) == "sysmon" or
             (if_name == upsert_conflict(:if_name) and if_index == upsert_conflict(:if_index) and
                (upsert_conflict(:interface_kind) == "virtual" or
                   (interface_kind == upsert_conflict(:interface_kind) and
                      (is_nil(if_phys_address) or
                         if_phys_address == upsert_conflict(:if_phys_address))))))
      )

    result =
      Repo.within_savepoint("host_interface_writer", fn ->
        Ash.bulk_create(ports, Interface, :observe_host,
          actor: SystemActor.system(:metric_envelope_ingestor),
          batch_size: 250,
          return_errors?: true,
          stop_on_error?: false,
          upsert_condition: condition
        )
      end)

    case result do
      %Ash.BulkResult{error_count: 0} ->
        :ok

      result ->
        Logger.warning("Host interface inventory rejected observations",
          count: result.error_count
        )

        :ok
    end
  end
end
