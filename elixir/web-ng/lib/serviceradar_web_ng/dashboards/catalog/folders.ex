defmodule ServiceRadarWebNG.Dashboards.Catalog.Folders do
  @moduledoc """
  Write side of the dashboard catalog: create, edit, move, reorder and delete
  folders, file dashboards into folders, and manage folder grants.

  Every write runs with the viewer's scope; the `Folder`, `FolderAccessGrant`,
  `AuthoredDashboard` and `DashboardInstance` policies decide whether it is
  allowed (moving into a folder needs edit access on the destination).
  """

  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Dashboards.DashboardInstance
  alias ServiceRadar.Dashboards.Folder
  alias ServiceRadar.Dashboards.FolderAccessGrant
  alias ServiceRadar.Dashboards.FolderTree
  alias ServiceRadar.Dashboards.FolderVariables
  alias ServiceRadar.Repo

  require Ash.Query

  @doc "Creates a folder under `parent_id` (nil: the root), positioned last."
  @spec create(term(), String.t() | nil, map()) :: {:ok, Folder.t()} | {:error, term()}
  def create(scope, parent_id, attrs) do
    attrs =
      attrs
      |> folder_attrs()
      |> Map.put(:parent_id, parent_id)
      |> Map.put_new_lazy(:position, fn -> FolderTree.next_position(parent_id) end)

    Folder
    |> Ash.Changeset.for_create(:create, attrs, scope: scope)
    |> Ash.create(scope: scope)
  end

  @doc "Renames a folder or changes its visibility or variables."
  @spec update(term(), Folder.t(), map()) :: {:ok, Folder.t()} | {:error, term()}
  def update(scope, %Folder{} = folder, attrs) do
    folder
    |> Ash.Changeset.for_update(:update, attrs |> folder_attrs() |> Map.drop([:slug, :position]), scope: scope)
    |> Ash.update(scope: scope)
  end

  @doc "Deletes an empty folder."
  @spec delete(term(), Folder.t()) :: :ok | {:error, term()}
  def delete(scope, %Folder{} = folder) do
    case folder |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope) |> Ash.destroy(scope: scope) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Files a folder, authored dashboard or package instance into `target_id`
  (nil: the root). Identity, routes and links are unchanged.
  """
  @spec move(term(), :folder | :authored | :package, String.t(), String.t() | nil) ::
          {:ok, struct()} | {:error, term()}
  def move(scope, :folder, id, target_id) do
    with {:ok, folder} <- get(Folder, id, scope) do
      folder
      |> Ash.Changeset.for_update(:move, %{parent_id: target_id}, scope: scope)
      |> Ash.update(scope: scope)
    end
  end

  def move(scope, :authored, id, target_id) do
    with {:ok, dashboard} <- get(AuthoredDashboard, id, scope) do
      dashboard
      |> Ash.Changeset.for_update(:update, %{folder_id: target_id}, scope: scope)
      |> Ash.update(scope: scope)
    end
  end

  def move(scope, :package, id, target_id) do
    with {:ok, instance} <- get(DashboardInstance, id, scope) do
      instance
      |> Ash.Changeset.for_update(:update, %{folder_id: target_id}, scope: scope)
      |> Ash.update(scope: scope)
    end
  end

  def move(_scope, _kind, _id, _target_id), do: {:error, :invalid_attributes}

  @doc """
  Moves a folder one place up or down among its siblings by swapping positions
  with its neighbour, in one transaction.
  """
  @spec reorder(term(), String.t(), :up | :down) :: :ok | {:error, term()}
  def reorder(scope, folder_id, direction) when direction in [:up, :down] do
    with {:ok, folder} <- get(Folder, folder_id, scope) do
      siblings = siblings(scope, folder.parent_id)
      index = Enum.find_index(siblings, &(&1.id == folder.id))
      neighbour_index = if direction == :up, do: index - 1, else: index + 1

      if neighbour_index < 0 or neighbour_index >= length(siblings) do
        :ok
      else
        siblings
        |> List.replace_at(index, Enum.at(siblings, neighbour_index))
        |> List.replace_at(neighbour_index, folder)
        |> renumber(scope)
      end
    end
  end

  def reorder(_scope, _folder_id, _direction), do: {:error, :invalid_attributes}

  @doc """
  Grants on a folder (the folder's own; inherited grants are not repeated).
  Grants the viewer may not read are left out; a failed read is an error.
  """
  @spec list_grants(term(), String.t()) :: {:ok, [FolderAccessGrant.t()]} | {:error, term()}
  def list_grants(scope, folder_id) do
    FolderAccessGrant
    |> Ash.Query.for_read(:for_folder, %{folder_id: folder_id})
    |> Ash.Query.load([:subject_user, :subject_group])
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, grants} -> {:ok, grants}
      {:error, %Ash.Error.Forbidden{}} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Records a user or group grant. See `ServiceRadar.Dashboards.Checks.FolderGrant` for inheritance."
  @spec grant(term(), String.t(), :user | :group, String.t(), :view | :edit) ::
          {:ok, FolderAccessGrant.t()} | {:error, term()}
  def grant(scope, folder_id, subject_type, subject_id, access)
      when subject_type in [:user, :group] and access in [:view, :edit] do
    {action, subject_key} =
      if subject_type == :user, do: {:create, :subject_user_id}, else: {:create_group, :subject_group_id}

    attrs = %{
      :folder_id => folder_id,
      subject_key => subject_id,
      :access => access,
      :granted_by_id => actor_id(scope)
    }

    FolderAccessGrant
    |> Ash.Changeset.for_create(action, attrs, scope: scope)
    |> Ash.create(scope: scope)
  end

  def grant(_scope, _folder_id, _subject_type, _subject_id, _access), do: {:error, :invalid_attributes}

  @doc "Revokes a folder grant; access it gave ends on the holder's next request."
  @spec revoke(term(), String.t()) :: :ok | {:error, term()}
  def revoke(scope, grant_id) do
    with {:ok, grant} <- get(FolderAccessGrant, grant_id, scope) do
      case grant |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope) |> Ash.destroy(scope: scope) do
        :ok -> :ok
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Parses folder variables typed as `name=value` lines. Blank lines are ignored;
  an invalid name is an error naming the line. A value written as a JSON string
  (`name="  two\\nlines "`) is decoded, so `format_variables/1` can render any
  value and have it read back unchanged.
  """
  @spec parse_variables(String.t()) :: {:ok, map()} | {:error, String.t()}
  def parse_variables(text) when is_binary(text) do
    text
    |> String.split(~r/\r?\n/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, %{}}, fn line, {:ok, acc} ->
      case String.split(line, "=", parts: 2) do
        [name, value] ->
          name = String.trim(name)

          if FolderVariables.valid_name?(name),
            do: {:cont, {:ok, Map.put(acc, name, parse_value(String.trim(value)))}},
            else: {:halt, {:error, "invalid variable name in #{inspect(line)}"}}

        _ ->
          {:halt, {:error, "expected name=value, got #{inspect(line)}"}}
      end
    end)
  end

  def parse_variables(_text), do: {:ok, %{}}

  @doc "Renders folder variables back to `name=value` lines `parse_variables/1` reads back."
  @spec format_variables(map()) :: String.t()
  def format_variables(variables) do
    variables
    |> FolderVariables.normalize()
    |> Enum.sort()
    |> Enum.map_join("\n", fn {name, value} -> "#{name}=#{format_value(value)}" end)
  end

  defp parse_value("\"" <> _ = value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_binary(decoded) -> decoded
      _ -> value
    end
  end

  defp parse_value(value), do: value

  defp format_value(value) do
    if value != String.trim(value) or String.starts_with?(value, "\"") or String.contains?(value, ["\n", "\r"]),
      do: Jason.encode!(value),
      else: value
  end

  defp siblings(scope, parent_id) do
    Folder
    |> Ash.Query.for_read(:read)
    |> then(fn query ->
      if parent_id,
        do: Ash.Query.filter(query, parent_id == ^parent_id),
        else: Ash.Query.filter(query, is_nil(parent_id))
    end)
    |> Ash.Query.sort(position: :asc, name: :asc, id: :asc)
    |> Ash.read!(scope: scope)
  end

  defp renumber(ordered, scope) do
    fn ->
      ordered
      |> Enum.with_index()
      |> Enum.each(fn {folder, position} ->
        if folder.position != position do
          case folder
               |> Ash.Changeset.for_update(:reposition, %{position: position}, scope: scope)
               |> Ash.update(scope: scope) do
            {:ok, _} -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end
        end
      end)
    end
    |> Repo.transaction()
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp folder_attrs(attrs) do
    attrs
    |> Enum.flat_map(fn {key, value} -> folder_attr(to_string(key), value) end)
    |> Map.new()
  end

  defp folder_attr("name", value) when is_binary(value), do: [{:name, String.trim(value)}]
  defp folder_attr("slug", value) when is_binary(value) and value != "", do: [{:slug, String.trim(value)}]
  defp folder_attr("position", value) when is_integer(value), do: [{:position, value}]
  defp folder_attr("variables", value) when is_map(value), do: [{:variables, FolderVariables.normalize(value)}]

  defp folder_attr("visibility", value) when value in ~w(private shared public),
    do: [{:visibility, String.to_existing_atom(value)}]

  defp folder_attr("visibility", value) when value in [:private, :shared, :public], do: [{:visibility, value}]
  defp folder_attr(_key, _value), do: []

  defp get(resource, id, scope) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         {:ok, record} when not is_nil(record) <-
           resource |> Ash.Query.filter(id == ^uuid) |> Ash.read_one(scope: scope) do
      {:ok, record}
    else
      _ -> {:error, :not_found}
    end
  end

  defp actor_id(%{user: %{id: id}}), do: id
  defp actor_id(_scope), do: nil
end
