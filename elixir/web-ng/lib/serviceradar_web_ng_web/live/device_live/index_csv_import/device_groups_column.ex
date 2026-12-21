defmodule ServiceRadarWebNGWeb.DeviceLive.IndexCsvImport.DeviceGroupsColumn do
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

  @doc "Stores the parsed paths on the row when the cell names any."
  def put_paths(row, cell) do
    case DeviceGroups.parse_paths(cell) do
      [] -> row
      paths -> Map.put(row, :device_groups, paths)
    end
  end

  @doc "Path index for the import, loaded only when some row uses the column."
  def index(scope, rows) do
    if Enum.any?(rows, &Map.has_key?(&1, :device_groups)) do
      case DeviceGroups.list_tree(scope) do
        {:ok, nodes} -> {:ok, DeviceGroups.ids_by_path(nodes)}
        {:error, reason} -> {:error, reason}
      end
    else
      {:ok, %{}}
    end
  end

  @doc """
  Applies the row's groups once its device is persisted (`device` is nil when
  the row itself failed) and adds any failure to `group_errors`. A group
  failure is kept apart from the row's own result: the device was still
  imported.
  """
  def after_row(nil, _scope, _row, _index, _label, group_errors), do: group_errors

  def after_row(device, scope, %{device_groups: paths} = row, index, label, group_errors) do
    case assign(scope, device, paths, index) do
      :ok -> group_errors
      {:error, message} -> ["#{label.(row)}: #{message}" | group_errors]
    end
  end

  def after_row(_device, _scope, _row, _index, _label, group_errors), do: group_errors

  defp assign(_scope, _device, _paths, {:error, _reason}), do: {:error, "device groups could not be loaded"}

  defp assign(scope, %{uid: uid}, paths, {:ok, ids_by_path}) when is_binary(uid) do
    case resolve(paths, ids_by_path) do
      {ids, [], []} -> apply_assignment(scope, uid, ids)
      {_ids, missing, ambiguous} -> {:error, unresolved_message(missing, ambiguous)}
    end
  end

  defp assign(_scope, _device, _paths, _index), do: {:error, "imported device has no uid"}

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

  defp apply_assignment(scope, uid, ids) do
    case DeviceGroups.assign(scope, [uid], Enum.uniq(ids), []) do
      {:ok, _result} -> :ok
      {:error, :permission_revoked} -> {:error, "not authorized to assign device groups"}
      {:error, %Ash.Error.Forbidden{}} -> {:error, "not authorized to assign device groups"}
      {:error, %{__exception__: true} = error} -> {:error, Exception.message(error)}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end
end
