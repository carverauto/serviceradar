defmodule ServiceRadarWebNG.Devices.DeletedStillSeen.Decisions do
  @moduledoc """
  What an operator decides about a deleted device that something still finds: restore it, keep it
  deleted, or add a separate device at the address it was seen at. The "Deleted, still seen" page
  and the API both call these, and each checks the caller's permission itself.

  Keep deleted and Add as new device take the reports the operator was looking at
  (`DeletedStillSeen.reports_digest/1`, which covers every sighting). When the sightings have
  changed since, nothing is written and `:changed` is returned, so a new hostname
  or MAC is never acknowledged unread. The sightings are locked while they are compared.
  """

  alias Ash.Error.Invalid
  alias Ash.Error.Query.InvalidArgument
  alias Ash.Error.Query.NotFound
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.Inventory.DeletedDeviceSighting
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadarWebNG.Devices.DeletedStillSeen
  alias ServiceRadarWebNG.Devices.Restore
  alias ServiceRadarWebNG.RBAC

  require Ash.Query

  @type reports :: String.t()
  @type reason ::
          :forbidden | :not_deleted | :already_kept | :changed | :unknown_address | :address_in_use | term()

  @doc "Whether the caller may restore a device or keep it deleted. A device group grant is not enough."
  @spec can_manage?(map()) :: boolean()
  def can_manage?(scope), do: RBAC.can?(scope, "devices.update")

  @doc "Whether the caller may add a device."
  @spec can_add?(map()) :: boolean()
  def can_add?(scope), do: RBAC.can?(scope, "devices.create")

  @doc "The device, while it is still an operator deletion."
  @spec fetch_deleted(map(), String.t()) :: {:ok, Device.t()} | {:error, reason()}
  def fetch_deleted(scope, uid) do
    case Device.get_by_uid(uid, true, scope: scope) do
      {:ok, %Device{deleted_at: %DateTime{}} = device} ->
        if device.deleted_reason in Device.operator_delete_reasons(), do: {:ok, device}, else: {:error, :not_deleted}

      {:ok, _live_or_missing} ->
        {:error, :not_deleted}

      {:error, reason} = error ->
        if not_found?(reason), do: {:error, :not_deleted}, else: error
    end
  end

  defp not_found?(%NotFound{}), do: true
  defp not_found?(%Invalid{errors: errors}), do: Enum.any?(errors, &match?(%NotFound{}, &1))
  defp not_found?(_reason), do: false

  @doc "Restores the device, while it is still an operator deletion. The restore deletes its sightings."
  @spec restore(map(), String.t()) :: :ok | {:error, reason()}
  def restore(scope, uid) do
    if can_manage?(scope) do
      with {:ok, _device} <- fetch_deleted(scope, uid), do: Restore.restore(scope, uid)
    else
      {:error, :forbidden}
    end
  end

  @doc "Acknowledges the device's current sightings."
  @spec keep_deleted(map(), String.t(), reports()) :: :ok | {:error, reason()}
  def keep_deleted(scope, uid, seen) do
    if can_manage?(scope) do
      transact([DeletedDeviceSighting], fn ->
        with {:ok, _device} <- fetch_deleted(scope, uid),
             {:ok, sightings} <- lock_sightings(scope, uid),
             :ok <- something_open(sightings),
             :ok <- unchanged(sightings, seen) do
          acknowledge(sightings, scope: scope)
        end
      end)
    else
      {:error, :forbidden}
    end
  end

  @doc """
  Creates a separate device at `address`, one of the addresses the deleted device was seen at, and
  acknowledges the deleted device's current sightings.

  The device gets a random uid. It is not the uid derived from the address, which the deleted
  device may hold, and `ManualDeviceCreator` is not used because it restores a tombstone found at
  the address. It is created in the deleted device's partition: a sweep resolves an address within
  a partition, and a live device there is used before any tombstone.
  """
  @spec add_as_new(map(), String.t(), String.t(), reports()) :: {:ok, Device.t()} | {:error, reason()}
  def add_as_new(scope, uid, address, seen) do
    if can_add?(scope) do
      transact([Device, DeletedDeviceSighting], fn ->
        with {:ok, deleted} <- fetch_deleted(scope, uid),
             {:ok, sightings} <- lock_sightings(scope, uid),
             :ok <- unchanged(sightings, seen),
             {:ok, reports} <- reports_at(sightings, address),
             {:ok, canonical} <- canonical_address(address),
             :ok <- address_free(canonical, deleted.partition),
             {:ok, attrs} <- new_device(deleted, canonical, reports),
             {:ok, device} <- create(attrs, scope),
             :ok <- acknowledge(sightings, actor: on_behalf_of(scope)) do
          device
        end
      end)
    else
      {:error, :forbidden}
    end
  end

  defp transact(resources, fun) do
    resources
    |> NotificationQueue.transact(fn ->
      case fun.() do
        {:error, reason} when is_atom(reason) ->
          {:error, InvalidArgument.exception(field: :decision, value: reason, message: "decision refused")}

        result ->
          result
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, %InvalidArgument{field: :decision, value: reason}} -> {:error, reason}
      {:error, %Invalid{errors: [%InvalidArgument{field: :decision, value: reason}]}} -> {:error, reason}
      other -> other
    end
  end

  # FOR UPDATE holds back a new report until the decision is written.
  defp lock_sightings(scope, uid) do
    DeletedDeviceSighting
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.filter(device_uid == ^uid)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.lock(:for_update)
    |> Ash.read(scope: scope)
    |> Page.unwrap()
  end

  defp something_open(sightings) do
    if Enum.all?(sightings, & &1.acknowledged), do: {:error, :already_kept}, else: :ok
  end

  defp unchanged(sightings, seen) do
    if DeletedStillSeen.reports_digest(sightings) == seen, do: :ok, else: {:error, :changed}
  end

  defp reports_at(sightings, address) do
    case Enum.filter(sightings, &(&1.address == address and is_binary(address))) do
      [] -> {:error, :unknown_address}
      reports -> {:ok, Enum.sort_by(reports, & &1.last_seen_at, {:desc, DateTime})}
    end
  end

  defp canonical_address(address) do
    case DeviceLookup.canonical_ip(address) do
      nil -> {:error, :unknown_address}
      canonical -> {:ok, canonical}
    end
  end

  defp address_free(address, partition) do
    actor = SystemActor.system(:add_as_new_device)

    with {:ok, exact} when exact == %{} <- DeviceLookup.batch_live_holders([address], partition, actor),
         {:ok, equivalent} when equivalent == %{} <-
           DeviceLookup.batch_unambiguous_holders([address], partition, actor) do
      :ok
    else
      {:ok, _holders} -> {:error, :address_in_use}
      {:error, _reason} = error -> error
    end
  end

  defp new_device(deleted, address, reports) do
    hostname = Enum.find_value(reports, &present(&1.hostname))

    with {:ok, own_macs} <- own_macs(deleted) do
      mac = reports |> Enum.flat_map(&Mac.normalize_mac_list(&1.mac)) |> Enum.find(&(&1 not in own_macs))

      attrs = %{
        uid: "sr:" <> Ash.UUIDv7.generate(),
        ip: address,
        partition: deleted.partition,
        name: hostname || address,
        type_id: 0,
        is_managed: true,
        is_active: true,
        discovery_sources: ["manual"]
      }

      {:ok, attrs |> put_present(:hostname, hostname) |> put_present(:mac, mac)}
    end
  end

  # A MAC that belongs to the deleted device stays with it. The purge clears the device's own MAC
  # and keeps its identifiers.
  defp own_macs(%Device{uid: uid, mac: mac}) do
    actor = SystemActor.system(:add_as_new_device)

    DeviceIdentifier
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(device_id == ^uid and identifier_type == :mac)
    |> Ash.read(actor: actor)
    |> Page.unwrap()
    |> case do
      {:ok, identifiers} ->
        {:ok, Enum.flat_map([mac | Enum.map(identifiers, & &1.identifier_value)], &Mac.normalize_mac_list/1)}

      {:error, _reason} = error ->
        error
    end
  end

  defp create(attrs, scope) do
    Device
    |> Ash.Changeset.for_create(:create, attrs, scope: scope)
    |> Ash.create(scope: scope)
    |> case do
      {:error, %Invalid{errors: errors} = error} ->
        if Enum.any?(errors, &address_taken?/1), do: {:error, :address_in_use}, else: {:error, error}

      result ->
        result
    end
  end

  defp address_taken?(error), do: Map.get(error, :field) == :ip or :ip in List.wrap(Map.get(error, :fields))

  defp acknowledge(sightings, opts) do
    ids = for %{acknowledged: false, id: id} <- sightings, do: id
    opts = Keyword.merge(opts, return_errors?: true, return_records?: false)

    DeletedDeviceSighting
    |> Ash.Query.for_read(:read, %{}, Keyword.take(opts, [:scope, :actor]))
    |> Ash.Query.filter(id in ^ids)
    |> Ash.bulk_update(:acknowledge, %{}, opts)
    |> case do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{errors: [error | _]} -> {:error, error}
      %Ash.BulkResult{} -> {:error, :acknowledge_failed}
    end
  end

  # Adding a device needs devices.create, and acknowledging needs devices.update. The
  # acknowledgement here is part of the add, so it runs as the system and records the user.
  defp on_behalf_of(%{user: user}) do
    label = to_string(Map.get(user, :email) || Map.get(user, :id))
    %{SystemActor.system(:add_as_new_device) | id: label}
  end

  defp put_present(attrs, _key, nil), do: attrs
  defp put_present(attrs, key, value), do: Map.put(attrs, key, value)

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil
end
