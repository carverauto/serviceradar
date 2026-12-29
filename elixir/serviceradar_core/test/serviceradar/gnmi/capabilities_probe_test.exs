defmodule ServiceRadar.Gnmi.CapabilitiesProbeTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Gnmi.CapabilitiesProbe

  @params %{
    "pool_id" => "pool-core-01",
    "endpoint" => "192.0.2.10:6030",
    "device_uid" => "sr:synthetic-router-01"
  }

  test "returns and caches positive and negative collector replies without a second scan" do
    supported = %{
      supported: true,
      has_proto: true,
      openconfig_interfaces_supported: true,
      supported_models: [%{"name" => "openconfig-interfaces", "version" => "3.0.0"}],
      gnmi_version: "0.10.0",
      latency_ms: 18,
      error_code: nil,
      error_detail: nil
    }

    unsupported = %{
      supported: false,
      has_proto: false,
      openconfig_interfaces_supported: false,
      supported_models: [],
      gnmi_version: "",
      latency_ms: 29,
      error_code: "rpc_error",
      error_detail: "Capabilities unavailable"
    }

    for report <- [supported, unsupported] do
      assert {:ok, ^report} = probe({:ok, %{body: Jason.encode!(report)}})
      assert_received {:cached, "pool-core-01", "sr:synthetic-router-01", ^report}
      refute_received {:cached, _, _, _}
      refute_received {:published, _, _}
    end
  end

  test "reports one Core scan error on transport failure and leaves the cache alone" do
    assert {:error, :timeout} = probe({:error, :timeout})
    refute_received {:cached, _, _, _}

    assert_received {:published, "events.internal.observability", body}
    refute_received {:published, _, _}

    assert %{
             "category_uid" => 6,
             "class_uid" => 6007,
             "activity_id" => 6,
             "type_uid" => 600_706,
             "log_provider" => "gnmi-capabilities",
             "status_code" => "probe_transport_error",
             "status_detail" => "timeout",
             "unmapped" => %{"pool_id" => "pool-core-01", "endpoint" => "192.0.2.10:6030"}
           } = Jason.decode!(body)
  end

  test "rejects malformed or non-object replies without caching or reporting a completed scan" do
    for body <- ["{", "[]"] do
      assert {:error, :invalid_probe_reply} = probe({:ok, %{body: body}})
      refute_received {:cached, _, _, _}
      refute_received {:published, _, _}
    end
  end

  defp probe(reply) do
    test_pid = self()

    CapabilitiesProbe.probe(@params,
      request: fn subject, payload, _opts ->
        assert subject == "serviceradar.control.gnmi.probe.pool-core-01"

        assert Jason.decode!(payload) ==
                 Map.merge(@params, %{
                   "schema" => "serviceradar.gnmi.capabilities_probe_request.v1",
                   "tls_mode" => "verified_tls"
                 })

        reply
      end,
      cache_capabilities: fn pool, uid, report, _actor ->
        send(test_pid, {:cached, pool, uid, report})
        :ok
      end,
      publish: fn subject, body, _opts ->
        send(test_pid, {:published, subject, body})
        :ok
      end,
      suppress?: fn _ -> false end
    )
  end
end
