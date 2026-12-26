defmodule ServiceRadarWebNGWeb.Plugs.SafeParsersMultipartCapTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias ServiceRadarWebNGWeb.Plugs.SafeParsers

  @moduletag :db_free

  @envelope 67_108_864
  @ordinary 1_048_576
  @boundary "synthetic"

  test "a normal multipart body still parses on a non-upload route" do
    conn = post_multipart("/devices", "ok")

    refute conn.halted
    assert conn.body_params["note"] == "ok"
  end

  # `LargeJsonBodyTest` covers the two routes that read an uploaded file.
  @paths_without_upload [
    "/api/v1/scans",
    "/api/v1/dashboard-packages/example/enable",
    "/devices",
    "/v1/field-survey/auth-check",
    "/admin/plugins/new",
    "/settings/agents/plugins/pkg-1",
    "/settings/dashboards/packages"
  ]

  test "multipart bodies on routes that do not take uploads stop at the ordinary cap" do
    payload = :binary.copy("a", @ordinary)

    for path <- @paths_without_upload do
      conn = post_multipart(path, payload)

      assert conn.halted
      assert conn.status == 400
      assert conn.resp_body =~ "malformed_request"
    end
  end

  test "multipart files on routes that do not take uploads stop at the ordinary cap" do
    ordinary_conn = post_multipart_file("/devices", :binary.copy("f", @ordinary))
    refute ordinary_conn.halted
    assert %Plug.Upload{filename: "upload.bin"} = ordinary_conn.body_params["file"]

    oversized_file = :binary.copy("f", @ordinary + 1)

    for path <- @paths_without_upload do
      conn = post_multipart_file(path, oversized_file)

      assert conn.halted
      assert conn.status == 400
      assert conn.resp_body =~ "malformed_request"
    end

    sign_in_conn = post_multipart_file("/auth/sign-in", :binary.copy("f", 70_000))
    assert sign_in_conn.halted
    assert sign_in_conn.status == 400
    assert sign_in_conn.resp_body =~ "malformed_request"
  end

  test "files and other parts each have their own ordinary budget" do
    part_size = div(@ordinary * 3, 4)
    file = file_part(:binary.copy("f", part_size))
    note = note_part(:binary.copy("a", part_size))
    assert 2 * part_size > @ordinary

    combined = post_multipart_parts("/devices", [file, note])
    refute combined.halted
    assert %Plug.Upload{filename: "upload.bin", path: stored} = combined.body_params["file"]
    assert File.stat!(stored).size == part_size
    assert byte_size(combined.body_params["note"]) == part_size

    for parts <- [
          [file_part(:binary.copy("f", @ordinary + 1)), note_part("ok")],
          [file_part("ok"), note_part(:binary.copy("a", @ordinary))]
        ] do
      refused = post_multipart_parts("/devices", parts)
      assert refused.halted
      assert refused.status == 400
      assert refused.resp_body =~ "malformed_request"
    end
  end

  test "sign-in and token requests take only a small body" do
    for path <- ["/auth/sign-in", "/auth/local/sign-in", "/oauth/token", "/oauth/backchannel-logout"] do
      conn = post_form(path, String.duplicate("a", 8_000))
      refute conn.halted
      assert byte_size(conn.body_params["value"]) == 8_000

      assert post_form(path, String.duplicate("a", 70_000)).status == 400
    end
  end

  defp post_multipart(path, payload),
    do: post_body(path, multipart_body(payload), "multipart/form-data; boundary=#{@boundary}")

  defp post_multipart_file(path, payload),
    do: post_body(path, multipart_file_body(payload), "multipart/form-data; boundary=#{@boundary}")

  defp post_multipart_parts(path, parts) do
    body = Enum.map_join(parts, &("--#{@boundary}\r\n" <> &1 <> "\r\n")) <> "--#{@boundary}--\r\n"
    post_body(path, body, "multipart/form-data; boundary=#{@boundary}")
  end

  defp file_part(content) do
    ~s(Content-Disposition: form-data; name="file"; filename="upload.bin"\r\n) <>
      "Content-Type: application/octet-stream\r\n\r\n" <> content
  end

  defp note_part(content), do: ~s(Content-Disposition: form-data; name="note"\r\n\r\n) <> content

  defp post_form(path, value), do: post_body(path, "value=" <> value, "application/x-www-form-urlencoded")

  defp post_body(path, body, content_type) do
    opts =
      SafeParsers.init(
        parsers: [:urlencoded, :multipart, :json],
        pass: ["*/*"],
        json_decoder: Jason,
        length: @envelope
      )

    "POST"
    |> conn(path, body)
    |> put_req_header("content-type", content_type)
    |> SafeParsers.call(opts)
  end

  @filter_paths ["/topology/tiles/search", "/topology/details", "/topology/snapshot/latest", "/topology/query"]

  test "filtered topology reads keep their GET actions and accept a POST body above the request line" do
    query = String.duplicate("a", 12_000)
    body = Jason.encode!(%{"device_id" => "synthetic", "query" => query})
    assert byte_size(body) > 8_000 and byte_size(body) < 65_536

    opts =
      SafeParsers.init(
        parsers: [:urlencoded, :multipart, :json],
        pass: ["*/*"],
        json_decoder: Jason,
        length: @envelope
      )

    for path <- @filter_paths do
      get_route = Phoenix.Router.route_info(ServiceRadarWebNGWeb.Router, "GET", path, "localhost")
      post_route = Phoenix.Router.route_info(ServiceRadarWebNGWeb.Router, "POST", path, "localhost")
      assert %{plug: plug, plug_opts: action} = post_route

      case get_route do
        %{plug: ^plug, plug_opts: ^action} -> :ok
        :error -> assert path == "/topology/query"
      end

      conn =
        "POST"
        |> conn(path, body)
        |> put_req_header("content-type", "application/json")
        |> SafeParsers.call(opts)

      refute conn.halted
      assert conn.body_params["query"] == query
    end

    huge = Jason.encode!(%{"query" => String.duplicate("b", 70_000)})

    for path <- @filter_paths do
      conn =
        "POST"
        |> conn(path, huge)
        |> put_req_header("content-type", "application/json")
        |> SafeParsers.call(opts)

      assert conn.halted
      assert conn.status == 400
      assert conn.resp_body =~ "malformed_request"
    end
  end

  test "a trailing slash keeps the topology body cap" do
    query = String.duplicate("a", 12_000)
    body = Jason.encode!(%{"device_id" => "synthetic", "query" => query})
    assert byte_size(body) > 8_192 and byte_size(body) < 65_536

    opts =
      SafeParsers.init(
        parsers: [:urlencoded, :multipart, :json],
        pass: ["*/*"],
        json_decoder: Jason,
        length: 8_192
      )

    for path <- ["/topology/query", "/topology/query/"] do
      conn =
        "POST"
        |> conn(path, body)
        |> put_req_header("content-type", "application/json")
        |> SafeParsers.call(opts)

      refute conn.halted
      assert conn.body_params["query"] == query
    end

    huge = Jason.encode!(%{"query" => String.duplicate("b", 70_000)})

    for path <- ["/topology/query", "/topology/query/"] do
      conn =
        "POST"
        |> conn(path, huge)
        |> put_req_header("content-type", "application/json")
        |> SafeParsers.call(opts)

      assert conn.halted
      assert conn.status == 400
      assert conn.resp_body =~ "malformed_request"
    end
  end

  defp multipart_body(payload) do
    "--#{@boundary}\r\n" <>
      "Content-Disposition: form-data; name=\"note\"\r\n" <>
      "\r\n" <>
      payload <>
      "\r\n--#{@boundary}--\r\n"
  end

  defp multipart_file_body(payload) do
    "--#{@boundary}\r\n" <>
      ~s(Content-Disposition: form-data; name="file"; filename="upload.bin"\r\n) <>
      "Content-Type: application/octet-stream\r\n" <>
      "\r\n" <>
      payload <>
      "\r\n--#{@boundary}--\r\n"
  end
end
