defmodule ServiceRadar.Inventory.DeletedDeviceSightings do
  @moduledoc """
  Records that an ingest path found a device which an operator deleted
  (change `keep-operator-deletions`, D3).

  Callers may pass any device: only one deleted with `Device.operator_delete_reasons/0` gets a
  row. A sighting may carry `observed_at`, the time its source says it saw the device; without
  one, or with one later than the database clock, it is seen now. A report observed before the
  deletion records nothing, and a report older than the stored one counts but does not replace
  its address, hostname or MAC. A failure is logged and never reaches the caller. The write runs after an enclosing
  `ServiceRadar.Ash.NotificationQueue` commits, and in a savepoint inside any other
  transaction, so a failed statement does not abort the ingest.
  """

  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Repo

  require Logger

  @type observer_kind :: :sweep | :mapper | :sync | :camera | :agent
  @type sighting :: %{
          required(:device_uid) => String.t() | nil,
          required(:observer_ref) => String.t() | nil,
          optional(:address) => String.t() | nil,
          optional(:hostname) => String.t() | nil,
          optional(:mac) => String.t() | [String.t()] | nil,
          optional(:observed_at) => DateTime.t() | NaiveDateTime.t() | String.t() | nil
        }

  # FOR SHARE holds the tombstones, so a restore either commits first, and gets no row, or
  # waits and deletes this one. The names an observer did not report keep their last value.
  @record_sql """
  WITH clock AS (SELECT timezone('utc', clock_timestamp()) AS now),
  reported AS (
    SELECT r.device_uid, r.observer_ref, r.address, r.hostname, r.mac,
           LEAST(COALESCE(r.observed_at, clock.now), clock.now) AS seen_at
    FROM unnest($1::text[], $2::text[], $3::text[], $4::text[], $5::text[], $8::timestamp[])
      AS r(device_uid, observer_ref, address, hostname, mac, observed_at)
    CROSS JOIN clock
  ),
  held AS MATERIALIZED (
    SELECT uid, deleted_at FROM platform.ocsf_devices
    WHERE uid = ANY($1::text[]) AND deleted_at IS NOT NULL AND deleted_reason = ANY($7::text[])
    ORDER BY uid
    FOR SHARE
  )
  INSERT INTO platform.deleted_device_sightings AS s
    (device_uid, observer_kind, observer_ref, address, hostname, mac,
     first_seen_at, last_seen_at, seen_count)
  SELECT r.device_uid, $6::text, r.observer_ref, r.address, r.hostname, r.mac,
         r.seen_at, r.seen_at, 1
  FROM reported r
  JOIN held ON held.uid = r.device_uid
  WHERE r.seen_at >= date_trunc('second', held.deleted_at)
  ORDER BY r.device_uid, r.observer_ref
  ON CONFLICT (device_uid, observer_kind, observer_ref) DO UPDATE SET
    address = CASE WHEN EXCLUDED.last_seen_at >= s.last_seen_at
                   THEN COALESCE(EXCLUDED.address, s.address) ELSE s.address END,
    hostname = CASE WHEN EXCLUDED.last_seen_at >= s.last_seen_at
                    THEN COALESCE(EXCLUDED.hostname, s.hostname) ELSE s.hostname END,
    mac = CASE WHEN EXCLUDED.last_seen_at >= s.last_seen_at
               THEN COALESCE(EXCLUDED.mac, s.mac) ELSE s.mac END,
    first_seen_at = LEAST(s.first_seen_at, EXCLUDED.first_seen_at),
    last_seen_at = GREATEST(s.last_seen_at, EXCLUDED.last_seen_at),
    seen_count = s.seen_count + 1
  """

  @doc """
  Records one sighting per device and observer in `sightings`. A device named twice for one
  observer counts once per call, its reports merged in the order they were observed.
  """
  @spec record(observer_kind(), [sighting()]) :: :ok
  def record(kind, sightings) when is_atom(kind) and is_list(sightings) do
    case rows(sightings) do
      [] -> :ok
      rows -> NotificationQueue.after_commit(fn -> write(kind, rows) end)
    end
  rescue
    error -> log_failure(kind, error)
  end

  defp rows(sightings) do
    sightings
    |> Enum.map(fn sighting ->
      address = text(sighting[:address])
      hostname = text(sighting[:hostname])

      %{
        device_uid: text(sighting[:device_uid]),
        observer_ref: text(sighting[:observer_ref]),
        address: address,
        hostname: if(hostname != address, do: hostname),
        mac: mac(sighting[:mac]),
        observed_at: observed_at(sighting[:observed_at])
      }
    end)
    |> Enum.filter(&(&1.device_uid && &1.observer_ref))
    |> Enum.group_by(&{&1.device_uid, &1.observer_ref})
    |> Enum.map(fn {_key, reports} ->
      reports |> Enum.sort_by(&observed_order/1) |> Enum.reduce(&latest_evidence/2)
    end)
  end

  # One row per observer: what it reported last, field by field, in observation order. A report
  # without a time is seen now, after every report that has one.
  defp latest_evidence(report, row) do
    row
    |> Map.merge(report, fn _key, old, new -> new || old end)
    |> Map.put(:observed_at, report.observed_at)
  end

  defp observed_order(%{observed_at: nil}), do: {1, 0}
  defp observed_order(%{observed_at: at}), do: {0, NaiveDateTime.to_gregorian_seconds(at)}

  defp observed_at(%DateTime{} = at),
    do: at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive()

  defp observed_at(%NaiveDateTime{} = at), do: at

  defp observed_at(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, parsed, _offset} -> observed_at(parsed)
      _ -> nil
    end
  end

  defp observed_at(_at), do: nil

  defp write(kind, rows) do
    column = fn key -> Enum.map(rows, &Map.fetch!(&1, key)) end

    params = [
      column.(:device_uid),
      column.(:observer_ref),
      column.(:address),
      column.(:hostname),
      column.(:mac),
      Atom.to_string(kind),
      Device.operator_delete_reasons(),
      column.(:observed_at)
    ]

    opts = if Repo.in_transaction?(), do: [mode: :savepoint], else: []

    case Repo.query(@record_sql, params, opts) do
      {:ok, _result} -> :ok
      {:error, error} -> log_failure(kind, error)
    end
  rescue
    error -> log_failure(kind, error)
  end

  defp log_failure(kind, error) do
    Logger.warning(
      "Could not record #{kind} sightings of deleted devices: #{Exception.message(error)}"
    )

    :ok
  end

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text(_value), do: nil

  # A device can report many interface MACs. The lowest one names it, a hardware address before
  # a locally administered one, so that containers coming and going do not change it.
  defp mac(value) do
    value
    |> List.wrap()
    |> Enum.flat_map(&Mac.normalize_mac_list/1)
    |> Enum.min_by(&{Mac.locally_administered_mac?(&1), &1}, fn -> nil end)
  end
end
