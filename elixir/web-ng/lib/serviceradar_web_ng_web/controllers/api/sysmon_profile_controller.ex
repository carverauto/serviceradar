defmodule ServiceRadarWebNGWeb.Api.SysmonProfileController do
  @moduledoc "User-bound Host Health profile management and read-only device counts."
  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.ConfigurationRequest
  alias ServiceRadarWebNG.HostHealth

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @fields ~w(name description sample_interval collect_cpu collect_memory collect_disk
             collect_network collect_processes process_limit disk_paths disk_exclude_paths
             thresholds enabled target_query priority)a
  @response_fields [:id, :inserted_at, :updated_at | @fields]

  def index(conn, _params) do
    with {:ok, profiles} <- HostHealth.list(conn.assigns.current_scope) do
      json(conn, %{data: Enum.map(profiles, &Map.take(&1, @response_fields))})
    end
  end

  def show(conn, %{"id" => id}) do
    with {:ok, profile} <- HostHealth.get(conn.assigns.current_scope, id) do
      render_profile(conn, profile)
    end
  end

  def preview(conn, _params) do
    scope = conn.assigns.current_scope

    with :ok <- HostHealth.authorize(scope),
         {:ok, %{target_query: query}} <- attributes(conn.body_params, [:target_query]),
         {:ok, count} <- HostHealth.preview(scope, query) do
      json(conn, %{data: %{match_count: count}})
    else
      {:error, message} when is_binary(message) -> invalid(conn, message)
      error -> error
    end
  end

  def create(conn, _params) do
    scope = conn.assigns.current_scope

    with :ok <- HostHealth.authorize(scope),
         {:ok, attrs} <- attributes(conn.body_params, @fields),
         {:ok, profile} <-
           ConfigurationRequest.create(
             conn,
             conn.body_params,
             fn -> HostHealth.create(scope, attrs) end,
             &HostHealth.get(scope, &1),
             required: false
           ) do
      conn |> put_status(:created) |> render_profile(profile)
    else
      {:error, message} when is_binary(message) -> invalid(conn, message)
      error -> error
    end
  end

  def update(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    with :ok <- HostHealth.authorize(scope),
         {:ok, attrs} <- attributes(conn.body_params, @fields),
         {:ok, opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         {:ok, profile} <- HostHealth.update(scope, id, attrs, opts) do
      render_profile(conn, profile)
    else
      {:error, message} when is_binary(message) -> invalid(conn, message)
      error -> error
    end
  end

  def delete(conn, %{"id" => id}) do
    with {:ok, opts} <- ConfigurationRequest.mutation_opts(conn, required: false),
         :ok <- HostHealth.delete(conn.assigns.current_scope, id, opts) do
      json(conn, %{data: %{id: id, deleted: true}})
    end
  end

  defp render_profile(conn, profile) do
    conn
    |> ConfigurationRequest.put_etag(profile)
    |> json(%{data: Map.take(profile, @response_fields)})
  end

  # Accept JSON types, not the implicit coercions used by browser forms.
  # Only the supplied body keys participate in a PATCH.
  defp attributes(body, fields) when is_map(body) and map_size(body) > 0 do
    Enum.reduce_while(body, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case Enum.find(fields, &(Atom.to_string(&1) == key)) do
        nil ->
          {:halt, {:error, "Unknown Host Health field"}}

        field ->
          if valid_type?(field, value) do
            {:cont, {:ok, Map.put(acc, field, value)}}
          else
            {:halt, {:error, "Invalid value for #{key}"}}
          end
      end
    end)
  end

  defp attributes(_, _), do: {:error, "Provide a nonempty JSON object"}

  defp valid_type?(key, value) when key in [:description, :target_query], do: is_nil(value) or is_binary(value)
  defp valid_type?(key, value) when key in [:name, :sample_interval], do: is_binary(value) and String.trim(value) != ""
  defp valid_type?(key, value) when key in [:priority, :process_limit], do: is_integer(value)
  defp valid_type?(:thresholds, value), do: is_map(value)

  defp valid_type?(key, value) when key in [:disk_paths, :disk_exclude_paths],
    do: is_list(value) and Enum.all?(value, &(is_binary(&1) and String.trim(&1) != ""))

  defp valid_type?(_, value), do: is_boolean(value)

  defp invalid(conn, message) do
    conn |> put_status(:unprocessable_entity) |> json(%{error: "invalid_request", message: message})
  end
end
