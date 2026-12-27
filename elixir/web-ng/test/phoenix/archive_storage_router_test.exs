defmodule ServiceRadarWebNGWeb.ArchiveStorageRouterTest do
  use ExUnit.Case, async: false

  alias ServiceRadarWebNG.ArchiveStorageHTTP
  alias ServiceRadarWebNG.ArchiveStorageListener
  alias ServiceRadarWebNG.Test.HTTPWire

  @moduletag :db_free
  @moduletag :tmp_dir

  @account_token "synthetic-account-purpose-token-for-storage-test"
  @media_token "synthetic-media-purpose-token-for-storage-test"
  @path "/v1/init-uploads/prepare"

  setup %{tmp_dir: directory} do
    previous = Application.get_env(:serviceradar_web_ng, :control_plane_runtime)
    installation = ArchiveStorageHTTP.installation(directory)

    Application.put_env(:serviceradar_web_ng, :control_plane_runtime,
      token: @account_token,
      media: [
        token: @media_token,
        deployment_ref: installation.document["deployment_ref"],
        generation: "1"
      ]
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:serviceradar_web_ng, :control_plane_runtime, previous),
        else: Application.delete_env(:serviceradar_web_ng, :control_plane_runtime)
    end)

    %{installation: installation}
  end

  test "the actual HTTPS listener requires a trusted certificate, exact pin and separate bearer before decoding",
       %{installation: installation} do
    server = ArchiveStorageHTTP.start!(installation)
    without_certificate = Keyword.drop(server.client, [:cert, :key])

    assert {:error, _} =
             ArchiveStorageHTTP.request(server, @path, "not-json", client: without_certificate)

    for token <- [@account_token, @media_token, "wrong-token"],
        path <- [@path, "/v1/manifest-uploads/prepare"] do
      assert {:ok, %{status: 401, body: %{"status" => "unauthorized"}}} =
               ArchiveStorageHTTP.request(server, path, "not-json", headers: [{"authorization", "Bearer " <> token}])
    end

    for headers <- [
          [],
          [{"x-serviceradar-control-plane-authorization", "Bearer " <> server.token}],
          [
            {"authorization", "Bearer " <> server.token},
            {"authorization", "Bearer " <> server.token}
          ]
        ],
        path <- [@path, "/v1/manifest-uploads/prepare"] do
      assert {:ok, %{status: 401, body: %{"status" => "unauthorized"}}} =
               ArchiveStorageHTTP.request(server, path, "not-json", headers: headers)
    end

    assert {:ok, %{status: 400, body: %{"status" => "invalid_request"}}} =
             ArchiveStorageHTTP.request(server, @path, "not-json")

    # A chain-valid client still fails when its leaf is not the installed pin.
    changed = Map.put(installation.document, "client_cert_sha256", String.duplicate("0", 64))
    File.write!(installation.opts[:config_file], Jason.encode!(changed))
    wrong_pin = ArchiveStorageHTTP.start!(installation)

    assert {:ok, %{status: 401, body: %{"status" => "unauthorized"}}} =
             ArchiveStorageHTTP.request(wrong_pin, @path, "not-json")

    # Changing the installation file cannot mutate a running listener identity.
    assert {:ok, %{status: 400}} = ArchiveStorageHTTP.request(server, @path, "not-json")
  end

  test "storage wire rejects ambiguous, oversized and caller-selected identities before core", %{
    installation: installation
  } do
    server = ArchiveStorageHTTP.start!(installation)

    lease = %{
      "id" => "d371cf4a-a123-4bc5-89ab-000000000001",
      "upload_token" => "d371cf4a-a123-4bc5-89ab-000000000002",
      "upload_epoch" => "1",
      "descriptor_sha256" => String.duplicate("a", 64)
    }

    document = %{"schema_version" => 1, "lease" => lease}
    bytes = Jason.encode!(document)
    duplicate_version = String.replace(bytes, ~s("schema_version":1), ~s("schema_version":1,"schema_version":1))
    duplicate_lease_id = String.replace(bytes, ~s("id":"#{lease["id"]}"), ~s("id":"#{lease["id"]}","id":"#{lease["id"]}"))

    for {path, body} <- [
          {@path, duplicate_version},
          {@path, duplicate_lease_id},
          {@path, Jason.encode!(Map.put(document, "actor", "caller-selected"))},
          {@path, Jason.encode!(Map.put(document, "schema_version", 1.0))},
          {@path, ~s({"schema_version":1,"lease":[]})},
          {"/v1/init-uploads/grant", ~s({"schema_version":1,"lease":{},"dispatch_id":"invalid"})},
          {"/v1/init-uploads/observe", ~s({"schema_version":1,"lease":{},"outcome":"response"})},
          {"/v1/init-uploads/verify", ~s({"schema_version":1,"verification":{}})},
          {"/v1/manifest-authorities/challenge", "not-json"},
          {"/v1/manifest-uploads/prepare", duplicate_version},
          {"/v1/manifest-uploads/prepare", duplicate_lease_id},
          {"/v1/manifest-uploads/prepare", Jason.encode!(Map.put(document, "actor", "caller-selected"))},
          {"/v%31/%6danifest-uploads/prepare", ~s({"schema_version":1,"lease":[]})},
          {"/v1/manifest-uploads/grant", ~s({"schema_version":1,"lease":{},"dispatch_id":"invalid"})},
          {"/v1/manifest-uploads/observe", ~s({"schema_version":1,"lease":{},"outcome":"response"})},
          {"/v1/manifest-uploads/verify", ~s({"schema_version":1,"verification":{}})}
        ] do
      assert {:ok, %{status: 400, body: %{"status" => "invalid_request"}}} =
               ArchiveStorageHTTP.request(server, path, body)
    end

    for path <- [@path, "/v1/manifest-uploads/prepare"] do
      assert {:ok, %{status: 413, body: %{"status" => "request_too_large"}}} =
               ArchiveStorageHTTP.request(server, path, String.duplicate(" ", 16_385) <> "{}")
    end

    assert {:ok, %{status: 404, body: %{"status" => "not_found"}}} =
             ArchiveStorageHTTP.request(server, "/v1/media/installation", "{}")
  end

  test "installation rejects shared-purpose credentials and ambiguous identity before starting a socket",
       %{installation: installation} do
    for token <- [
          @account_token,
          @media_token,
          "short",
          installation.token <> "\n",
          installation.token <> "\t",
          " " <> installation.token,
          String.duplicate("a", 512) <> "\n",
          String.duplicate("b", 32) <> "\n"
        ] do
      File.write!(installation.opts[:token_file], token)

      assert_raise ArgumentError, "invalid archive storage listener installation", fn ->
        ArchiveStorageListener.child_spec(installation.opts)
      end
    end

    File.write!(
      installation.opts[:token_file],
      String.replace(installation.token, "-", " ", global: false)
    )

    assert %{id: ArchiveStorageListener} = ArchiveStorageListener.child_spec(installation.opts)
    File.write!(installation.opts[:token_file], installation.token)

    for {key, value} <- [
          {"generation", "01"},
          {"generation", "2"},
          {"credential_generation", "0"},
          {"deployment_ref", String.upcase(installation.document["deployment_ref"])},
          {"client_cert_sha256", "invalid"},
          {"provider_access_key", "forbidden"}
        ] do
      File.write!(
        installation.opts[:config_file],
        Jason.encode!(Map.put(installation.document, key, value))
      )

      assert_raise ArgumentError, "invalid archive storage listener installation", fn ->
        ArchiveStorageListener.child_spec(installation.opts)
      end
    end
  end

  # RFC 9112, section 9.6: a server that does not read a body to its end sends
  # `connection: close` and closes the connection after the response. RFC 9113,
  # section 8.2.2, forbids that header in HTTP/2.
  test "a document refused or left unread closes an HTTP/1.1 connection", %{installation: installation} do
    server = ArchiveStorageHTTP.start!(installation)
    json = {"content-type", "application/json"}
    signed_in = [{"authorization", "Bearer " <> server.token}, json]

    refused = [
      {"unauthenticated", [json], "{}", {401, "unauthorized"}},
      {"over the document limit", signed_in, String.duplicate("a", 16_385), {413, "request_too_large"}}
    ]

    for {name, headers, body, expected} <- refused do
      socket = HTTPWire.open_https1(server.port, server.client)
      {status, response_headers, response} = HTTPWire.http1(socket, "POST", @path, headers, body)

      assert {status, Jason.decode!(response)["status"]} == expected, name
      assert List.keyfind(response_headers, "connection", 0) == {"connection", "close"}, name
      assert HTTPWire.await_close(socket) == :closed, name
    end

    socket = HTTPWire.open_https1(server.port, server.client)

    for attempt <- ["first", "second"] do
      {status, response_headers, response} = HTTPWire.http1(socket, "POST", @path, signed_in, "not-json")
      assert {status, Jason.decode!(response)["status"]} == {400, "invalid_request"}, attempt
      assert List.keyfind(response_headers, "connection", 0) == nil, attempt
    end

    read = {"read to its end", signed_in, "not-json", {400, "invalid_request"}}

    Enum.reduce(refused ++ [read], HTTPWire.open_https2(server.port, server.client), fn {name, headers, body, expected},
                                                                                        conn ->
      {conn, {status, response_headers, response}} = HTTPWire.http2(conn, "POST", @path, headers, body)
      assert {status, Jason.decode!(response)["status"]} == expected, name
      assert List.keyfind(response_headers, "connection", 0) == nil, name
      conn
    end)
  end
end
