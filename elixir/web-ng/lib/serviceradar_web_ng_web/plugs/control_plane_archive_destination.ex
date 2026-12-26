defmodule ServiceRadarWebNGWeb.Plugs.ControlPlaneArchiveDestination do
  @moduledoc """
  Private media-administration transport that makes a delivered archive
  destination the active one, and reports which one is active.
  """
  @behaviour Plug

  import Plug.Conn

  alias ServiceRadar.Camera.ArchiveDestinationActivation
  alias ServiceRadarWebNGWeb.ControlPlaneJSON
  alias ServiceRadarWebNGWeb.RefusedRequestBody

  @body_limit 1_024
  @refusals [
    :archive_destination_operator_managed,
    :archive_destination_reference_mismatch,
    :archive_credentials_missing,
    :storage_plan_missing
  ]

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case {conn.method, Enum.map(conn.path_info, &URI.decode/1)} do
      {"PUT", ["v1", "media", "archive-destination"]} -> activate(conn)
      {"GET", ["v1", "media", "archive-destination"]} -> respond_result(conn, ArchiveDestinationActivation.status())
      {_method, ["v1", "media", "archive-destination" | _rest]} -> respond(conn, 404, %{status: "not_found"})
      _other -> conn
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] ->
      conn |> RefusedRequestBody.close_connection() |> unavailable()
  end

  defp activate(conn) do
    case ControlPlaneJSON.read(conn, @body_limit) do
      {:ok, document, conn} ->
        case binding_id(document) do
          {:ok, id} -> respond_result(conn, ArchiveDestinationActivation.activate(id))
          :error -> respond(conn, 400, %{status: "invalid_archive_activation"})
        end

      {:error, status, reason, conn} ->
        respond(conn, status, %{status: reason})
    end
  end

  defp binding_id(%{"schema_version" => 1, "binding_id" => id} = document)
       when map_size(document) == 2 and is_binary(id) and byte_size(id) == 36, do: Ecto.UUID.cast(id)

  defp binding_id(_document), do: :error

  defp respond_result(conn, {:ok, projection}), do: respond(conn, 200, projection)

  defp respond_result(conn, {:error, :archive_destination_not_found}),
    do: respond(conn, 404, %{status: "archive_destination_not_found"})

  defp respond_result(conn, {:error, reason}) when reason in @refusals, do: respond(conn, 409, %{status: reason})

  defp respond_result(conn, {:error, _reason}), do: unavailable(conn)

  defp unavailable(conn), do: respond(conn, 503, %{status: "storage_unavailable"})

  defp respond(conn, status, body) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end
end
