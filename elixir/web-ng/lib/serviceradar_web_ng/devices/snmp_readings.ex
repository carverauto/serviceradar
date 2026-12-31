defmodule ServiceRadarWebNG.Devices.SNMPReadings do
  @moduledoc """
  Bounded, device-scoped reads of the last SNMP facts. This path never
  invokes a poll, resolves a credential or changes a profile.
  """
  alias ServiceRadar.Inventory.DeviceSNMPFact
  alias ServiceRadar.SNMPProfiles.BuiltinTemplates
  alias ServiceRadar.SNMPProfiles.SNMPOIDTemplate
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadarWebNG.Api.Access
  alias ServiceRadarWebNG.Devices.SNMPPresentation
  alias ServiceRadarWebNG.SRQL.EntityAccess

  require Ash.Query

  @page_size 50

  def authorize(scope) do
    with :ok <- EntityAccess.authorize("in:devices", scope) do
      EntityAccess.authorize("in:snmp_metrics", scope)
    end
  end

  def fetch(scope, uid, params) do
    with :ok <- authorize(scope),
         {:ok, page} <- parse_page(Map.get(params, "page", 1)),
         {:ok, %{uid: id}} <- Access.get_device(scope, uid),
         {:ok, rows} <- read_page(scope, id, page),
         facts = Enum.take(rows, @page_size),
         {:ok, profiles} <- read_profiles(scope, facts),
         {:ok, templates} <- read_templates(scope, profiles),
         {:ok, companions} <- read_companions(scope, id, facts) do
      {:ok,
       %{
         device_uid: id,
         data: SNMPPresentation.readings(facts, profiles, companions, DateTime.utc_now(), templates),
         pagination: %{page: page, page_size: @page_size, has_more: length(rows) > @page_size}
       }}
    end
  end

  defp parse_page(value) when is_binary(value) and byte_size(value) <= 6 do
    case Integer.parse(value) do
      {number, ""} -> parse_page(number)
      _ -> {:error, :invalid_page}
    end
  end

  defp parse_page(number) when number in 1..100_000, do: {:ok, number}
  defp parse_page(_), do: {:error, :invalid_page}

  # Keep interface counters in Interfaces. Apply the filter before pagination
  # so that a switch with thousands of ports still shows its sensors first.
  defp read_page(scope, id, page) do
    DeviceSNMPFact
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(device_uid == ^id)
    |> Ash.Query.filter(fragment("ltrim(?, '.') NOT LIKE '1.3.6.1.2.1.2.2.1.%'", oid))
    |> Ash.Query.filter(fragment("ltrim(?, '.') NOT LIKE '1.3.6.1.2.1.31.1.1.1.%'", oid))
    |> Ash.Query.sort(oid_index: :asc, oid: :asc)
    |> Ash.Query.offset((page - 1) * @page_size)
    |> Ash.Query.limit(@page_size + 1)
    |> Ash.read(scope: scope)
  end

  defp read_profiles(scope, facts) do
    ids = facts |> Enum.map(& &1.snmp_profile_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    if ids == [] do
      {:ok, []}
    else
      SNMPProfile
      |> Ash.Query.for_read(:read)
      |> Ash.Query.select([:id, :name, :poll_interval, :enabled, :oid_template_ids])
      |> Ash.Query.filter(id in ^ids)
      |> Ash.read(scope: scope)
    end
  end

  defp read_templates(scope, profiles) do
    ids =
      profiles
      |> Enum.flat_map(&(Map.get(&1, :oid_template_ids) || []))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if ids == [] do
      {:ok, []}
    else
      with {:ok, rows} <-
             SNMPOIDTemplate
             |> Ash.Query.for_read(:read)
             |> Ash.Query.select([:id, :oids])
             |> Ash.Query.filter(id in ^ids)
             |> Ash.read(scope: scope) do
        found_ids = MapSet.new(rows, & &1.id)

        builtin_fallbacks =
          Enum.filter(BuiltinTemplates.seeded(), &(&1.id in ids and not MapSet.member?(found_ids, &1.id)))

        {:ok, rows ++ builtin_fallbacks}
      end
    end
  end

  # A row's label or allocation unit may be on a different page. Fetch only known companion
  # instances in one scoped query instead of walking the whole table.
  defp read_companions(scope, id, facts) do
    oids = facts |> Enum.flat_map(&SNMPPresentation.companion_oids/1) |> Enum.uniq()
    indexes = Enum.map(facts, & &1.oid_index)

    if oids == [] do
      {:ok, []}
    else
      DeviceSNMPFact
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(device_uid == ^id and oid in ^oids and oid_index in ^indexes)
      |> Ash.read(scope: scope)
    end
  end
end
