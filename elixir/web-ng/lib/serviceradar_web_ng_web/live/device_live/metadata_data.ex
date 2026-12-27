defmodule ServiceRadarWebNGWeb.DeviceLive.MetadataData do
  @moduledoc false

  use ServiceRadarWebNGWeb, :verified_routes

  alias ServiceRadar.Integrations.IntegrationSource
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents
  alias ServiceRadarWebNGWeb.Helpers.WebAddress

  # The page builds these link targets from this deployment's own configuration.
  # Values that arrived in the device's metadata are never used for them.
  @server_built_keys ["armis_device_url", "sync_service_path"]

  # A browser resolves these as steps in the path, also when they are
  # percent-encoded, so they cannot name a device in a link.
  @dot_segments [".", ".."]

  def row_metadata(row) when is_map(row) do
    case Map.get(row, "metadata") || Map.get(row, :metadata) do
      map when is_map(map) -> map
      _ -> %{}
    end
  end

  def row_metadata(_row), do: %{}

  @doc """
  The row's metadata without the link targets this module adds to it.
  """
  def device_metadata(row), do: row |> row_metadata() |> Map.drop(@server_built_keys)

  def enrich_integration_metadata(nil, _scope), do: nil

  def enrich_integration_metadata(row, scope) when is_map(row) do
    metadata = device_metadata(row)
    sync_service_id = Map.get(metadata, "sync_service_id")

    Map.put(row, "metadata", put_integration_links(metadata, sync_service_id, scope))
  end

  def value(row, key) when is_map(row) and is_binary(key) do
    row
    |> row_metadata()
    |> Map.get(key)
  end

  def value(_row, _key), do: nil

  # A sync service ID can name something other than an integration, such as the
  # reporting agent. Only an ID that resolves to an integration gets links.
  defp put_integration_links(metadata, sync_service_id, scope)
       when is_binary(sync_service_id) and sync_service_id != "" do
    case IntegrationSource.get_by_id(sync_service_id, scope: scope) do
      {:ok, %IntegrationSource{} = source} ->
        metadata
        |> maybe_put_sync_service_path(source, scope)
        |> maybe_put_armis_device_url(source)

      _ ->
        metadata
    end
  rescue
    _ -> metadata
  end

  defp put_integration_links(metadata, _sync_service_id, _scope), do: metadata

  defp maybe_put_sync_service_path(metadata, %IntegrationSource{id: id}, scope) do
    if RBAC.can?(scope, "settings.integrations.manage") do
      Map.put(metadata, "sync_service_path", ~p"/settings/networks/integrations/#{id}")
    else
      metadata
    end
  end

  defp maybe_put_armis_device_url(metadata, %IntegrationSource{source_type: :armis, endpoint: endpoint}) do
    armis_id =
      first_metadata_value(metadata, ["armis_device_id", "source_device_id", "integration_id"])

    if VisibilityComponents.metadata_lookup(metadata, "integration_type") == "armis" and present?(armis_id) do
      Map.put(metadata, "armis_device_url", armis_device_url(endpoint, armis_id))
    else
      metadata
    end
  end

  defp maybe_put_armis_device_url(metadata, _source), do: metadata

  # Everyone who can open the device gets this link, so it carries only the
  # scheme, host, port and path of the endpoint, never its credentials.
  defp armis_device_url(endpoint, armis_id) when is_binary(endpoint) do
    endpoint = String.trim(endpoint)
    armis_id = to_string(armis_id)

    if WebAddress.web_address?(endpoint) and armis_id not in @dot_segments do
      uri = URI.new!(endpoint)
      segment = URI.encode(armis_id, &URI.char_unreserved?/1)
      prefix = String.trim_trailing(uri.path || "", "/")

      URI.to_string(%{
        uri
        | userinfo: nil,
          path: prefix <> "/inventory/devices/#{segment}/",
          query: nil,
          fragment: nil
      })
    end
  end

  defp armis_device_url(_endpoint, _armis_id), do: nil

  defp first_metadata_value(metadata, keys) when is_map(metadata) and is_list(keys) do
    Enum.find_value(keys, fn key ->
      case Map.get(metadata, key) do
        value when value in [nil, ""] -> nil
        value -> value
      end
    end)
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(value), do: not is_nil(value)
end
