defmodule ServiceRadarWebNGWeb.Plugs.SafeParsers do
  @moduledoc false

  @behaviour Plug

  alias ServiceRadar.Catalog.PackArchive
  alias ServiceRadarWebNGWeb.NotificationCallbackBody
  alias ServiceRadarWebNGWeb.StreamMetadataWebhookBody

  # Routes that do not accept a package upload. A 5 MB device CSV still fits.
  # Package publish keeps the endpoint envelope (50 MB renderer plus framing).
  @ordinary_multipart_length 8_388_608

  # Everything parsed before routing and authentication gets this cap. A route
  # that takes a larger JSON document is listed in `deferred_kind/2`, and
  # `Plugs.LargeJsonBody` parses it once the caller is known.
  @ordinary_body_length 1_048_576

  # One check, plugin package, plugin assignment, action result or scan. The
  # largest of their own limits is the 4 MiB a GitOps repository allows one file,
  # and an agent receives at most 4 MiB in one scan command.
  @definition_length 4_194_304

  # 500 imported devices with 16 KiB each, or 1000 devices with 32 facts each.
  @device_batch_length 8_388_608

  @deferred_parser_key :serviceradar_deferred_body_parser

  @impl true
  def init(opts) do
    configured_length = Keyword.get(opts, :length, @ordinary_multipart_length)
    configured_file_length = Keyword.get(opts, :file_length, configured_length)

    default_opts =
      if Keyword.has_key?(opts, :length) do
        Keyword.put_new(opts, :file_length, configured_file_length)
      else
        opts
      end

    %{
      package_upload: Plug.Parsers.init(default_opts),
      ordinary_multipart:
        init_capped_parsers(
          opts,
          min(configured_length, @ordinary_multipart_length),
          min(configured_file_length, @ordinary_multipart_length)
        ),
      ordinary_body:
        init_capped_parsers(
          opts,
          min(configured_length, @ordinary_body_length),
          min(configured_file_length, @ordinary_body_length)
        ),
      definition: init_capped_parsers(opts, @definition_length, @definition_length),
      device_batch: init_capped_parsers(opts, @device_batch_length, @device_batch_length),
      solution_pack: init_capped_parsers(opts, solution_pack_length(), solution_pack_length()),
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
      automation_callback: init_capped_parsers(opts, 4_096, 4_096),
      topology_filter: init_capped_parsers(opts, 65_536, 65_536),
      sign_in: init_capped_parsers(opts, 65_536, 65_536)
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
      multipart?(conn) -> Map.fetch!(opts, multipart_kind(decoded_path(conn)))
      northbound_callback?(conn) -> opts.definition
      true -> opts.ordinary_body
    end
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
    Plug.Parsers.call(conn, opts)
  rescue
    _err in [
      Plug.Parsers.ParseError,
      Plug.Parsers.RequestTooLargeError,
      Plug.Parsers.UnsupportedMediaTypeError
    ] ->
      send_malformed_request(conn)
  end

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

  # LiveView package uploads POST back to the LiveView path. The CLI publish
  # route is the only other multipart body that carries a renderer archive.
  defp multipart_kind(["api", "v1", "dashboard-packages"]), do: :package_upload
  defp multipart_kind(["admin", "plugins" | _]), do: :package_upload
  defp multipart_kind(["settings", "agents", "plugins" | _]), do: :package_upload
  defp multipart_kind(["settings", "dashboards", "packages" | _]), do: :package_upload
  defp multipart_kind(_path), do: :ordinary_multipart

  # The provider signs the exact bytes, so this body is read before the
  # controller can check who sent it.
  defp northbound_callback?(%{method: "POST"} = conn) do
    match?(["api", "northbound", "action-callbacks", _job_id], decoded_path(conn)) and json?(conn)
  end

  defp northbound_callback?(_conn), do: false

  # Only JSON gets the larger cap: these routes document no form encoding.
  defp deferred_kind(conn) do
    kind = deferred_kind(conn.method, decoded_path(conn))
    if kind && json?(conn), do: kind
  end

  # Exactly the routes whose pipelines end in `:large_json_body`. A request that
  # matches here but reaches another route would arrive there with no parameters.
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

  defp automation_callback?(%{method: "POST", request_path: request_path}) do
    String.starts_with?(request_path, "/api/v1/automation/callback-grants/") and
      String.ends_with?(request_path, "/actions/remote_access.ssh_ca.bundle.read")
  end

  defp automation_callback?(_conn), do: false

  defp topology_filter_body?(%{method: "POST", path_info: path_info}) do
    path_info in [
      ["topology", "tiles", "search"],
      ["topology", "details"],
      ["topology", "snapshot", "latest"],
      ["topology", "query"]
    ]
  end

  defp topology_filter_body?(_conn), do: false

  # Anybody can post here, so nobody may fill memory with a password or token.
  defp sign_in_body?(%{method: "POST", path_info: path_info}) do
    match?(["oauth" | _], path_info) or path_info in [["auth", "sign-in"], ["auth", "local", "sign-in"]]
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
