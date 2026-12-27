defmodule ServiceRadarWebNGWeb.Api.InboundWebhookController do
  @moduledoc false
  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.NetworkDiscovery.BmpSessions.Joiner
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadar.Webhooks.Ingress
  alias ServiceRadarWebNG.ClientIP

  @status %{
    accepted: 202,
    duplicate: 200,
    ping: 200,
    filtered: 204,
    invalid: 400,
    unsigned: 401,
    forbidden: 403,
    not_found: 404,
    too_large: 413,
    rate_limited: 429,
    unavailable: 503
  }

  def create(conn, _) do
    result = handle(conn)
    send_resp(conn, Map.fetch!(@status, result), "")
  end

  defp handle(conn) do
    deadline = Ingress.deadline()

    with true <- secure?(conn) || :forbidden,
         {:ok, id} <- Ecto.UUID.cast(conn.path_params["id"]),
         {:ok, endpoint} <- Ingress.lookup(id),
         true <- allowed?(endpoint.cidrs, ClientIP.get(conn)) || :forbidden,
         :ok <- throttle(endpoint),
         [type] <- get_req_header(conn, "content-type"),
         true <- json_content_type?(type),
         [kind] <- get_req_header(conn, "x-github-event"),
         true <- Regex.match?(~r/\A[a-z_]{1,64}\z/, kind),
         [delivery] <- get_req_header(conn, "x-github-delivery"),
         {:ok, uuid} <- Ecto.UUID.cast(delivery),
         ["sha256=" <> _ = signature] <- get_req_header(conn, "x-hub-signature-256"),
         read_ms when read_ms > 0 <- min(Ingress.remaining(deadline), 3000),
         {:ok, body, _} <- read_body(conn, length: endpoint.max_bytes, read_timeout: read_ms),
         true <- byte_size(body) <= endpoint.max_bytes || :too_large do
      Ingress.receive_github(endpoint, uuid, kind, signature, body, deadline)
    else
      {:more, _, _} -> :too_large
      {:error, _} -> :unavailable
      0 -> :unavailable
      result when is_map_key(@status, result) -> result
      _ -> :invalid
    end
  end

  # Plug.Conn.Utils.media_type/1 silently drops malformed parameters.
  defp json_content_type?(type) do
    match?({"application", "json", _}, :cow_http_hd.parse_content_type(type))
  rescue
    _ -> false
  end

  defp throttle(endpoint) do
    case RateLimiter.check_and_record(:webhook_endpoint, endpoint.id, limit: endpoint.rate_limit, window_seconds: 60) do
      :ok -> :ok
      {:error, _} -> :rate_limited
    end
  end

  defp allowed?([], _), do: true
  defp allowed?(cidrs, ip), do: Enum.any?(cidrs, &Joiner.cidr_contains_ip?(&1, ip))

  defp secure?(%{scheme: :https}), do: true

  defp secure?(conn) do
    config = Application.get_env(:serviceradar_web_ng, :client_ip, [])
    proxies = Keyword.get(config, :trusted_proxy_cidrs, [])

    config[:trust_x_forwarded_for] == true and proxies != [] and
      get_req_header(conn, "x-forwarded-proto") == ["https"] and
      allowed?(proxies, to_string(:inet.ntoa(conn.remote_ip)))
  end
end
