defmodule ServiceRadarWebNGWeb.Plugs.SafeParsers do
  @moduledoc false

  @behaviour Plug

  alias ServiceRadar.Catalog.PackArchive
  alias ServiceRadarWebNGWeb.NorthboundCallbackBody
  alias ServiceRadarWebNGWeb.NotificationCallbackBody
  alias ServiceRadarWebNGWeb.RefusedRequestBody
  alias ServiceRadarWebNGWeb.StreamMetadataWebhookBody

  # The files of a Solution Pack upload. Dashboard package publish keeps the
  # endpoint envelope for its files (50 MB renderer plus manifest).
  @ordinary_multipart_length 8_388_608

  # Default before authentication and shared budget for non-file fields in
  # deferred uploads. Signed northbound JSON needs a larger pre-authentication
  # limit because verification requires the original bytes.
  @ordinary_body_length 1_048_576

  # One check, plugin package, plugin assignment, action result or scan. The
  # largest of their own limits is the 4 MiB a GitOps repository allows one file,
  # and an agent receives at most 4 MiB in one scan command.
  @definition_length 4_194_304

  # 500 imported devices with 16 KiB each, or 1000 devices with 32 facts each.
  @device_batch_length 8_388_608

  # Words of heap (128 MB) that decoding a larger JSON document may use. Plug's
  # default of 4 million refuses a full scan list or device import, which hold
  # many short strings. Only for bodies read after authentication.
  @document_parse_heap_size 16_000_000

  @deferred_parser_key :serviceradar_deferred_body_parser

  @impl true
  def init(opts) do
    configured_length = Keyword.get(opts, :length, @ordinary_multipart_length)
    configured_file_length = Keyword.get(opts, :file_length, configured_length)

    document_opts = Keyword.put(opts, :max_parse_heap_size, @document_parse_heap_size)

    %{
      package_upload: init_capped_parsers(opts, @ordinary_body_length, configured_file_length),
      ordinary_multipart:
        init_capped_parsers(
          opts,
          @ordinary_body_length,
          min(configured_file_length, @ordinary_multipart_length)
        ),
      ordinary_body:
        init_pre_auth_parsers(
          opts,
          min(configured_length, @ordinary_body_length),
          min(configured_file_length, @ordinary_body_length)
        ),
      definition: init_capped_parsers(document_opts, @definition_length, @definition_length),
      device_batch: init_capped_parsers(document_opts, @device_batch_length, @device_batch_length),
      solution_pack: init_capped_parsers(document_opts, solution_pack_length(), solution_pack_length()),
      northbound_callback: init_capped_parsers(opts, @definition_length, @definition_length),
      notification_callback:
        opts
        |> Keyword.put(:parsers, [:urlencoded, :json])
        |> Keyword.put(:pass, [])
        |> Keyword.put(:length, NotificationCallbackBody.limit())
        |> Keyword.put(:read_length, 65_536)
        |> Plug.Parsers.init(),
      stream_metadata_webhook:
        opts
        |> Keyword.put(:parsers, [:json])
        |> Keyword.put(:pass, [])
        |> Keyword.put(:length, StreamMetadataWebhookBody.limit())
        |> Keyword.put(:read_length, 65_536)
        |> Plug.Parsers.init(),
      automation_callback: init_pre_auth_parsers(opts, 4_096, 4_096),
      topology_filter: init_pre_auth_parsers(opts, 65_536, 65_536),
      sign_in: init_pre_auth_parsers(opts, 65_536, 65_536)
    }
  end

  @impl true
  def call(conn, opts) do
    cond do
      raw_field_survey_room_artifact?(conn) -> conn
      kind = deferred_kind(conn) -> Plug.Conn.put_private(conn, @deferred_parser_key, Map.fetch!(opts, kind))
      true -> parse(conn, parser_opts(conn, opts))
    end
  end

  @doc """
  Parses the body that `call/2` left unread, with the cap of its route.

  A request that `call/2` already parsed passes through unchanged.
  """
  def parse_deferred(%{private: %{@deferred_parser_key => parser_opts}} = conn), do: parse(conn, parser_opts)
  def parse_deferred(conn), do: conn

  defp parser_opts(conn, opts) do
    cond do
      NotificationCallbackBody.callback?(conn) -> opts.notification_callback
      StreamMetadataWebhookBody.webhook?(conn) -> opts.stream_metadata_webhook
      automation_callback?(conn) -> opts.automation_callback
      topology_filter_body?(conn) -> opts.topology_filter
      sign_in_body?(conn) -> opts.sign_in
      northbound_callback?(conn) -> opts.northbound_callback
      true -> opts.ordinary_body
    end
  end

  defp init_pre_auth_parsers(opts, length, file_length) do
    {:pre_auth, length, init_capped_parsers(opts, length, file_length)}
  end

  defp init_capped_parsers(opts, length, file_length) do
    opts
    |> Keyword.put(:length, length)
    |> Keyword.put(:file_length, file_length)
    |> Plug.Parsers.init()
  end

  # The largest archive in base64, plus the config and bindings sent with it.
  defp solution_pack_length do
    div(PackArchive.max_compressed_bytes() + 2, 3) * 4 + @ordinary_body_length
  end

  defp parse(conn, opts) do
    parse_body(conn, opts)
  rescue
    _err in [
      Plug.Parsers.ParseError,
      Plug.Parsers.RequestTooLargeError,
      Plug.Parsers.UnsupportedMediaTypeError
    ] ->
      send_malformed_request(conn)
  end

  defp parse_body(conn, {:pre_auth, limit, opts}) do
    if multipart?(conn) and conn.method in ["POST", "PUT", "PATCH", "DELETE"] do
      parse_multipart(conn, limit, opts)
    else
      Plug.Parsers.call(conn, opts)
    end
  end

  defp parse_body(conn, opts) do
    parsed = Plug.Parsers.call(conn, opts)
    if multipart_form?(conn), do: RefusedRequestBody.mark_read(parsed), else: parsed
  end

  # Plug budgets files and fields separately and ignores :body_reader for
  # multipart. Bound the entire request before handing it to the part parser.
  defp parse_multipart(conn, limit, opts) do
    case RefusedRequestBody.read_body(conn, length: limit, read_length: limit) do
      {:ok, body, conn} when byte_size(body) <= limit ->
        parsed = Plug.Parsers.call(%{conn | adapter: {__MODULE__, body}}, opts)
        %{parsed | adapter: conn.adapter}

      {status, _body, updated} when status in [:ok, :more] ->
        send_malformed_request(updated)

      {:error, _reason} ->
        send_malformed_request(conn)
    end
  end

  @doc false
  def read_req_body(body, _opts), do: {:ok, body, ""}

  defp raw_field_survey_room_artifact?(%{method: "POST", request_path: request_path}) when is_binary(request_path) do
    String.starts_with?(request_path, "/v1/field-survey/") and
      String.ends_with?(request_path, "/room-artifacts")
  end

  defp raw_field_survey_room_artifact?(_conn), do: false

  # `Plug.Parsers` picks the parser from the first content type, so the cap does too.
  defp multipart?(conn) do
    case Plug.Conn.get_req_header(conn, "content-type") do
      [content_type | _] -> String.starts_with?(String.downcase(content_type), "multipart/")
      [] -> false
    end
  end

  # The multipart types that `Plug.Parsers.MULTIPART` reads to the end.
  defp multipart_form?(conn) do
    with [content_type | _] <- Plug.Conn.get_req_header(conn, "content-type"),
         {:ok, "multipart", subtype, _params} <- Plug.Conn.Utils.content_type(content_type) do
      subtype in ["form-data", "mixed"]
    else
      _ -> false
    end
  end

  # The same content types as `Plug.Parsers.JSON`.
  defp json?(conn) do
    with [content_type | _] <- Plug.Conn.get_req_header(conn, "content-type"),
         {:ok, "application", subtype, _params} <- Plug.Conn.Utils.content_type(content_type) do
      subtype == "json" or String.ends_with?(subtype, "+json")
    else
      _ -> false
    end
  end

  # The router matches decoded segments, and `path_info` still holds encoded ones.
  defp decoded_path(%{path_info: path_info}), do: Enum.map(path_info, &URI.decode/1)

  # The provider signs the exact bytes, so this body is read before the
  # controller can check who sent it.
  defp northbound_callback?(conn), do: NorthboundCallbackBody.callback?(conn) and json?(conn)

  # A route gets a larger cap only for the content type that it documents. Each
  # route in the two tables below has a pipeline that ends in `:large_json_body`.
  # A request that matches here but reaches another route would arrive there with
  # no parameters.
  defp deferred_kind(conn) do
    cond do
      json?(conn) -> deferred_kind(conn.method, decoded_path(conn))
      multipart?(conn) -> deferred_multipart_kind(conn.method, decoded_path(conn))
      true -> nil
    end
  end

  defp deferred_kind("POST", ["api", "v2", "catalog", "packs", action]) when action in ["import", "export"],
    do: :solution_pack

  defp deferred_kind("POST", ["api", "v2", "catalog", "repositories", _id, "gitops", "push"]), do: :solution_pack
  defp deferred_kind("POST", ["api", "admin", "devices", "import"]), do: :device_batch
  defp deferred_kind("PATCH", ["api", "devices", "metadata", "batch"]), do: :device_batch
  defp deferred_kind("POST", ["api", "v1", "validation-runs"]), do: :device_batch
  defp deferred_kind("POST", ["api", "v1", "scans"]), do: :definition
  defp deferred_kind("POST", ["api", "v2", "declarative-checks"]), do: :definition

  defp deferred_kind("POST", ["api", "v2", "declarative-checks", action]) when action in ["import", "test-run"],
    do: :definition

  defp deferred_kind("POST", ["api", "v2", "declarative-checks", _slug, "test-run"]), do: :definition
  defp deferred_kind("PUT", ["api", "v2", "declarative-checks", _slug]), do: :definition
  defp deferred_kind("POST", ["api", "admin", "plugin-packages"]), do: :definition
  defp deferred_kind("POST", ["api", "admin", "plugin-assignments"]), do: :definition
  defp deferred_kind("PATCH", ["api", "admin", "plugin-assignments", _id]), do: :definition
  defp deferred_kind(_method, _path), do: nil

  # The only routes that read an uploaded file. LiveView uploads use the socket.
  defp deferred_multipart_kind("POST", ["api", "v1", "dashboard-packages"]), do: :package_upload
  defp deferred_multipart_kind("POST", ["api", "v2", "catalog", "packs", "import"]), do: :ordinary_multipart
  defp deferred_multipart_kind(_method, _path), do: nil

  defp automation_callback?(%{method: "POST"} = conn) do
    match?(
      ["api", "v1", "automation", "callback-grants", _grant_id, "actions", "remote_access.ssh_ca.bundle.read"],
      decoded_path(conn)
    )
  end

  defp automation_callback?(_conn), do: false

  defp topology_filter_body?(%{method: "POST"} = conn) do
    decoded_path(conn) in [
      ["topology", "tiles", "search"],
      ["topology", "details"],
      ["topology", "snapshot", "latest"],
      ["topology", "query"]
    ]
  end

  defp topology_filter_body?(_conn), do: false

  # Anybody can post here, so nobody may fill memory with a password or token.
  defp sign_in_body?(%{method: "POST"} = conn) do
    path = decoded_path(conn)
    match?(["oauth" | _], path) or path in [["auth", "sign-in"], ["auth", "local", "sign-in"]]
  end

  defp sign_in_body?(_conn), do: false

  defp send_malformed_request(conn) do
    if automation_callback?(conn) do
      conn
      |> Plug.Conn.put_resp_header("cache-control", "no-store")
      |> Plug.Conn.put_resp_header("pragma", "no-cache")
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(401, ~s({"error":"callback_denied"}))
      |> Plug.Conn.halt()
    else
      send_default_malformed_request(conn)
    end
  end

  defp send_default_malformed_request(conn) do
    json = Phoenix.json_library()

    body =
      try do
        json.encode!(%{error: "malformed_request"})
      rescue
        _ -> "{\"error\":\"malformed_request\"}"
      end

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(400, body)
    |> Plug.Conn.halt()
  end
end
