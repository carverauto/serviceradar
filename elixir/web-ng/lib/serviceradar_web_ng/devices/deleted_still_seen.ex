defmodule ServiceRadarWebNG.Devices.DeletedStillSeen do
  @moduledoc """
  Reads the devices an operator deleted that something still finds.

  The Devices page count, a sweep job's count and the "Deleted, still seen" list all come from
  `listed/2`, so they agree. A device is listed while it has a sighting nobody has acknowledged,
  and counts once however many observers find it. Paging happens in the database.

  A filter names one sweep group. It decides which devices are listed; each listed device still
  shows everything that finds it.

  The counts read the tables directly, so each function checks `devices.view` itself.
  """

  use Boundary,
    top_level?: true,
    deps: [ServiceRadarWebNG, ServiceRadarWebNG.RBAC],
    exports: :all

  import Ecto.Query

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Inventory.DeletedDeviceSighting
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Devices.DeletedStillSeen.Observers
  alias ServiceRadarWebNG.RBAC

  require Ash.Query
  require Logger

  @page_size 50
  @view_permission "devices.view"

  @type filter :: %{optional(:sweep_group_id) => String.t()}

  @type sighting :: %{
          id: String.t(),
          kind: atom(),
          observer: Observers.observer(),
          address: String.t() | nil,
          hostname: String.t() | nil,
          mac: String.t() | nil,
          other_hostname?: boolean(),
          other_mac?: boolean(),
          first_seen_at: DateTime.t(),
          last_seen_at: DateTime.t(),
          seen_count: integer(),
          acknowledged?: boolean(),
          acknowledged_at: DateTime.t() | nil,
          acknowledged_by: String.t() | nil
        }

  @type entry :: %{
          uid: String.t(),
          name: String.t() | nil,
          hostname: String.t() | nil,
          address: String.t() | nil,
          mac: String.t() | nil,
          deleted_at: DateTime.t(),
          deleted_by: String.t() | nil,
          last_seen_at: DateTime.t(),
          sightings: [sighting()],
          reports: String.t()
        }

  @type page :: %{entries: [entry()], total: non_neg_integer(), page: pos_integer(), page_size: pos_integer()}

  @doc "How many deleted devices are listed for `filter`."
  @spec count(map(), filter()) :: {:ok, non_neg_integer()} | {:error, term()}
  def count(scope, filter \\ %{}) do
    authorized(scope, fn -> {:ok, total(listed(filter, false))} end)
  end

  @doc "How many deleted devices are listed, and how many are kept deleted, in one query."
  @spec summary(map()) :: {:ok, %{open: non_neg_integer(), kept: non_neg_integer()}} | {:error, term()}
  def summary(scope) do
    authorized(scope, fn ->
      {:ok,
       Repo.one(
         from(d in subquery(devices(%{})),
           select: %{
             open: filter(count(d.device_uid), d.open),
             kept: filter(count(d.device_uid), not d.open_anywhere)
           }
         )
       )}
    end)
  end

  @doc """
  One page of listed devices: those with an agent online first, then the most recently seen.

  With `kept?`, the devices whose sightings, from every observer, have all been acknowledged. A
  page past the end returns the last one.
  """
  @spec page(map(), filter(), kept?: boolean(), page: pos_integer()) ::
          {:ok, page()} | {:error, term()}
  def page(scope, filter, opts \\ []) do
    authorized(scope, fn ->
      listed = listed(filter, Keyword.get(opts, :kept?, false))
      total = total(listed)
      last_page = max(ceil(total / @page_size), 1)
      page = opts |> Keyword.get(:page, 1) |> max(1) |> min(last_page)

      with {:ok, entries} <- entries(scope, page_uids(listed, page)) do
        {:ok, %{entries: entries, total: total, page: page, page_size: @page_size}}
      end
    end)
  end

  @doc "Every sighting of one deleted device, acknowledged ones included, or nil when it has none."
  @spec entry(map(), String.t()) :: {:ok, entry() | nil} | {:error, term()}
  def entry(scope, device_uid) do
    authorized(scope, fn ->
      with {:ok, entries} <- entries(scope, [device_uid]), do: {:ok, List.first(entries)}
    end)
  end

  @doc """
  What identifies the current reports of a device: an opaque digest of all its sightings,
  acknowledged or not, what they say and whether they are acknowledged. A repeat of the same
  report does not change it. A decision is taken only on the digest of the reports the caller
  was shown.
  """
  @spec reports_digest([DeletedDeviceSighting.t()]) :: String.t()
  def reports_digest(sightings) do
    sightings
    |> Enum.map(&[&1.id, &1.address, &1.hostname, &1.mac, &1.acknowledged])
    |> Enum.sort()
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end

  defp authorized(scope, fun) do
    if RBAC.can?(scope, @view_permission), do: fun.(), else: {:error, :forbidden}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Could not read deleted devices still seen: #{Exception.message(error)}")
      {:error, :unavailable}
  end

  # One row per device that is still an operator deletion.
  defp listed(filter, kept?) do
    if kept? do
      from(d in subquery(devices(filter)), where: d.matched and not d.open_anywhere)
    else
      from(d in subquery(devices(filter)), where: d.open)
    end
  end

  defp devices(filter) do
    group_id = Map.get(filter, :sweep_group_id)

    sightings =
      from(s in "deleted_device_sightings",
        prefix: "platform",
        join: d in "ocsf_devices",
        on: d.uid == s.device_uid,
        prefix: "platform",
        # The agent while it is online, as `Agent.is_online` defines it. A check-in from an
        # agent that has since stopped says nothing about the host now.
        left_join: a in "ocsf_agents",
        on:
          s.observer_kind == "agent" and a.uid == s.observer_ref and a.status == "connected" and
            a.is_healthy and a.last_seen_time > ago(5, "minute"),
        prefix: "platform",
        where: not is_nil(d.deleted_at) and d.deleted_reason in ^Device.operator_delete_reasons(),
        select: %{
          device_uid: s.device_uid,
          last_seen_at: s.last_seen_at,
          from_agent: not is_nil(a.uid),
          open: not s.acknowledged,
          matched:
            fragment(
              "?::text IS NULL OR (? = 'sweep' AND ? = ?::text)",
              ^group_id,
              s.observer_kind,
              s.observer_ref,
              ^group_id
            )
        }
      )

    from(s in subquery(sightings),
      group_by: s.device_uid,
      select: %{
        device_uid: s.device_uid,
        last_seen_at: max(s.last_seen_at),
        from_agent: fragment("bool_or(?)", s.from_agent),
        open: fragment("bool_or(? AND ?)", s.matched, s.open),
        open_anywhere: fragment("bool_or(?)", s.open),
        matched: fragment("bool_or(?)", s.matched)
      }
    )
  end

  defp total(listed), do: Repo.one(from(d in listed, select: count()))

  defp page_uids(listed, page) do
    Repo.all(
      from(d in listed,
        order_by: [desc: d.from_agent, desc: d.last_seen_at, asc: d.device_uid],
        limit: ^@page_size,
        offset: ^((page - 1) * @page_size),
        select: d.device_uid
      )
    )
  end

  defp entries(_scope, []), do: {:ok, []}

  defp entries(scope, uids) do
    with {:ok, devices} <- devices(scope, uids),
         {:ok, sightings} <- sightings(scope, uids) do
      observers = Observers.resolve(scope, Enum.map(sightings, &{&1.observer_kind, &1.observer_ref}))
      people = people(devices)
      devices = Map.new(devices, &{&1.uid, &1})
      sightings = Enum.group_by(sightings, & &1.device_uid)

      {:ok,
       for uid <- uids, device = devices[uid], reports = sightings[uid] do
         build_entry(device, reports, observers, people)
       end}
    end
  end

  defp devices(scope, uids) do
    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true}, scope: scope)
    |> Ash.Query.filter(uid in ^uids and not is_nil(deleted_at))
    |> Ash.read(scope: scope, page: [limit: length(uids)])
    |> Page.unwrap()
  end

  defp sightings(scope, uids) do
    DeletedDeviceSighting
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.filter(device_uid in ^uids)
    |> Ash.Query.sort(acknowledged: :asc, last_seen_at: :desc, id: :asc)
    |> Ash.read(scope: scope)
    |> Page.unwrap()
  end

  @doc false
  def build_entry(device, sightings, observers, people) do
    %{
      uid: device.uid,
      name: device.name,
      hostname: device.hostname,
      address: device.ip,
      mac: device.mac,
      deleted_at: device.deleted_at,
      deleted_by: Map.get(people, device.deleted_by, device.deleted_by),
      last_seen_at: sightings |> Enum.map(& &1.last_seen_at) |> Enum.max(DateTime),
      sightings: Enum.map(sightings, &build_sighting(&1, device, observers)),
      reports: reports_digest(sightings)
    }
  end

  defp build_sighting(sighting, device, observers) do
    %{
      id: sighting.id,
      kind: sighting.observer_kind,
      observer: Map.fetch!(observers, {sighting.observer_kind, sighting.observer_ref}),
      address: sighting.address,
      hostname: sighting.hostname,
      mac: sighting.mac,
      other_hostname?: other_hostname?(sighting.hostname, device),
      other_mac?: other_mac?(sighting.mac, device.mac),
      first_seen_at: sighting.first_seen_at,
      last_seen_at: sighting.last_seen_at,
      seen_count: sighting.seen_count,
      acknowledged?: sighting.acknowledged,
      acknowledged_at: sighting.acknowledged_at,
      acknowledged_by: sighting.acknowledged_by
    }
  end

  defp other_hostname?(reported, _device) when reported in [nil, ""], do: false

  defp other_hostname?(reported, device) do
    own = if device.hostname in [nil, ""], do: device.name, else: device.hostname
    not is_binary(own) or String.downcase(reported) != String.downcase(own)
  end

  defp other_mac?(reported, _own) when reported in [nil, ""], do: false
  defp other_mac?(reported, own), do: Mac.normalize_mac_list(reported) -- Mac.normalize_mac_list(own) != []

  # A bulk delete stores the user's id and a single delete the email. Someone who may see the
  # deletion may see who made it, so the id is named without the caller's own access to users.
  defp people(devices) do
    ids = for %{deleted_by: by} <- devices, {:ok, id} <- [Ecto.UUID.cast(by)], uniq: true, do: id
    actor = SystemActor.system(:deleted_devices_view)

    if ids == [] do
      %{}
    else
      User
      |> Ash.Query.for_read(:read, %{}, actor: actor)
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select([:id, :email])
      |> Ash.read(actor: actor)
      |> Page.unwrap()
      |> case do
        {:ok, users} -> Map.new(users, &{&1.id, to_string(&1.email)})
        {:error, _reason} -> %{}
      end
    end
  end
end
