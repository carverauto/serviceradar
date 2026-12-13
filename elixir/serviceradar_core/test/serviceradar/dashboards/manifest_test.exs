defmodule ServiceRadar.Dashboards.ManifestTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Dashboards.Manifest

  @digest String.duplicate("a", 64)

  test "validates and normalizes a dashboard package manifest from JSON" do
    manifest = %{
      "schema_version" => 1,
      "id" => "com.example.wifi-map",
      "name" => "Example WiFi Map",
      "version" => "1.0.0",
      "description" => "Customer WiFi map dashboard",
      "vendor" => "Example Corp",
      "renderer" => %{
        "kind" => "browser_wasm",
        "interface_version" => "dashboard-wasm-v1",
        "artifact" => "dashboard.wasm",
        "sha256" => @digest,
        "entrypoint" => "render",
        "exports" => ["render", "dispose"]
      },
      "data_frames" => [
        %{
          "id" => "sites",
          "query" => "in:wifi_sites ap_count:>0",
          "encoding" => "arrow_ipc",
          "limit" => 750,
          "fields" => ["site_code", "latitude", "longitude", "ap_count"],
          "coordinates" => %{
            "latitude" => "latitude",
            "longitude" => "longitude"
          }
        }
      ],
      "capabilities" => ["srql.execute", "popup.open", "navigation.open", "map.deck.render"],
      "settings_schema" => %{
        "type" => "object",
        "properties" => %{
          "default_query" => %{
            "type" => "string",
            "title" => "Default Query"
          }
        },
        "additionalProperties" => false
      },
      "source" => %{
        "repo" => "git@example.com:customer/dashboards.git",
        "ref" => "main"
      }
    }

    assert {:ok, parsed} = manifest |> Jason.encode!() |> Manifest.from_json()
    assert parsed.id == "com.example.wifi-map"
    assert parsed.name == "Example WiFi Map"
    assert parsed.renderer["kind"] == "browser_wasm"
    assert parsed.renderer["interface_version"] == "dashboard-wasm-v1"
    assert parsed.renderer["artifact"] == "dashboard.wasm"
    assert parsed.renderer["sha256"] == @digest

    assert [%{"id" => "sites", "encoding" => "arrow_ipc", "limit" => 750, "required" => true}] =
             parsed.data_frames

    assert "srql.execute" in parsed.capabilities
    assert "map.deck.render" in parsed.capabilities
    assert parsed.settings_schema["type"] == "object"
  end

  test "accepts the camera stream view capability" do
    manifest = put_in(valid_manifest(), ["capabilities"], ["srql.execute", "camera.stream.view"])

    assert {:ok, parsed} = Manifest.from_map(manifest)
    assert "camera.stream.view" in parsed.capabilities
  end

  test "accepts the action and event capabilities" do
    manifest =
      put_in(valid_manifest(), ["capabilities"], [
        "srql.execute",
        "actions.invoke",
        "events.subscribe"
      ])

    assert {:ok, parsed} = Manifest.from_map(manifest)
    assert "actions.invoke" in parsed.capabilities
    assert "events.subscribe" in parsed.capabilities
  end

  test "keeps a per-frame refresh interval, clamped to one second through one minute" do
    frames = [
      %{
        "id" => "fast",
        "query" => "in:devices",
        "encoding" => "json_rows",
        "refresh_interval_ms" => 2_000
      },
      %{
        "id" => "too_fast",
        "query" => "in:devices",
        "encoding" => "json_rows",
        "refresh_interval_ms" => 10
      },
      %{
        "id" => "too_slow",
        "query" => "in:devices",
        "encoding" => "json_rows",
        "refresh_interval_ms" => 600_000
      },
      %{"id" => "default", "query" => "in:devices", "encoding" => "json_rows"}
    ]

    assert {:ok, parsed} = Manifest.from_map(put_in(valid_manifest(), ["data_frames"], frames))

    intervals = Map.new(parsed.data_frames, &{&1["id"], &1["refresh_interval_ms"]})

    assert intervals == %{
             "fast" => 2_000,
             "too_fast" => 1_000,
             "too_slow" => 60_000,
             "default" => nil
           }
  end

  test "rejects a non-positive frame refresh interval" do
    frames = [
      %{
        "id" => "sites",
        "query" => "in:wifi_sites",
        "encoding" => "json_rows",
        "refresh_interval_ms" => 0
      }
    ]

    assert {:error, errors} = Manifest.from_map(put_in(valid_manifest(), ["data_frames"], frames))
    assert "data_frames[0].refresh_interval_ms must be a positive integer" in errors
  end

  test "rejects unsupported renderer capabilities and mutable package shape" do
    manifest = valid_manifest()

    bad_manifest =
      manifest
      |> Map.put("unexpected", true)
      |> put_in(["capabilities"], ["srql.execute", "network.fetch"])
      |> put_in(["renderer", "kind"], "javascript")
      |> put_in(["renderer", "interface_version"], "dashboard-wasm-v0")

    assert {:error, errors} = Manifest.from_map(bad_manifest)
    assert "manifest contains unsupported keys: unexpected" in errors

    assert "renderer.kind must be one of: browser_wasm, browser_module, built_in (got javascript)" in errors

    assert "renderer.interface_version must be one of: dashboard-wasm-v1, dashboard-browser-module-v1, dashboard-built-in-v1 (got dashboard-wasm-v0)" in errors

    assert "capabilities contain unsupported values: network.fetch" in errors
  end

  test "allows first-party built-in dashboard renderers" do
    manifest =
      valid_manifest()
      |> put_in(["renderer", "kind"], "built_in")
      |> put_in(["renderer", "interface_version"], "dashboard-built-in-v1")
      |> put_in(["renderer", "artifact"], "service-availability-noc")
      |> put_in(["renderer", "entrypoint"], "service_availability_noc")
      |> put_in(["renderer", "trust"], "first_party")

    assert {:ok, parsed} = Manifest.from_map(manifest)
    assert parsed.renderer["kind"] == "built_in"
    assert parsed.renderer["trust"] == "first_party"
  end

  test "requires unique data frame ids and valid coordinate mappings" do
    manifest =
      put_in(valid_manifest(), ["data_frames"], [
        %{
          "id" => "sites",
          "query" => "in:wifi_sites",
          "encoding" => "json_rows",
          "coordinates" => %{"latitude" => " "}
        },
        %{"id" => "sites", "query" => "in:wifi_sites", "encoding" => "json_rows"}
      ])

    assert {:error, errors} = Manifest.from_map(manifest)

    assert "data_frames contain duplicate ids: sites" in errors

    assert "data_frames[0].coordinates must include latitude/longitude or geometry field names" in errors
  end

  test "allows empty data_frames for API-driven browser dashboards and rejects non-list data_frames" do
    api_manifest = put_in(valid_manifest(), ["data_frames"], [])
    assert {:ok, parsed} = Manifest.from_map(api_manifest)
    assert parsed.data_frames == []

    bad_manifest = put_in(valid_manifest(), ["data_frames"], "not-a-list")
    assert {:error, errors} = Manifest.from_map(bad_manifest)
    assert "data_frames must be a list" in errors
  end

  test "validates generic manifest-declared api_proxy with SecretBroker auth and typed route params" do
    manifest =
      valid_manifest()
      |> Map.put("data_frames", [])
      |> Map.put("capabilities", ["api.proxy", "map.deck.render"])
      |> Map.put("api_proxy", %{
        "allowed_hosts" => ["API.Example.COM", "api.example.com"],
        "auth" => %{
          "type" => "header",
          "header" => "X-API-Key",
          "credential_setting" => "vendor_secret_id",
          "base_url_setting" => "vendor_base_url"
        },
        "routes" => [
          %{
            "method" => "get",
            "path" => "/v1/sites/:site_id/asns/:asn/events/:event_uuid/:seq/:slug",
            "permission" => "analytics.view",
            "params" => %{
              "site_id" => "id",
              "asn" => "asn",
              "event_uuid" => "uuid",
              "seq" => "int",
              "slug" => "slug"
            }
          },
          %{
            "method" => "post",
            "path" => "/v1/alerts",
            "permission" => "settings.integrations.manage"
          }
        ]
      })

    assert {:ok, parsed} = Manifest.from_map(manifest)
    assert "api.proxy" in parsed.capabilities
    assert parsed.api_proxy["allowed_hosts"] == ["api.example.com"]

    assert parsed.api_proxy["auth"] == %{
             "type" => "header",
             "header" => "x-api-key",
             "credential_setting" => "vendor_secret_id",
             "base_url_setting" => "vendor_base_url"
           }

    assert [
             %{
               "method" => "GET",
               "path" => "/v1/sites/:site_id/asns/:asn/events/:event_uuid/:seq/:slug",
               "permission" => "analytics.view",
               "params" => %{
                 "site_id" => "id",
                 "asn" => "asn",
                 "event_uuid" => "uuid",
                 "seq" => "int",
                 "slug" => "slug"
               }
             },
             %{
               "method" => "POST",
               "path" => "/v1/alerts",
               "permission" => "settings.integrations.manage",
               "params" => %{}
             }
           ] = parsed.api_proxy["routes"]
  end

  test "validates api_proxy using built-in horizon integration without requiring allowed_hosts" do
    manifest =
      valid_manifest()
      |> Map.put("data_frames", [])
      |> Map.put("capabilities", ["api.proxy"])
      |> Map.put("api_proxy", %{
        "auth" => %{"type" => "bearer", "integration" => "horizon"},
        "routes" => [
          %{
            "method" => "GET",
            "path" => "/api/v1/asn/:asn/routing-security",
            "permission" => "analytics.view",
            "params" => %{"asn" => "asn"}
          }
        ]
      })

    assert {:ok, parsed} = Manifest.from_map(manifest)
    assert parsed.api_proxy["auth"]["integration"] == "horizon"
    assert parsed.api_proxy["auth"]["header"] == "authorization"
    assert parsed.api_proxy["auth"]["prefix"] == "Bearer "
  end

  test "rejects unsafe or malformed api_proxy declarations" do
    manifest =
      valid_manifest()
      |> Map.put("capabilities", ["api.proxy"])
      |> Map.put("api_proxy", %{
        "allowed_hosts" => ["127.0.0.1"],
        "auth" => %{
          "type" => "header",
          "header" => "Host",
          "integration" => "unknown"
        },
        "routes" => [
          %{
            "method" => "PUT",
            "path" => "/api/../admin/:id",
            "permission" => "bad permission!",
            "params" => %{"missing" => "id", "id" => "regex"}
          }
        ]
      })

    assert {:error, errors} = Manifest.from_map(manifest)
    assert "api_proxy.allowed_hosts[0] must be a valid DNS hostname" in errors

    assert "api_proxy.allowed_hosts must be non-empty unless api_proxy.auth.integration is set" in errors

    assert "api_proxy.auth.header host is forbidden" in errors
    assert "api_proxy.auth.integration must be one of: horizon (got unknown)" in errors

    assert "api_proxy.routes[0].method must be one of: GET, POST, PATCH, DELETE (got PUT)" in errors

    assert "api_proxy.routes[0].path contains forbidden characters" in errors
    assert "api_proxy.routes[0].permission must be a valid permission identifier" in errors
    assert "api_proxy.routes[0].params.missing does not match any path parameter" in errors
  end

  test "rejects api_proxy with empty routes or missing header when auth.type is header" do
    manifest =
      valid_manifest()
      |> Map.put("capabilities", ["api.proxy"])
      |> Map.put("api_proxy", %{
        "allowed_hosts" => ["api.example.com"],
        "auth" => %{"type" => "header"},
        "routes" => []
      })

    assert {:error, errors} = Manifest.from_map(manifest)
    assert "api_proxy.auth.header is required when api_proxy.auth.type is header" in errors
    assert "api_proxy.routes must be a non-empty list" in errors
  end

  test "validates settings schema with existing plugin config schema rules" do
    manifest =
      put_in(valid_manifest(), ["settings_schema"], %{
        "type" => "object",
        "properties" => %{"unsafe" => %{"type" => "string", "unknown" => true}}
      })

    assert {:error, errors} = Manifest.from_map(manifest)
    assert Enum.any?(errors, &String.contains?(&1, "properties.unsafe contains unsupported keys"))
  end

  defp valid_manifest do
    %{
      "id" => "com.example.network-map",
      "name" => "Network Map",
      "version" => "0.1.0",
      "renderer" => %{
        "kind" => "browser_wasm",
        "interface_version" => "dashboard-wasm-v1",
        "artifact" => "network-map.wasm",
        "sha256" => @digest
      },
      "data_frames" => [
        %{
          "id" => "sites",
          "query" => "in:wifi_sites",
          "encoding" => "json_rows"
        }
      ],
      "capabilities" => ["srql.execute"],
      "settings_schema" => %{}
    }
  end
end
