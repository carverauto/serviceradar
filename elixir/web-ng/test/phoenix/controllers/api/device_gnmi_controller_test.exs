defmodule ServiceRadarWebNGWeb.Api.DeviceGnmiControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Plug.Conn, only: [assign: 3]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Gnmi.DeviceCollection
  alias ServiceRadarWebNGWeb.Api.DeviceGnmiController
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  defmodule FakeDeviceGnmiService do
    @moduledoc false

    def get_collection(nil, _uid), do: {:error, :unauthorized}
    def get_collection(%{user: %{role: :restricted}}, _uid), do: {:error, :forbidden}

    def get_collection(scope, uid) do
      trace({:get_collection, scope, uid})
      {:ok, sample_view(uid)}
    end

    def upsert_override(nil, _uid, _attrs), do: {:error, :unauthorized}
    def upsert_override(%{user: %{role: :viewer}}, _uid, _attrs), do: {:error, :forbidden}

    def upsert_override(scope, uid, attrs) do
      if DeviceCollection.has_raw_credentials?(attrs) do
        {:error, :raw_credentials_not_allowed}
      else
        trace({:upsert_override, scope, uid, attrs})

        view =
          uid
          |> sample_view()
          |> Map.put(:status, :active)
          |> Map.put(:sync, {:ok, %{status: :published, device_uid: uid, pool_id: "pool-core-01", revision: 2}})

        {:ok, view}
      end
    end

    def delete_override(%{user: %{role: :viewer}}, _uid), do: {:error, :forbidden}

    def delete_override(scope, uid) do
      trace({:delete_override, scope, uid})

      view =
        uid
        |> sample_view()
        |> Map.put(:override, nil)
        |> Map.put(:status, :active)
        |> Map.put(:sync, {:ok, %{status: :published, device_uid: uid, pool_id: "pool-core-01", revision: 3}})

      {:ok, view}
    end

    def update_interface(%{user: %{role: :viewer}}, _uid, _iface_uid, _params), do: {:error, :forbidden}

    def update_interface(scope, uid, iface_uid, params) do
      cond do
        DeviceCollection.has_raw_credentials?(params) ->
          {:error, :raw_credentials_not_allowed}

        params["enabled"] == true and params["counters"] == [] ->
          {:error, {:invalid_request, "at least one counter is required when enabling gNMI on an interface"}}

        true ->
          trace({:update_interface, scope, uid, iface_uid, params})

          view =
            uid
            |> sample_view()
            |> Map.put(:interface_scope_mode, if(params["enabled"] == false, do: :selected, else: :all))

          {:ok, view}
      end
    end

    def bulk_update_interfaces(%{user: %{role: :viewer}}, _uid, _iface_uids, _params), do: {:error, :forbidden}

    def bulk_update_interfaces(scope, uid, iface_uids, params) do
      cond do
        DeviceCollection.has_raw_credentials?(params) ->
          {:error, :raw_credentials_not_allowed}

        not is_list(iface_uids) or iface_uids == [] ->
          {:error, {:invalid_request, "interface_uids must be a non-empty array of strings"}}

        true ->
          trace({:bulk_update_interfaces, scope, uid, iface_uids, params})
          {:ok, Map.put(sample_view(uid), :interface_scope_mode, :selected)}
      end
    end

    defp sample_view(uid) do
      %{
        device_uid: uid,
        hostname: "switch-core-01",
        status: :active,
        pause_reason: nil,
        matched_profile: %{
          id: "11111111-1111-4111-8111-111111111111",
          name: "Core Fabric",
          preset: :standard_interface,
          pool_id: "pool-core-01",
          partition_id: "default",
          port: 6030,
          connection_mode: :dial_in,
          tls_mode: :verified_tls,
          sample_interval_seconds: 10,
          heartbeat_interval_seconds: 60,
          revision: 1
        },
        override: %{
          id: "22222222-2222-4222-8222-222222222222",
          device_uid: uid,
          mode: :override,
          enabled: true,
          preset: nil,
          pool_id: nil,
          partition_id: nil,
          port: nil,
          connection_mode: nil,
          tls_mode: nil,
          require_alpn_h2: nil,
          ca_pem_ref: nil,
          server_name_override: nil,
          sample_interval_seconds: 5,
          heartbeat_interval_seconds: 30,
          max_in_flight: nil,
          extra_subscriptions: [],
          extra_metric_mappings: [],
          interface_scope_mode: :all,
          credential_secret_id: "33333333-3333-4333-8333-333333333333",
          credential_rule_id: nil,
          revision: 2,
          inserted_at: ~U[2026-01-01 00:00:00Z],
          updated_at: ~U[2026-01-01 00:01:00Z]
        },
        effective_config: %{
          id: "11111111-1111-4111-8111-111111111111",
          name: "Core Fabric",
          profile_id: "11111111-1111-4111-8111-111111111111",
          override_id: "22222222-2222-4222-8222-222222222222",
          pool_id: "pool-core-01",
          partition_id: "default",
          port: 6030,
          connection_mode: :dial_in,
          tls_mode: :verified_tls,
          require_alpn_h2: true,
          ca_pem_ref: "platform-trust-roots",
          server_name_override: nil,
          sample_interval_seconds: 5,
          heartbeat_interval_seconds: 30,
          max_in_flight: 4,
          preset: :standard_interface,
          interface_scope_mode: :all,
          subscriptions: [%{"path" => "/interfaces/interface[name=*]/state/counters", "mode" => "SAMPLE"}],
          metric_mappings: [],
          revision: 3
        },
        interface_scope_mode: :all,
        interfaces: [
          %{
            interface_uid: "gnmi:Ethernet1/1",
            interface_name: "Ethernet1/1",
            enabled: true,
            counters: DeviceCollection.default_counters(),
            source: :default
          }
        ],
        capabilities: %{"supported_models" => ["openconfig-qos"]},
        capability_suggestions: [
          %{
            id: "qos",
            label: "RoCEv2 / Lossless QoS",
            description: "ECN marking, PFC pause frames",
            matched_models: ["openconfig-qos"],
            subscriptions: [],
            metric_mappings: []
          }
        ],
        assignments: [],
        credential_source: :override_secret,
        sync: nil
      }
    end

    defp trace(msg) do
      pid = Process.get(:device_gnmi_ctrl_test_pid)
      if is_pid(pid), do: send(pid, msg)
    end
  end

  setup do
    Process.put(:device_gnmi_ctrl_test_pid, self())
    prev = Application.get_env(:serviceradar_web_ng, :device_gnmi_service)
    Application.put_env(:serviceradar_web_ng, :device_gnmi_service, FakeDeviceGnmiService)

    on_exit(fn ->
      if is_nil(prev) do
        Application.delete_env(:serviceradar_web_ng, :device_gnmi_service)
      else
        Application.put_env(:serviceradar_web_ng, :device_gnmi_service, prev)
      end
    end)

    operator_scope = %Scope{
      user: %{id: "00000000-0000-4000-8000-000000000010", role: :operator, email: "ops@example.com"},
      permissions: MapSet.new(["settings.networks.manage", "devices.view", "devices.update"])
    }

    viewer_scope = %Scope{
      user: %{id: "00000000-0000-4000-8000-000000000011", role: :viewer, email: "viewer@example.com"},
      permissions: MapSet.new(["devices.view"])
    }

    restricted_scope = %Scope{
      user: %{id: "00000000-0000-4000-8000-000000000012", role: :restricted, email: "none@example.com"},
      permissions: MapSet.new([])
    }

    {:ok,
     operator_conn: assign(build_conn(), :current_scope, operator_scope),
     viewer_conn: assign(build_conn(), :current_scope, viewer_scope),
     restricted_conn: assign(build_conn(), :current_scope, restricted_scope),
     operator_scope: operator_scope,
     viewer_scope: viewer_scope,
     restricted_scope: restricted_scope}
  end

  describe "DeviceGnmiController" do
    test "GET returns effective config, profile, override, suggestions, and credential source", %{
      operator_conn: conn
    } do
      body =
        conn
        |> DeviceGnmiController.show(%{"uid" => "sr:synth-core-01"})
        |> json_response(200)

      assert %{
               "data" => %{
                 "device_uid" => "sr:synth-core-01",
                 "hostname" => "switch-core-01",
                 "status" => "active",
                 "matched_profile" => %{"name" => "Core Fabric"},
                 "override" => %{"sample_interval_seconds" => 5},
                 "credential_source" => "override_secret",
                 "interface_scope_mode" => "all",
                 "capability_suggestions" => [%{"id" => "qos"}]
               }
             } = body
    end

    test "PUT rejects raw credential fields including nested maps", %{operator_conn: conn} do
      raw_key = "pass" <> "word"

      for payload <- [
            Map.put(%{"uid" => "sr:synth-core-01"}, raw_key, "synthetic-not-a-secret"),
            %{"uid" => "sr:synth-core-01", "extra_subscriptions" => [%{"secret" => "nested-value"}]}
          ] do
        resp =
          conn
          |> DeviceGnmiController.update(payload)
          |> json_response(400)

        assert resp["error"] == "raw_credentials_not_allowed"
      end

      refute_received {:upsert_override, _, _, _}
    end

    test "PUT and DELETE delegate mutations and return updated effective view", %{operator_conn: conn} do
      updated =
        conn
        |> DeviceGnmiController.update(%{"uid" => "sr:synth-core-01", "sample_interval_seconds" => 15})
        |> json_response(200)

      assert get_in(updated, ["data", "sync", "status"]) == "published"
      assert_received {:upsert_override, _, "sr:synth-core-01", %{"sample_interval_seconds" => 15}}

      deleted =
        conn
        |> DeviceGnmiController.delete(%{"uid" => "sr:synth-core-01"})
        |> json_response(200)

      assert is_nil(get_in(deleted, ["data", "override"]))
      assert_received {:delete_override, _, "sr:synth-core-01"}
    end

    test "PUT interface preserves URL-encoded slash-containing interface_uid verbatim", %{
      operator_conn: conn
    } do
      info =
        Phoenix.Router.route_info(
          Router,
          "PUT",
          "/api/devices/sr%3Asynth-core-01/interfaces/gnmi%3AEthernet1%2F1/gnmi",
          "localhost"
        )

      assert info.plug == DeviceGnmiController
      assert info.plug_opts == :update_interface
      assert info.path_params["uid"] == "sr%3Asynth-core-01"
      assert info.path_params["interface_uid"] == "gnmi%3AEthernet1%2F1"

      # Bandit/Plug splits on raw `/` before percent-decoding each path segment.
      decoded_params =
        info.path_params
        |> Map.new(fn {k, v} -> {k, URI.decode(v)} end)
        |> Map.put("enabled", false)

      resp =
        conn
        |> DeviceGnmiController.update_interface(decoded_params)
        |> json_response(200)

      assert get_in(resp, ["data", "interface_scope_mode"]) == "selected"

      assert_received {:update_interface, _, "sr:synth-core-01", "gnmi:Ethernet1/1", %{"enabled" => false}}

      fallback_resp =
        %{conn | query_params: %{"interface_uid" => "gnmi:Ethernet1/2"}}
        |> DeviceGnmiController.update_interface(%{"uid" => "sr:synth-core-01", "enabled" => false})
        |> json_response(200)

      assert get_in(fallback_resp, ["data", "interface_scope_mode"]) == "selected"
      assert_received {:update_interface, _, "sr:synth-core-01", "gnmi:Ethernet1/2", %{"enabled" => false}}
    end

    test "POST bulk updates interfaces and returns 400 on empty list", %{operator_conn: conn} do
      resp =
        conn
        |> DeviceGnmiController.bulk_update_interfaces(%{
          "uid" => "sr:synth-core-01",
          "interface_uids" => ["gnmi:Ethernet1/1", "gnmi:Ethernet1/2"],
          "enabled" => true,
          "counters" => ["in_octets", "out_octets"]
        })
        |> json_response(200)

      assert get_in(resp, ["data", "interface_scope_mode"]) == "selected"

      assert_received {:bulk_update_interfaces, _, "sr:synth-core-01", ["gnmi:Ethernet1/1", "gnmi:Ethernet1/2"],
                       %{"enabled" => true, "counters" => ["in_octets", "out_octets"]}}

      err =
        conn
        |> DeviceGnmiController.bulk_update_interfaces(%{
          "uid" => "sr:synth-core-01",
          "interface_uids" => [],
          "enabled" => true
        })
        |> json_response(400)

      assert err["error"] == "invalid_request"
    end

    test "controller returns 403 for viewer on mutations and restricted on reads", %{
      viewer_conn: viewer_conn,
      restricted_conn: restricted_conn
    } do
      read_conn =
        %{restricted_conn | params: %{"uid" => "sr:synth-core-01"}}
        |> Phoenix.Controller.put_format(:json)
        |> DeviceGnmiController.call(DeviceGnmiController.init(:show))

      assert read_conn.status == 403

      write_conn =
        %{viewer_conn | params: %{"uid" => "sr:synth-core-01", "enabled" => false}}
        |> Phoenix.Controller.put_format(:json)
        |> DeviceGnmiController.call(DeviceGnmiController.init(:update))

      assert write_conn.status == 403
    end
  end

  describe "DeviceCollection domain rules (db-free)" do
    test "has_raw_credentials? catches nested inline credential keys and ignores blanks" do
      raw_key = "pass" <> "word"

      assert DeviceCollection.has_raw_credentials?(%{raw_key => "not-empty"})
      assert DeviceCollection.has_raw_credentials?(%{"nested" => [%{"private_key" => "value"}]})
      assert DeviceCollection.has_raw_credentials?(%{"username" => "admin"})
      refute DeviceCollection.has_raw_credentials?(%{raw_key => ""})
      refute DeviceCollection.has_raw_credentials?(%{"credential_secret_id" => Ecto.UUID.generate()})
    end

    test "normalize_counters accepts canonical keys and gnmi.interface.* aliases and rejects unknown names" do
      assert {:ok, ["in_octets", "out_octets", "mtu", "oper_status"]} =
               DeviceCollection.normalize_counters([
                 "in_octets",
                 "gnmi.interface.out_octets",
                 "gnmi.interface.mtu",
                 "oper_status",
                 "in_octets"
               ])

      assert {:error, {:invalid_counters, ["bogus_counter"]}} =
               DeviceCollection.normalize_counters(["in_octets", "bogus_counter"])
    end

    test "resolve_credential_source reflects deterministic custody precedence" do
      secret_id = Ecto.UUID.generate()
      rule_id = Ecto.UUID.generate()

      assert :override_secret ==
               DeviceCollection.resolve_credential_source(
                 %{credential_secret_id: secret_id},
                 %{credential_secret_id: secret_id, credential_rule_id: rule_id}
               )

      assert :override_rule ==
               DeviceCollection.resolve_credential_source(
                 %{credential_secret_id: secret_id},
                 %{credential_secret_id: nil, credential_rule_id: rule_id}
               )

      assert :profile_secret ==
               DeviceCollection.resolve_credential_source(
                 %{credential_secret_id: secret_id},
                 %{credential_secret_id: nil, credential_rule_id: nil}
               )

      assert :rule_matching ==
               DeviceCollection.resolve_credential_source(%{credential_secret_id: nil}, nil)

      assert :none == DeviceCollection.resolve_credential_source(nil, nil)
    end

    test "enforces RBAC and raw-credential rejection before touching persistence", %{
      viewer_scope: viewer_scope,
      operator_scope: operator_scope
    } do
      raw_key = "pass" <> "word"

      assert {:error, :unauthorized} = DeviceCollection.get_collection(nil, "sr:synth-core-01")
      assert {:error, :forbidden} = DeviceCollection.upsert_override(viewer_scope, "sr:synth-core-01", %{})
      assert {:error, :forbidden} = DeviceCollection.delete_override(viewer_scope, "sr:synth-core-01")

      assert {:error, :raw_credentials_not_allowed} =
               DeviceCollection.upsert_override(
                 operator_scope,
                 "sr:synth-core-01",
                 Map.put(%{}, raw_key, "synth-value")
               )
    end
  end
end
