defmodule ServiceRadarWebNGWeb.Api.StreamMetadataWebhookController do
  @moduledoc """
  Generic public webhook ingress for external camera stream-metadata integrations
  (such as point-of-sale and access-control webhooks).

  `web-ng` performs no provider-specific signature parsing or event mapping: it
  buffers the exact raw request bytes via `ServiceRadarWebNGWeb.Api.RawBodyReader`,
  extracts an explicit allowlist of authentication/webhook headers, and forwards
  the delivery over NATS RPC (`vantage.rpc.stream_metadata_webhook.v1`) to the
  configured stream-metadata backend.

  Fail-closed: when Vantage RPC is disabled or unreachable, requests return
  `503 Service Unavailable`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Vantage.Client, as: VantageClient
  alias ServiceRadarWebNGWeb.Api.RawBodyReader

  require Logger

  @integration_id_re ~r/\A[a-zA-Z0-9_-]{1,128}\z/

  @forwarded_headers MapSet.new([
                       "authorization",
                       "content-type",
                       "x-shopify-api-version",
                       "x-shopify-hmac-sha256",
                       "x-shopify-shop-domain",
                       "x-shopify-topic",
                       "x-shopify-webhook-id",
                       "x-webhook-signature",
                       "x-webhook-timestamp"
                     ])

  @spec create(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def create(conn, %{"integration_id" => integration_id}) when is_binary(integration_id) do
    cond do
      not Regex.match?(@integration_id_re, integration_id) ->
        conn
        |> put_status(:bad_request)
        |> json(%{"error" => "invalid_integration_id"})

      not VantageClient.enabled?() ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{"error" => "stream_metadata_unavailable"})

      true ->
        forward_webhook(conn, integration_id)
    end
  end

  def create(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{"error" => "invalid_integration_id"})
  end

  defp forward_webhook(conn, integration_id) do
    raw_body = RawBodyReader.raw_body(conn)

    if raw_body == "" do
      Logger.warning(
        "stream metadata webhook raw body missing integration_id=#{integration_id} path=#{conn.request_path}"
      )

      conn
      |> put_status(:bad_request)
      |> json(%{"error" => "empty_body"})
    else
      headers = extract_forwarded_headers(conn.req_headers)

      case VantageClient.stream_metadata_webhook(%{
             integration_id: integration_id,
             raw_body: raw_body,
             headers: headers
           }) do
        {:ok, %{http_status: status, body: body}} ->
          conn
          |> put_status(status)
          |> json(body)

        {:error, reason} ->
          Logger.warning("stream metadata webhook RPC failed integration_id=#{integration_id} reason=#{inspect(reason)}")

          conn
          |> put_status(:service_unavailable)
          |> json(%{"error" => "stream_metadata_unavailable"})
      end
    end
  end

  defp extract_forwarded_headers(req_headers) when is_list(req_headers) do
    Enum.reduce(req_headers, %{}, fn {key, value}, acc ->
      downcased = key |> to_string() |> String.downcase()

      if MapSet.member?(@forwarded_headers, downcased) and is_binary(value) do
        Map.put_new(acc, downcased, value)
      else
        acc
      end
    end)
  end
end
