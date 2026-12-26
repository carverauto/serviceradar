defmodule ServiceRadarWebNGWeb.ControlPlaneRefusedBodyTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias ServiceRadarWebNGWeb.ControlPlaneRuntimeRouter
  alias ServiceRadarWebNGWeb.Plugs.ControlPlaneMediaWorkerGrants

  @moduletag :db_free

  @token "test-control-plane-runtime-token-with-more-than-32-bytes"
  @destination "/v1/settings-backup/destination"
  @export "/v1/settings-backup/export"

  defmodule EmptyStore do
    @moduledoc false
    def get_singleton(actor: _actor), do: {:ok, nil}
  end

  defmodule UnavailableStore do
    @moduledoc false
    def get_singleton(actor: _actor), do: raise(DBConnection.ConnectionError, "unavailable")
  end

  defmodule UnavailableGrantIssuer do
    @moduledoc false
    def issue_read_grant(_installation, _document, _opts), do: raise(DBConnection.ConnectionError, "unavailable")
  end

  setup do
    previous =
      for key <- [
            :control_plane_runtime,
            :settings_backup_destination_module,
            :control_plane_media_worker_grants_issuer
          ] do
        {key, Application.fetch_env(:serviceradar_web_ng, key)}
      end

    Application.put_env(:serviceradar_web_ng, :control_plane_runtime, token: @token, port: 4001)
    Application.put_env(:serviceradar_web_ng, :settings_backup_destination_module, EmptyStore)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:serviceradar_web_ng, key, value)
        {key, :error} -> Application.delete_env(:serviceradar_web_ng, key)
      end)
    end)
  end

  test "a document that is not read to its end ends an HTTP/1.1 connection" do
    for {method, path, content_type, body, status} <- [
          {:put, @destination, "application/json", String.duplicate("a", 65_537), 413},
          {:put, @destination, "text/plain", "{}", 415},
          {:post, @export, "application/json", String.duplicate("a", 16_385), 413}
        ] do
      http_1 = method |> request(path, content_type, body) |> route()
      assert http_1.status == status
      assert get_resp_header(http_1, "connection") == ["close"]

      http_2 = method |> request(path, content_type, body) |> put_http_protocol(:"HTTP/2") |> route()
      assert http_2.status == status
      assert get_resp_header(http_2, "connection") == []
    end
  end

  test "a storage failure after the document was read ends the connection" do
    Application.put_env(:serviceradar_web_ng, :settings_backup_destination_module, UnavailableStore)

    conn = :post |> request(@export, "application/json", "{}") |> route()
    assert conn.status == 503
    assert get_resp_header(conn, "connection") == ["close"]
  end

  test "a storage failure while issuing a read grant ends an HTTP/1.1 connection" do
    Application.put_env(:serviceradar_web_ng, :control_plane_media_worker_grants_issuer, UnavailableGrantIssuer)

    request =
      :post
      |> conn("/v1/media/workers/read-grants", "{}")
      |> put_req_header("content-type", "application/json")
      |> put_private(:control_plane_media_worker_installation, %{})

    http_1 = ControlPlaneMediaWorkerGrants.call(request, [])
    assert http_1.status == 503
    assert get_resp_header(http_1, "connection") == ["close"]

    http_2 = request |> put_http_protocol(:"HTTP/2") |> ControlPlaneMediaWorkerGrants.call([])
    assert http_2.status == 503
    assert get_resp_header(http_2, "connection") == []
  end

  test "a document that was read to its end leaves the connection open" do
    conn = :post |> request(@export, "application/json", "{}") |> route()
    assert conn.status == 409
    assert get_resp_header(conn, "connection") == []
  end

  defp request(method, path, content_type, body) do
    method
    |> conn(path, body)
    |> put_req_header("x-serviceradar-control-plane-authorization", "Bearer " <> @token)
    |> put_req_header("content-type", content_type)
  end

  defp route(conn), do: ControlPlaneRuntimeRouter.call(conn, ControlPlaneRuntimeRouter.init([]))
end
