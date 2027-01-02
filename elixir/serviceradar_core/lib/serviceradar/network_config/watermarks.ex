defmodule ServiceRadar.NetworkConfig.Watermarks do
  @moduledoc """
  Projects latest per-device, per-kind NCM `external_revision_id` watermarks
  from `platform.network_config_captures` for producer schedule target delivery.

  The latest capture row for each `(device_uid, config_kind)` wins even when
  its `external_revision_id` is `nil` or blank, so a newer direct capture
  suppresses any older external watermark.
  """

  import Ecto.Query

  alias ServiceRadar.NetworkConfig.Capture
  alias ServiceRadar.Repo

  @watermark_field "metadata.external_revision_ids"
  @watermark_kinds [:running, :startup]

  @doc """
  Returns `%{device_uid => %{"running" => %{"external_revision_id" => rev_id, "secrets_masked" => bool}}}`
  for the latest capture of each `(device_uid, config_kind)` in a single batched
  query. Devices with no non-empty watermarks are omitted.
  """
  @spec latest_external_revision_ids([String.t()]) :: %{
          String.t() => %{String.t() => map()}
        }
  def latest_external_revision_ids(device_uids) when is_list(device_uids) do
    uids = normalize_uids(device_uids)

    if uids == [] do
      %{}
    else
      Capture
      |> where([c], c.device_uid in ^uids and c.config_kind in ^@watermark_kinds)
      |> distinct([c], [c.device_uid, c.config_kind])
      |> order_by([c],
        asc: c.device_uid,
        asc: c.config_kind,
        desc: c.captured_at,
        desc: c.inserted_at,
        desc: c.id
      )
      |> select([c], {c.device_uid, c.config_kind, c.external_revision_id, c.secrets_masked})
      |> Repo.all()
      |> reduce_watermarks()
    end
  end

  def latest_external_revision_ids(_device_uids), do: %{}

  @doc """
  When `"metadata.external_revision_ids"` is requested in `fields`, loads
  authoritative NCM capture watermarks for the delivered `items`' UIDs and
  replaces any stale or missing value inside each item's `"fields"` map.
  Omits the key when a device has no non-empty watermarks.
  """
  @spec attach_target_item_watermarks([map()], [String.t()], keyword()) :: [map()]
  def attach_target_item_watermarks(items, fields, opts \\ [])

  def attach_target_item_watermarks([], _fields, _opts), do: []

  def attach_target_item_watermarks(items, fields, opts)
      when is_list(items) and is_list(fields) do
    if @watermark_field in fields do
      uids =
        items
        |> Enum.map(&item_uid/1)
        |> normalize_uids()

      loader = Keyword.get(opts, :ncm_watermark_loader, &latest_external_revision_ids/1)
      watermarks = if uids == [], do: %{}, else: loader.(uids) || %{}

      Enum.map(items, &put_item_watermarks(&1, watermarks))
    else
      items
    end
  end

  def attach_target_item_watermarks(items, _fields, _opts), do: items

  defp reduce_watermarks(rows) do
    Enum.reduce(rows, %{}, fn {device_uid, config_kind, external_revision_id, secrets_masked},
                              acc ->
      case normalize_revision_id(external_revision_id) do
        nil ->
          acc

        rev_id ->
          entry = %{
            "external_revision_id" => rev_id,
            "secrets_masked" => secrets_masked == true
          }

          Map.update(acc, device_uid, %{to_string(config_kind) => entry}, fn kinds ->
            Map.put(kinds, to_string(config_kind), entry)
          end)
      end
    end)
  end

  defp put_item_watermarks(item, watermarks) when is_map(item) do
    uid = item_uid(item)
    existing_fields = item |> Map.get("fields") |> normalize_fields()

    updated_fields =
      case uid && Map.get(watermarks, uid) do
        %{} = device_watermarks when map_size(device_watermarks) > 0 ->
          Map.put(existing_fields, @watermark_field, device_watermarks)

        _ ->
          Map.delete(existing_fields, @watermark_field)
      end

    if map_size(updated_fields) == 0 do
      Map.delete(item, "fields")
    else
      Map.put(item, "fields", updated_fields)
    end
  end

  defp put_item_watermarks(item, _watermarks), do: item

  defp normalize_fields(%{} = fields), do: fields
  defp normalize_fields(_other), do: %{}

  defp item_uid(%{"uid" => uid}) when is_binary(uid), do: uid
  defp item_uid(_item), do: nil

  defp normalize_uids(uids) do
    uids
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.uniq()
  end

  defp normalize_revision_id(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_revision_id(_value), do: nil
end
