defmodule ServiceRadarWebNGWeb.Api.FieldSurveyStreamControllerTest do
  # Not async: the listener's processes share this test's database connection.
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import ServiceRadarWebNG.AshTestHelpers, only: [admin_user_fixture: 0]

  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Test.HTTPWire
  alias ServiceRadarWebNG.Test.ObjectStoreBroker

  @moduletag :web_ng_shared_fixture_db

  describe "FieldSurvey stream auth" do
    test "accepts ws_token on stream routes", %{conn: conn} do
      user = admin_user_fixture()
      {:ok, token, _claims} = Guardian.create_access_token(user)

      conn =
        get(
          conn,
          "/v1/field-survey/#{Ecto.UUID.generate()}/rf-observations?" <>
            URI.encode_query(%{"ws_token" => token})
        )

      assert json_response(conn, 426)["error"] == "websocket_required"
    end

    test "does not accept ws_token on non-stream FieldSurvey routes", %{conn: conn} do
      user = admin_user_fixture()
      {:ok, token, _claims} = Guardian.create_access_token(user)

      conn = get(conn, "/v1/field-survey/auth-check?" <> URI.encode_query(%{"ws_token" => token}))

      assert json_response(conn, 401)["error"] == "unauthorized"
    end

    test "rejects stream routes without auth", %{conn: conn} do
      conn = get(conn, "/v1/field-survey/#{Ecto.UUID.generate()}/rf-observations")

      assert json_response(conn, 401)["error"] == "unauthorized"
    end
  end

  # RFC 9112, section 9.6: a server that does not read a body to its end sends
  # `connection: close` and closes the connection after the response.
  test "a room artifact that is refused or not read closes the HTTP/1.1 connection" do
    put_store_config(max_upload_bytes: 16)

    {:ok, token, _claims} = Guardian.create_access_token(admin_user_fixture())
    port = HTTPWire.listen!(ServiceRadarWebNGWeb.Endpoint)
    path = "/v1/field-survey/#{Ecto.UUID.generate()}/room-artifacts"

    cases = [
      {[{"authorization", "Bearer " <> token}], 413, "artifact_too_large"},
      {[], 401, "unauthorized"}
    ]

    for {credentials, status, error} <- cases do
      socket = HTTPWire.open_http1(port)
      headers = [{"content-type", "application/octet-stream"} | credentials]
      {got, headers, body} = HTTPWire.http1(socket, "POST", path, headers, String.duplicate("a", 17))

      assert {got, Jason.decode!(body)["error"]} == {status, error}
      assert List.keyfind(headers, "connection", 0) == {"connection", "close"}
      assert HTTPWire.await_close(socket) == :closed
    end

    Enum.reduce(cases ++ cases, HTTPWire.open_http2(port), fn {credentials, status, error}, conn ->
      headers = [{"content-type", "application/octet-stream"} | credentials]
      {conn, {got, headers, body}} = HTTPWire.http2(conn, "POST", path, headers, String.duplicate("a", 17))

      assert {got, Jason.decode!(body)["error"]} == {status, error}
      assert List.keyfind(headers, "connection", 0) == nil
      conn
    end)
  end

  test "a stored room artifact leaves the HTTP/1.1 connection open for the next request" do
    bucket = "fieldsurvey_test_#{System.unique_integer([:positive])}"
    put_store_config(max_upload_bytes: 16, jetstream_bucket: bucket)
    ObjectStoreBroker.start!()

    {:ok, token, _claims} = Guardian.create_access_token(admin_user_fixture())
    socket = HTTPWire.open_http1(HTTPWire.listen!(ServiceRadarWebNGWeb.Endpoint))
    path = "/v1/field-survey/#{Ecto.UUID.generate()}/room-artifacts"
    request = [{"content-type", "application/octet-stream"}, {"authorization", "Bearer " <> token}]

    for attempt <- ["first", "second"] do
      {status, headers, body} = HTTPWire.http1(socket, "POST", path, request, String.duplicate("a", 16))

      assert {status, Jason.decode!(body)["byte_size"]} == {200, 16}, attempt
      assert List.keyfind(headers, "connection", 0) == nil, attempt
    end
  end

  defp put_store_config(config) do
    previous = Application.fetch_env(:serviceradar_web_ng, :field_survey_artifact_store)
    Application.put_env(:serviceradar_web_ng, :field_survey_artifact_store, config)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:serviceradar_web_ng, :field_survey_artifact_store, value)
        :error -> Application.delete_env(:serviceradar_web_ng, :field_survey_artifact_store)
      end
    end)
  end
end
