defmodule ServiceRadarWebNG.Devices.BulkDeviceImporter.Groups do
  @moduledoc """
  The CSV import's `device_groups` column: one or more device group paths per
  row, separated by `;` or `|`, each path using `/` between levels
  (`Region West / Site 12; Entrance cameras`).

  After a row's device is created or updated, it is added to every named group
  through `Device :assign_to_group`, so the import needs `devices.groups.assign`
  for rows that use the column. Groups are only ever added, never removed: an
  import that omits a group leaves existing memberships alone. A path that names
  no existing group, a path more than one group answers to (names differing
  only in case), or a refused assignment, is reported against the row and no
  group is assigned for it; the device itself is still imported.
  """

  alias ServiceRadarWebNG.DeviceGroups
  alias ServiceRadarWebNG.RBAC

  require Logger

  def paths(row) do
    case row[:device_groups] || row["device_groups"] do
      paths when is_list(paths) -> paths
      cell -> DeviceGroups.parse_paths(cell)
    end
  end

  def index(scope, rows) do
    cond do
      not Enum.any?(rows, &(paths(&1) != [])) ->
        %{}

      not RBAC.can?(scope, "devices.groups.assign") ->
        {:error, "not authorized to assign device groups"}

      true ->
        case DeviceGroups.list_tree(scope) do
          {:ok, nodes} -> DeviceGroups.ids_by_path(nodes)
          {:error, _} -> {:error, "device groups could not be loaded"}
        end
    end
  end

  def process(scope, pairs, index, label) do
    {batches, errors} =
      Enum.reduce(pairs, {%{}, []}, fn {row, device}, acc ->
        collect(row.device_groups, device, index, label.(row), acc)
      end)

    Enum.reverse(
      errors,
      Enum.flat_map(batches, fn {ids, entries} ->
        assign(scope, ids, entries)
      end)
    )
  end

  defp collect([], _, _, _, acc), do: acc

  defp collect(_, _, {:error, message}, label, {batches, errors}), do: {batches, ["#{label}: #{message}" | errors]}

  defp collect(paths, device, index, label, {batches, errors}) do
    case resolve(paths, index) do
      {_, [], []} when is_nil(device) ->
        {batches, errors}

      {ids, [], []} ->
        entry = {device.uid, label}
        key = ids |> Enum.uniq() |> Enum.sort()
        {Map.update(batches, key, [entry], &[entry | &1]), errors}

      {_, missing, ambiguous} ->
        {batches, ["#{label}: #{unresolved_message(missing, ambiguous)}" | errors]}
    end
  end

  defp resolve(paths, ids_by_path) do
    Enum.reduce(paths, {[], [], []}, fn path, {ids, missing, ambiguous} ->
      case Map.fetch(ids_by_path, DeviceGroups.path_key(path)) do
        {:ok, :ambiguous} -> {ids, missing, ambiguous ++ [path]}
        {:ok, id} -> {[id | ids], missing, ambiguous}
        :error -> {ids, missing ++ [path], ambiguous}
      end
    end)
  end

  defp unresolved_message(missing, ambiguous) do
    [
      if(missing != [], do: "no such group: #{Enum.join(missing, ", ")}"),
      if(ambiguous != [], do: "more than one group matches: #{Enum.join(ambiguous, ", ")}")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("; ")
  end

  defp assign(scope, ids, entries) do
    {uids, labels} = Enum.unzip(entries)

    case DeviceGroups.assign(scope, Enum.uniq(uids), ids, []) do
      {:ok, _} ->
        []

      {:error, reason} ->
        Logger.warning("CSV import could not assign device groups to #{length(uids)} device(s): #{inspect(reason)}")

        message = failure_message(reason)
        Enum.map(labels, &"#{&1}: #{message}")
    end
  end

  defp failure_message(:permission_revoked), do: "not authorized to assign device groups"
  defp failure_message(%Ash.Error.Forbidden{}), do: "not authorized to assign device groups"
  defp failure_message(_reason), do: "device groups could not be assigned"
end
