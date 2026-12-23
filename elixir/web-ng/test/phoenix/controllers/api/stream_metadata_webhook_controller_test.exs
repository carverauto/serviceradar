defmodule ServiceRadarWebNGWeb.Api.StreamMetadataWebhookControllerTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias ServiceRadarWebNGWeb.Api.RawBodyReader
  alias ServiceRadarWebNGWeb.Api.StreamMetadataWebhookController
  alias ServiceRadarWebNGWeb.Plugs.SafeParsers

  @moduletag :db_free

  setup do
    prev_enabled = Application.get_env(:serviceradar_web_ng, :vantage_rpc_enabled)
    prev_request_fn = Application.get_env(:serviceradar_web_ng, :vantage_rpc_request_fn)

    on_exit(fn ->
      restore_env(:vantage_rpc_enabled, prev_enabled)
      restore_env(:vantage_rpc_request_fn, prev_request_fn)
    end)

    :ok
  end

  test "forwards exact raw body bytes and allowlisted headers to Vantage webhook RPC" do
    test_pid = self()
    Application.put_env(:serviceradar_web_ng, :vantage_rpc_enabled, true)

    Application.put_env(:serviceradar_web_ng, :vantage_rpc_request_fn, fn subject, json_body, _opts ->
      send(test_pid, {:webhook_rpc, subject, Jason.decode!(json_body)})

      {:ok,
       %{
         body:
           Jason.encode!(%{
             "ok" => true,
             "http_status" => 202,
             "body" => %{"status" => "accepted", "pending" => true}
           })
       }}
    end)

    raw_body = ~s({ "id" : 9001, "total_price" : "24.50" })

    conn =
      :post
      |> conn("/api/cameras/metadata/webhooks/shopify-main", raw_body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-shopify-hmac-sha256", "signed-hmac")
      |> put_req_header("x-shopify-topic", "orders/paid")
      |> put_req_header("cookie", "session=should-not-be-forwarded")
      |> SafeParsers.call(parser_opts())
      |> StreamMetadataWebhookController.create(%{"integration_id" => "shopify-main"})

    assert conn.status == 202
    assert Jason.decode!(conn.resp_body) == %{"status" => "accepted", "pending" => true}

    assert_received {:webhook_rpc, "vantage.rpc.stream_metadata_webhook.v1", payload}
    assert payload["integration_id"] == "shopify-main"
    assert payload["raw_body"] == raw_body
    assert payload["headers"]["x-shopify-hmac-sha256"] == "signed-hmac"
    assert payload["headers"]["x-shopify-topic"] == "orders/paid"
    refute Map.has_key?(payload["headers"], "cookie")
  end

  test "fails closed with 503 when Vantage RPC is disabled or times out" do
    raw_body = ~s({"id":1})

    Application.put_env(:serviceradar_web_ng, :vantage_rpc_enabled, false)

    conn =
      :post
      |> conn("/api/cameras/metadata/webhooks/shopify-main", raw_body)
      |> put_req_header("content-type", "application/json")
      |> SafeParsers.call(parser_opts())
      |> StreamMetadataWebhookController.create(%{"integration_id" => "shopify-main"})

    assert conn.status == 503
    assert Jason.decode!(conn.resp_body) == %{"error" => "stream_metadata_unavailable"}

    Application.put_env(:serviceradar_web_ng, :vantage_rpc_enabled, true)

    Application.put_env(:serviceradar_web_ng, :vantage_rpc_request_fn, fn _, _, _ ->
      {:error, :timeout}
    end)

    conn =
      :post
      |> conn("/api/cameras/metadata/webhooks/shopify-main", raw_body)
      |> put_req_header("content-type", "application/json")
      |> SafeParsers.call(parser_opts())
      |> StreamMetadataWebhookController.create(%{"integration_id" => "shopify-main"})

    assert conn.status == 503
  end

  test "rejects invalid integration ids and oversized webhook bodies across encoded paths" do
    Application.put_env(:serviceradar_web_ng, :vantage_rpc_enabled, true)

    conn =
      :post
      |> conn("/api/cameras/metadata/webhooks/bad:id", ~s({"ok":true}))
      |> put_req_header("content-type", "application/json")
      |> SafeParsers.call(parser_opts())
      |> StreamMetadataWebhookController.create(%{"integration_id" => "bad:id"})

    assert conn.status == 400
    assert Jason.decode!(conn.resp_body) == %{"error" => "invalid_integration_id"}

    oversized = Jason.encode!(%{"padding" => String.duplicate("x", 262_145)})

    for path <- [
          "/api/cameras/metadata/webhooks/shopify-main",
          "/%61pi/cameras/metadata/%77ebhooks/shopify-main"
        ] do
      parsed =
        :post
        |> conn(path, oversized)
        |> put_req_header("content-type", "application/json")
        |> SafeParsers.call(parser_opts())

      assert parsed.halted
      assert parsed.status == 400
      assert Jason.decode!(parsed.resp_body) == %{"error" => "malformed_request"}
    end
  end

  defp parser_opts do
    SafeParsers.init(
      parsers: [:urlencoded, :multipart, :json],
      pass: ["*/*"],
      json_decoder: Jason,
      body_reader: {RawBodyReader, :read_body, []},
      length: 67_108_864
    )
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)
end
