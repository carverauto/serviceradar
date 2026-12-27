defmodule ServiceRadarWebNGWeb.Api.DeletedDeviceController do
  @moduledoc """
  "Deleted, still seen" over JSON: the devices an operator deleted that something still finds, and
  the decisions about them.

  The reads come from `ServiceRadarWebNG.Devices.DeletedStillSeen` and the decisions from its
  `Decisions` module, the same functions the page calls, and each checks the caller's permission.
  Reading needs `devices.view`; Restore and Keep deleted need fleet-wide `devices.update`; Add as
  new device needs `devices.create`. The caller's authority is read again on every request.

  Keep deleted and Add as new device take `reports`, the digest returned on the entry the caller
  was shown. When something new has been reported since, nothing is written and `changed` is
  returned.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Api.Access
  alias ServiceRadarWebNG.Devices.DeletedStillSeen
  alias ServiceRadarWebNG.Devices.DeletedStillSeen.Decisions
  alias ServiceRadarWebNG.RBAC

  require Logger

  @doc "`GET /api/devices/deleted-seen`: one page of listed devices."
  def index(conn, params) do
    with {:ok, scope} <- authority(conn, "devices.view"),
         {:ok, filter, opts} <- list_params(params),
         {:ok, result} <- DeletedStillSeen.page(scope, filter, opts) do
      json(conn, %{
        "data" => Enum.map(result.entries, &entry_json/1),
        "total" => result.total,
        "page" => result.page,
        "page_size" => result.page_size
      })
    else
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "`GET /api/devices/deleted-seen/summary`: how many devices are listed, and how many kept deleted."
  def summary(conn, _params) do
    with {:ok, scope} <- authority(conn, "devices.view"),
         {:ok, %{open: open, kept: kept}} <- DeletedStillSeen.summary(scope) do
      json(conn, %{"data" => %{"open" => open, "kept" => kept}})
    else
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "`POST /api/devices/:uid/deleted-seen/keep`: acknowledges the device's current sightings."
  def keep(conn, %{"uid" => uid} = params) do
    with {:ok, scope} <- authority(conn, "devices.update"),
         {:ok, uid} <- device_uid(uid),
         {:ok, reports} <- reports(params),
         :ok <- Decisions.keep_deleted(scope, uid, reports) do
      json(conn, %{"data" => %{"uid" => uid}})
    else
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "`POST /api/devices/:uid/deleted-seen/add-as-new`: adds a separate device at a reported address."
  def add_as_new(conn, %{"uid" => uid} = params) do
    with {:ok, scope} <- authority(conn, "devices.create"),
         {:ok, uid} <- device_uid(uid),
         {:ok, reports} <- reports(params),
         {:ok, device} <- Decisions.add_as_new(scope, uid, params["address"], reports) do
      conn
      |> put_status(:created)
      |> json(%{"data" => %{"uid" => device.uid, "address" => device.ip, "deleted_uid" => uid}})
    else
      {:error, reason} -> refuse(conn, reason)
    end
  end

  @doc "`POST /api/devices/:uid/deleted-seen/restore`: restores the device."
  def restore(conn, %{"uid" => uid}) do
    with {:ok, scope} <- authority(conn, "devices.update"),
         {:ok, uid} <- device_uid(uid),
         :ok <- Decisions.restore(scope, uid) do
      json(conn, %{"data" => %{"uid" => uid}})
    else
      {:error, reason} -> refuse(conn, reason)
    end
  end

  defp authority(conn, permission) do
    case RBAC.authorize_current(conn.assigns[:current_scope], [permission]) do
      {:ok, scope} -> {:ok, scope}
      {:error, _reason} -> {:error, :forbidden}
    end
  end

  defp list_params(params) do
    with {:ok, filter} <- sweep_filter(params["sweep_group_id"]),
         {:ok, kept?} <- kept(params["kept"]),
         {:ok, page} <- page(params["page"]) do
      {:ok, filter, kept?: kept?, page: page}
    end
  end

  defp sweep_filter(nil), do: {:ok, %{}}
  defp sweep_filter(""), do: {:ok, %{}}

  defp sweep_filter(group_id) when is_binary(group_id) do
    if String.contains?(group_id, <<0>>), do: invalid("sweep_group_id"), else: {:ok, %{sweep_group_id: group_id}}
  end

  defp sweep_filter(_group_id), do: invalid("sweep_group_id")

  defp kept(nil), do: {:ok, false}
  defp kept("false"), do: {:ok, false}
  defp kept("true"), do: {:ok, true}
  defp kept(_value), do: invalid("kept")

  defp page(nil), do: {:ok, 1}

  defp page(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page > 0 -> {:ok, page}
      _ -> invalid("page")
    end
  end

  defp page(_value), do: invalid("page")

  defp invalid(param), do: {:error, {:invalid_params, param}}

  defp device_uid(uid) do
    case Access.parse_uid(uid) do
      {:ok, uid} -> {:ok, uid}
      {:error, _reason} -> {:error, :not_deleted}
    end
  end

  defp reports(%{"reports" => reports}) when is_binary(reports), do: {:ok, reports}
  defp reports(_params), do: {:error, :invalid_reports}

  defp refuse(conn, {:invalid_params, param}), do: error(conn, :bad_request, "invalid_params", "invalid #{param}")
  defp refuse(conn, :forbidden), do: error(conn, :forbidden, "forbidden", "not authorized")
  defp refuse(conn, %Ash.Error.Forbidden{}), do: refuse(conn, :forbidden)
  defp refuse(conn, :not_deleted), do: error(conn, :not_found, "not_deleted", "no such deleted device")

  defp refuse(conn, :already_kept),
    do: error(conn, :conflict, "already_kept", "the device's sightings are already acknowledged")

  defp refuse(conn, :changed),
    do: error(conn, :conflict, "changed", "something new was reported for the device since these reports")

  defp refuse(conn, :address_in_use),
    do: error(conn, :conflict, "address_in_use", "the inventory already has a device at that address")

  defp refuse(conn, :unknown_address),
    do: error(conn, :unprocessable_entity, "unknown_address", "the device is not seen at that address")

  defp refuse(conn, :invalid_reports),
    do: error(conn, :unprocessable_entity, "invalid_reports", "reports must be the digest from the entry")

  defp refuse(conn, :unavailable),
    do: error(conn, :service_unavailable, "unavailable", "deleted devices could not be read")

  defp refuse(conn, reason) do
    Logger.warning("Deleted device request failed: #{inspect(reason, limit: 5)}")
    error(conn, :internal_server_error, "request_failed", "the request failed")
  end

  defp error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
  end

  defp entry_json(entry) do
    %{
      "uid" => entry.uid,
      "name" => entry.name,
      "hostname" => entry.hostname,
      "address" => entry.address,
      "mac" => entry.mac,
      "deleted_at" => entry.deleted_at,
      "deleted_by" => entry.deleted_by,
      "last_seen_at" => entry.last_seen_at,
      "reports" => entry.reports,
      "sightings" => Enum.map(entry.sightings, &sighting_json/1)
    }
  end

  defp sighting_json(sighting) do
    %{
      "id" => sighting.id,
      "observer_kind" => sighting.kind,
      "observer" => observer_json(sighting.observer),
      "address" => sighting.address,
      "hostname" => sighting.hostname,
      "mac" => sighting.mac,
      "other_hostname" => sighting.other_hostname?,
      "other_mac" => sighting.other_mac?,
      "first_seen_at" => sighting.first_seen_at,
      "last_seen_at" => sighting.last_seen_at,
      "seen_count" => sighting.seen_count,
      "acknowledged" => sighting.acknowledged?,
      "acknowledged_at" => sighting.acknowledged_at,
      "acknowledged_by" => sighting.acknowledged_by
    }
  end

  defp observer_json(%{name: name, target: {kind, id}}), do: %{"name" => name, "target_kind" => kind, "target_id" => id}
  defp observer_json(%{name: name}), do: %{"name" => name, "target_kind" => nil, "target_id" => nil}
end
