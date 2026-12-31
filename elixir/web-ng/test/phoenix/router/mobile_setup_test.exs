defmodule ServiceRadarWebNGWeb.MobileSetupTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.MobileSetup

  @moduletag :db_free

  test "the complete address is canonical for a verified hostname or IP installation" do
    for {host, port, path, expected} <- [
          {"Monitor.Example.com", 9443, "/ops/site_1/", "https://monitor.example.com:9443/ops/site_1"},
          {"localhost.example.com", 443, "/", "https://localhost.example.com"},
          {"192.0.2.10", 443, "/", "https://192.0.2.10"},
          {"2001:db8::1", 8443, "/base", "https://[2001:db8::1]:8443/base"},
          {"[2001:db8::2]", 443, "", "https://[2001:db8::2]"}
        ] do
      assert {:ok, ^expected} = MobileSetup.address(scheme: "https", host: host, port: port, path: path)
    end
  end

  test "a code never contains an insecure or ambiguous address" do
    valid = [scheme: "https", host: "monitor.example.com"]

    for option <- [
          [scheme: "http"],
          [host: "localhost"],
          [host: "LOCALHOST"],
          [host: "app.localhost"],
          [host: "localhost.localdomain"],
          [host: "127.0.0.1"],
          [host: "127.255.255.254"],
          [host: "0.0.0.0"],
          [host: "::1"],
          [host: "[::1]"],
          [host: "[0:0:0:0:0:0:0:1]"],
          [host: "::"],
          [host: "[::]"],
          [host: "::ffff:127.0.0.1"],
          [host: "[::ffff:127.0.0.1]"],
          [host: "[::ffff:7f00:1]"],
          [host: "somebody@example.com"],
          [host: "example.com?next=elsewhere"],
          [host: "127.1"],
          [host: "example.com:8080"],
          [host: "example.com\n"],
          [port: 0],
          [port: 65_536],
          [path: "/../admin"],
          [path: "/%2fredirect"],
          [path: "//other.example.com"],
          [path: "/test#fragment"],
          [path: "/" <> String.duplicate("x", 1024)]
        ] do
      assert {:error, :invalid_server_url} = MobileSetup.address(Keyword.merge(valid, option))
    end
  end

  test "setup is on the interactive user pipeline, outside the narrow mobile grant" do
    info =
      Phoenix.Router.route_info(ServiceRadarWebNGWeb.Router, "GET", "/api/v1/mobile-devices/setup", "example.com")

    assert :api_auth in info.pipe_through
    assert :interactive_user_only in info.pipe_through
  end
end
