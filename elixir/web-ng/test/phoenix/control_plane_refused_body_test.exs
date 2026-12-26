defmodule ServiceRadarWebNGWeb.ControlPlaneRefusedBodyTest do
  @moduledoc """
  The control-plane listener, seen from the proxy in front of it.

  RFC 9112, section 9.6: a server that will not reuse an HTTP/1.1 connection
  sends `connection: close` and closes it after the response. A body that was
  not read to its end leaves the framing of the next request unknown, so such a
  response must close the connection. RFC 9113, section 8.2.2, forbids the
  header in HTTP/2, where every request has its own stream.
  """

  use ExUnit.Case, async: false

  alias ServiceRadarWebNG.Test.HTTPWire
  alias ServiceRadarWebNGWeb.ControlPlaneRuntimeRouter

  @moduletag :db_free

  @token "test-control-plane-runtime-token-with-more-than-32-bytes"
  @media_worker_token "synthetic-media-worker-purpose-token-with-more-than-32-bytes"
  @deployment_ref "ce032564-a123-4bc5-89ab-000000000001"
  @destination "/v1/settings-backup/destination"
  @export "/v1/settings-backup/export"
  @restore_token "/v1/settings-backup/restore-token"
  @read_grants "/v1/media/workers/read-grants"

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

    Application.put_env(:serviceradar_web_ng, :control_plane_runtime,
      token: @token,
      port: 4001,
      media_worker: [token: @media_worker_token, deployment_ref: @deployment_ref, generation: "1"]
    )

    Application.put_env(:serviceradar_web_ng, :settings_backup_destination_module, EmptyStore)
    Application.put_env(:serviceradar_web_ng, :control_plane_media_worker_grants_issuer, UnavailableGrantIssuer)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:serviceradar_web_ng, key, value)
        {key, :error} -> Application.delete_env(:serviceradar_web_ng, key)
      end)
    end)

    %{port: HTTPWire.listen!(ControlPlaneRuntimeRouter)}
  end

  test "a document that is not read to its end closes the HTTP/1.1 connection", %{port: port} do
    for {name, method, path, headers, body, status} <- [
          {"over the destination limit", "PUT", @destination, account(), String.duplicate("a", 65_537), 413},
          {"not JSON", "PUT", @destination, account("text/plain"), "{}", 415},
          {"over the export limit", "POST", @export, account(), String.duplicate("a", 16_385), 413},
          {"rejected credentials", "POST", @export, [{"content-type", "application/json"}], "{}", 401}
        ] do
      socket = HTTPWire.open_http1(port)
      {got, headers, _body} = HTTPWire.http1(socket, method, path, headers, body)

      assert got == status, name
      assert List.keyfind(headers, "connection", 0) == {"connection", "close"}, name
      assert HTTPWire.await_close(socket) == :closed, name
    end
  end

  test "a storage failure after the document was read closes the HTTP/1.1 connection", %{port: port} do
    Application.put_env(:serviceradar_web_ng, :settings_backup_destination_module, UnavailableStore)

    for {path, headers} <- [{@export, account()}, {@read_grants, media_worker()}] do
      socket = HTTPWire.open_http1(port)
      {status, headers, _body} = HTTPWire.http1(socket, "POST", path, headers, "{}")

      assert status == 503, path
      assert List.keyfind(headers, "connection", 0) == {"connection", "close"}, path
      assert HTTPWire.await_close(socket) == :closed, path
    end
  end

  test "an answer from the conn of a complete read leaves the HTTP/1.1 connection open", %{port: port} do
    socket = HTTPWire.open_http1(port)

    for {path, body, status} <- [
          {@export, "{}", 409},
          {@export, ~s({"reason":"invalid"}), 400},
          {@restore_token, ~s({"ttl_seconds":1}), 400},
          {@export, "{}", 409}
        ] do
      {got, headers, _body} = HTTPWire.http1(socket, "POST", path, account(), body)

      assert got == status, path
      assert List.keyfind(headers, "connection", 0) == nil, path
    end
  end

  test "an HTTP/2 connection stays open after every refusal", %{port: port} do
    conn = HTTPWire.open_http2(port)

    requests = [
      {"PUT", @destination, account("text/plain"), "{}", 415},
      {"POST", @export, account(), String.duplicate("a", 16_385), 413},
      {"POST", @export, [{"content-type", "application/json"}], "{}", 401},
      {"POST", @read_grants, media_worker(), "{}", 503},
      {"POST", @export, account(), "{}", 409}
    ]

    Enum.reduce(requests, conn, fn {method, path, headers, body, status}, conn ->
      {conn, {got, headers, _body}} = HTTPWire.http2(conn, method, path, headers, body)

      assert got == status, path
      assert List.keyfind(headers, "connection", 0) == nil, path
      conn
    end)
  end

  defp account(content_type \\ "application/json") do
    [
      {"x-serviceradar-control-plane-authorization", "Bearer " <> @token},
      {"content-type", content_type}
    ]
  end

  defp media_worker do
    [
      {"x-serviceradar-control-plane-authorization", "Bearer " <> @media_worker_token},
      {"x-serviceradar-deployment-ref", @deployment_ref},
      {"x-serviceradar-media-worker-generation", "1"},
      {"content-type", "application/json"}
    ]
  end
end
