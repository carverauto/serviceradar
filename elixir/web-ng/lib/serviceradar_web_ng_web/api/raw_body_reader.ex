defmodule ServiceRadarWebNGWeb.Api.RawBodyReader do
  @moduledoc """
  The endpoint body reader that keeps the exact request bytes for the routes
  whose signatures are computed over them.

  `Plug.Parsers` consumes the body and hands the controller a decoded map, so a
  verifier that re-encodes that map is comparing an HMAC against bytes the
  client never sent - key order, whitespace, and number formatting all differ.
  This reader buffers the untouched bytes on the way past so
  `raw_body/1` can hand back what was actually posted.

  ## Buffering is opt-in

  Keeping every body in `conn.private` would duplicate uploads in memory.
  In addition to literal path prefixes, this reader uses the same callback
  and webhook predicates as `Plugs.SafeParsers` so percent-encoded routes
  retain the exact bytes their providers signed.

  For a new signed route, check that `raw_body/1` returns the original bytes
  after parsing. A missed match silently returns an empty string.
  """

  alias ServiceRadarWebNGWeb.NorthboundCallbackBody
  alias ServiceRadarWebNGWeb.NotificationCallbackBody
  alias ServiceRadarWebNGWeb.RefusedRequestBody
  alias ServiceRadarWebNGWeb.StreamMetadataWebhookBody

  @callback_prefixes [
    "/api/northbound/action-callbacks/",
    "/api/notifications/callbacks/",
    "/api/cameras/metadata/webhooks/"
  ]

  @raw_body_private_key :serviceradar_raw_body_chunks
  @body_bytes_private_key :serviceradar_body_bytes_read
  @notification_body_limit NotificationCallbackBody.limit()
  @stream_metadata_body_limit StreamMetadataWebhookBody.limit()

  @doc "The path prefixes whose request bodies are buffered verbatim."
  @spec callback_prefixes() :: [String.t()]
  def callback_prefixes, do: @callback_prefixes

  @doc """
  Checks only the literal prefix list. A decoded route can still retain the
  body when this returns false.
  """
  @spec buffered?(term()) :: boolean()
  def buffered?(request_path) when is_binary(request_path) do
    String.starts_with?(request_path, @callback_prefixes)
  end

  def buffered?(_request_path), do: false

  def read_body(conn, opts) do
    opts =
      cond do
        NotificationCallbackBody.callback?(conn) ->
          opts
          |> Keyword.update(:length, @notification_body_limit, &min(&1, @notification_body_limit))
          |> Keyword.update(:read_length, 65_536, &min(&1, 65_536))

        StreamMetadataWebhookBody.webhook?(conn) ->
          opts
          |> Keyword.update(
            :length,
            @stream_metadata_body_limit,
            &min(&1, @stream_metadata_body_limit)
          )
          |> Keyword.update(:read_length, 65_536, &min(&1, 65_536))

        true ->
          opts
      end

    case RefusedRequestBody.read_body(conn, opts) do
      {:ok, body, conn} -> {:ok, body, conn |> count_body_bytes(body) |> maybe_store_raw_body(body)}
      {:more, body, conn} -> {:more, body, conn |> count_body_bytes(body) |> maybe_store_raw_body(body)}
      other -> other
    end
  end

  @doc "Bytes this reader has read from the request body, or nil when it never read it."
  @spec body_bytes_read(Plug.Conn.t()) :: non_neg_integer() | nil
  def body_bytes_read(conn), do: Map.get(conn.private, @body_bytes_private_key)

  defp count_body_bytes(conn, body) do
    Plug.Conn.put_private(conn, @body_bytes_private_key, (body_bytes_read(conn) || 0) + byte_size(body))
  end

  def raw_body(conn) do
    conn.private
    |> Map.get(@raw_body_private_key, [])
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp maybe_store_raw_body(%{request_path: request_path} = conn, body)
       when is_binary(request_path) and is_binary(body) do
    body_limit =
      cond do
        NotificationCallbackBody.callback?(conn) -> @notification_body_limit
        StreamMetadataWebhookBody.webhook?(conn) -> @stream_metadata_body_limit
        true -> nil
      end

    if is_integer(body_limit) or NorthboundCallbackBody.callback?(conn) or buffered?(request_path) do
      chunks = [body | Map.get(conn.private, @raw_body_private_key, [])]

      if is_integer(body_limit) and IO.iodata_length(chunks) > body_limit do
        raise Plug.Parsers.RequestTooLargeError
      end

      Plug.Conn.put_private(conn, @raw_body_private_key, chunks)
    else
      conn
    end
  end

  defp maybe_store_raw_body(conn, _body), do: conn
end
