defmodule ServiceRadarWebNGWeb.DeviceLive.IndexCsvImport.DeviceGroupsColumn do
  @moduledoc """
  The CSV import's `device_groups` column: one or more device group paths per
  row, separated by `;` or `|`, each path using `/` between levels
  (`Region West / Site 12; Entrance cameras`).

  After a row's device is created or updated, it is added to every named group
  through `Device :assign_to_group`, so the import needs `devices.groups.assign`
  for rows that use the column. Groups are only ever added, never removed: an
  import that omits a group leaves existing memberships alone. A path that names
  no existing group, or a refused assignment, is reported against the row; the
  device itself is still imported.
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
  Applies the row's groups once its device is persisted and folds any failure
  into the import's error list.
  """
  def after_row({totals, nil}, _scope, _row, _index, _label), do: totals

  def after_row({totals, device}, scope, %{device_groups: paths} = row, index, label) do
    case assign(scope, device, paths, index) do
      :ok -> totals
      {:error, message} -> add_error(totals, "#{label.(row)}: device groups: #{message}")
    end
  end

  def after_row({totals, _device}, _scope, _row, _index, _label), do: totals

  defp assign(_scope, _device, _paths, {:error, _reason}), do: {:error, "device groups could not be loaded"}

  defp assign(scope, %{uid: uid}, paths, {:ok, ids_by_path}) when is_binary(uid) do
    {ids, missing} = resolve(paths, ids_by_path)

    if missing == [] do
      apply_assignment(scope, uid, ids)
    else
      {:error, "no such group: #{Enum.join(missing, ", ")}"}
    end
  end

  defp assign(_scope, _device, _paths, _index), do: {:error, "imported device has no uid"}

  defp resolve(paths, ids_by_path) do
    Enum.reduce(paths, {[], []}, fn path, {ids, missing} ->
      case Map.fetch(ids_by_path, String.downcase(path)) do
        {:ok, id} -> {[id | ids], missing}
        :error -> {ids, missing ++ [path]}
      end
    end)
  end

  defp apply_assignment(scope, uid, ids) do
    case DeviceGroups.assign(scope, [uid], Enum.uniq(ids), []) do
      {:ok, _result} -> :ok
      {:error, %Ash.Error.Forbidden{}} -> {:error, "not authorized to assign device groups"}
      {:error, %{__exception__: true} = error} -> {:error, Exception.message(error)}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp add_error({created, updated, errors}, message), do: {created, updated, [message | errors]}
end
