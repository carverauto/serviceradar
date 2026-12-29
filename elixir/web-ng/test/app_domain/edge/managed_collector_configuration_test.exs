defmodule ServiceRadarWebNG.Edge.ManagedCollectorConfigurationTest do
  use ExUnit.Case, async: true

  import ServiceRadarWebNG.CollectorBundleHelpers, only: [install_bundle: 2, installed_path: 2, parse_toml!: 1]

  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.ManagedComponentNatsPermissions
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator

  @moduletag :db_free

  test "managed transport uses fixed current certificate paths and signed policy, without private material" do
    component = %{component_id: "example-collector", component_type: "flow-collector", partition_id: "example-partition"}
    package = %CollectorPackage{id: "3a000000-0000-4000-8000-000000000001", collector_type: :sflow, config_overrides: %{}}

    config =
      package
      |> CollectorBundleGenerator.managed_configuration(component, %{version: 1})
      |> Map.fetch!("flow-collector.json")
      |> Jason.decode!()

    assert config["listeners"] == [
             %{"protocol" => "sflow", "listen_addr" => "0.0.0.0:6343", "subject" => "flows.raw.sflow"}
           ]

    assert config["security"]["tls"]["cert_file"] ==
             "/etc/serviceradar/managed-components/example-collector/current/client/component.pem"

    assert config["security"]["cert_policy_local_leaf_file"] ==
             "/etc/serviceradar/managed-components/example-collector/local-leaf.json"

    assert config["security"]["cert_policy_file"] == "/etc/serviceradar/managed-components/policy.json"
    refute Map.has_key?(config, "nats_creds_file")

    component = %{component | component_type: "log-collector"}
    package = %{package | collector_type: :otel}
    files = CollectorBundleGenerator.managed_configuration(package, component, nil)
    launcher = parse_toml!(files["log-collector.toml"])
    flowgger = parse_toml!(files["flowgger.toml"])
    otel = parse_toml!(files["otel.toml"])

    assert launcher["otel"]["enabled"] == true
    assert launcher["flowgger"]["enabled"] == false
    assert Enum.sort(Map.keys(launcher)) == ["flowgger", "health", "otel"]

    root = "/etc/serviceradar/managed-components/example-collector/current/client"

    tls = %{
      "cert_file" => "#{root}/component.pem",
      "key_file" => "#{root}/component-key.pem",
      "ca_file" => "#{root}/root.pem",
      "cert_policy_file" => "/etc/serviceradar/managed-components/policy.json"
    }

    out = flowgger["output"]
    assert out["nats_subject"] == "logs.normalized.syslog"
    assert out["nats_tls_cert"] == tls["cert_file"]
    assert out["nats_tls_key"] == tls["key_file"]
    assert out["nats_tls_ca_file"] == tls["ca_file"]
    assert out["nats_cert_policy_file"] == tls["cert_policy_file"]
    refute Map.has_key?(out, "nats_creds_file")
    refute Map.has_key?(out, "nats_cert_policy_local_leaf_file")

    assert flowgger["grpc"] == Map.merge(tls, %{"listen_addr" => "127.0.0.1:50044", "mode" => "mtls"})
    assert otel["nats"]["tls"] == tls
    assert otel["grpc_tls"] == tls
    refute Map.has_key?(otel["nats"], "creds_file")
  end

  test "a downloaded syslog bundle publishes to its leaf and fetches rules from the hub" do
    package = %CollectorPackage{
      id: "00000000-0000-4000-8000-000000000052",
      collector_type: :flowgger,
      site: "example",
      edge_site_id: "00000000-0000-4000-8000-000000000051",
      config_overrides: %{}
    }

    url = "tls://leaf.example.org:4222"
    assert {:ok, bytes} = CollectorBundleGenerator.create_tarball(package, "example-creds", nil, nats_url: url)
    assert {:ok, files} = :erl_tar.extract({:binary, bytes}, [:compressed, :memory])

    configs =
      for {path, data} <- files,
          name = Path.basename(to_string(path)),
          String.ends_with?(name, ".toml"),
          into: %{},
          do: {name, parse_toml!(data)}

    out = configs["flowgger.toml"]["output"]
    assert out["nats_domain"] == "edge_00000000000040008000000000000051"
    assert out["nats_subject"] == "logs.normalized.syslog"
    assert out["nats_url"] == url
    launcher = configs["log-collector.toml"]
    assert launcher["flowgger"]["enabled"]
    refute launcher["otel"]["enabled"]
    rules = launcher["rules"]["nats"]
    assert rules["domain"] == "hub"
    assert rules["url"] == url
    assert rules["creds_file"] == out["nats_creds_file"]
    assert rules["tls"]["key_file"] == out["nats_tls_key"]
    assert rules["tls"]["ca_file"] == out["nats_tls_ca_file"]
    assert rules["tls"]["cert_file"] == out["nats_tls_cert"]
  end

  test "managed edge syslog log-collector configures hub rules bucket and TLS" do
    component = %{
      component_id: "example-collector",
      component_type: "log-collector",
      partition_id: "example-partition",
      edge_site_id: "11111111-2222-3333-4444-555555555555"
    }

    package = %CollectorPackage{
      id: "3a000000-0000-4000-8000-000000000005",
      collector_type: :flowgger,
      config_overrides: %{}
    }

    files = CollectorBundleGenerator.managed_configuration(package, component, %{version: 1})
    launcher = parse_toml!(files["log-collector.toml"])

    assert launcher["flowgger"]["enabled"] == true
    assert launcher["otel"]["enabled"] == false
    assert launcher["rules"]["stream_name"] == "events"
    assert launcher["rules"]["subject"] == "logs.syslog"
    assert launcher["rules"]["nats"]["domain"] == "hub"
    assert launcher["rules"]["nats"]["bucket"] == "serviceradar-zen-rules"

    assert launcher["rules"]["nats"]["tls"] == %{
             "cert_file" => "/etc/serviceradar/managed-components/example-collector/current/client/component.pem",
             "key_file" => "/etc/serviceradar/managed-components/example-collector/current/client/component-key.pem",
             "ca_file" => "/etc/serviceradar/managed-components/example-collector/current/client/root.pem",
             "cert_policy_file" => "/etc/serviceradar/managed-components/policy.json",
             "cert_policy_local_leaf_file" => "/etc/serviceradar/managed-components/example-collector/local-leaf.json"
           }

    unbound_launcher =
      package
      |> CollectorBundleGenerator.managed_configuration(%{component | edge_site_id: nil}, nil)
      |> Map.fetch!("log-collector.toml")
      |> parse_toml!()

    assert unbound_launcher["rules"]["subject"] == "logs.syslog"
    assert unbound_launcher["rules"]["nats"]["bucket"] == "serviceradar-zen-rules"
    refute Map.has_key?(unbound_launcher["rules"]["nats"], "domain")
    tls = unbound_launcher["rules"]["nats"]["tls"]
    assert tls["cert_policy_file"] == "/etc/serviceradar/managed-components/policy.json"
    refute Map.has_key?(tls, "cert_policy_local_leaf_file")
  end

  test "managed otel domain is on the nats table the collector deserializes" do
    component = %{
      component_id: "example-collector",
      component_type: "log-collector",
      partition_id: "example-partition",
      edge_site_id: "11111111-2222-3333-4444-555555555555"
    }

    package = %CollectorPackage{id: "3a000000-0000-4000-8000-000000000004", collector_type: :otel, config_overrides: %{}}

    otel =
      package
      |> CollectorBundleGenerator.managed_configuration(component, %{})
      |> Map.fetch!("otel.toml")
      |> parse_toml!()

    assert otel["nats"]["domain"] == "edge_11111111222233334444555555555555"
    refute Map.has_key?(otel["nats"]["tls"], "domain")

    assert otel["nats"]["tls"]["cert_file"] ==
             "/etc/serviceradar/managed-components/example-collector/current/client/component.pem"

    assert otel["nats"]["tls"]["cert_policy_file"] == "/etc/serviceradar/managed-components/policy.json"
  end

  test "every managed collector selects its site's JetStream domain" do
    component = %{
      component_id: "example-component",
      component_type: "log-collector",
      partition_id: "example-partition",
      edge_site_id: "00000000-0000-4000-8000-000000000123"
    }

    package = %CollectorPackage{id: "3a000000-0000-4000-8000-000000000003", collector_type: :otel, config_overrides: %{}}
    files = CollectorBundleGenerator.managed_configuration(package, component, nil)
    flowgger = parse_toml!(files["flowgger.toml"])
    otel = parse_toml!(files["otel.toml"])
    assert flowgger["output"]["nats_domain"] == "edge_00000000000040008000000000000123"
    assert otel["nats"]["domain"] == "edge_00000000000040008000000000000123"

    for {service, file} <- [
          {"flow-collector", "flow-collector.json"},
          {"trapd", "trapd.json"},
          {"bmp-collector", "bmp-collector.json"}
        ] do
      config =
        package
        |> CollectorBundleGenerator.managed_configuration(%{component | component_type: service}, nil)
        |> Map.fetch!(file)
        |> Jason.decode!()

      assert config["nats_domain"] == "edge_00000000000040008000000000000123"

      if service == "trapd" do
        assert config["partition"] == component.partition_id
        assert Map.take(config, ["subject", "stream_name", "stream_replicas", "output_format"]) == %{}
      end

      unbound =
        package
        |> CollectorBundleGenerator.managed_configuration(
          %{component | component_type: service, edge_site_id: nil},
          nil
        )
        |> Map.fetch!(file)
        |> Jason.decode!()

      refute Map.has_key?(unbound, "nats_domain")
    end
  end

  test "downloaded NetFlow and sFlow bundles configure only their own binary listener and stream" do
    site = "00000000-0000-4000-8000-000000000042"
    domain = "edge_00000000000040008000000000000042"
    url = "tls://leaf.example.org:4222"

    for {type, addr} <- [netflow: "0.0.0.0:2055", sflow: "0.0.0.0:6343"] do
      package = %CollectorPackage{
        id: "00000000-0000-4000-8000-000000000072",
        collector_type: type,
        edge_site_id: site,
        site: "example-partition",
        config_overrides: %{}
      }

      assert {:ok, bytes} = CollectorBundleGenerator.create_tarball(package, "example-creds", nil, nats_url: url)

      assert {:error, {status, _output, failed_dir}} =
               install_bundle(bytes, service: "serviceradar-flow-collector", host_certs: false)

      assert status != 0
      refute File.exists?(Path.join(failed_dir, "flow-collector.json"))

      assert {:ok, installed} = install_bundle(bytes, service: "serviceradar-flow-collector", host_certs: true)
      config = installed |> Path.join("flow-collector.json") |> File.read!() |> Jason.decode!()

      assert config["nats_url"] == url
      assert config["nats_domain"] == domain
      assert config["stream_name"] == "flows"
      assert config["partition"] == "example-partition"
      assert config["security"]["mode"] == "mtls"
      assert config["security"]["tls"]["cert_file"] == "/etc/serviceradar/certs/collector.pem"
      assert config["security"]["tls"]["key_file"] == "/etc/serviceradar/certs/collector-key.pem"
      assert config["security"]["tls"]["ca_file"] == "/etc/serviceradar/certs/ca-chain.pem"
      assert config["nats_creds_file"] == Path.join(installed, "creds/nats-collector.creds")
      assert File.read!(Path.join(installed, "creds/nats-collector.creds")) == "example-creds"

      for path <- Map.values(config["security"]["tls"]) do
        assert File.regular?(installed_path(installed, path))
      end

      assert config["listeners"] == [
               %{"protocol" => to_string(type), "listen_addr" => addr, "subject" => "flows.raw.#{type}"}
             ]

      log = File.read!(Path.join(installed, "systemctl.log"))
      assert log == "list-unit-files\nrestart serviceradar-flow-collector\n"

      assert ManagedComponentNatsPermissions.for_package(package) == %{
               publish_allow: [
                 "flows.raw.#{type}",
                 "$JS.#{domain}.API.STREAM.INFO.events",
                 "$JS.#{domain}.API.STREAM.INFO.flows",
                 "$JS.#{domain}.API.STREAM.CREATE.flows",
                 "$JS.#{domain}.API.STREAM.UPDATE.flows"
               ],
               subscribe_allow: ["_INBOX.>"]
             }
    end
  end

  test "OTLP bundles get only their own subjects and their site's events stream API" do
    site = "00000000-0000-4000-8000-000000000043"

    for {site_id, api} <- [{nil, "$JS.API"}, {site, "$JS.edge_00000000000040008000000000000043.API"}] do
      package = %CollectorPackage{collector_type: :otel, edge_site_id: site_id}

      assert ManagedComponentNatsPermissions.for_package(package) == %{
               publish_allow: [
                 "otel.traces.>",
                 "otel.metrics.>",
                 "logs.otel",
                 "#{api}.STREAM.INFO.events",
                 "#{api}.STREAM.CREATE.events",
                 "#{api}.STREAM.UPDATE.events"
               ],
               subscribe_allow: ["_INBOX.>"]
             }
    end
  end

  test "gnmi collector filename, bundle env, and managed configuration emit NATS KV and mTLS settings" do
    component = %{
      component_id: "gnmi-collector-pool-edge-01",
      component_type: "gnmi-collector",
      partition_id: "example-partition"
    }

    package = %CollectorPackage{
      id: "3a000000-0000-4000-8000-000000000099",
      collector_type: :gnmi,
      site: "example-partition",
      config_overrides: %{"pool_id" => "pool-edge-01"}
    }

    assert CollectorBundleGenerator.Configuration.filename(package) == "gnmi-collector.env"

    rendered = CollectorBundleGenerator.Configuration.render(package, nats_url: "tls://nats.example.com:4222")
    assert rendered =~ "SERVICERADAR_GNMI_POOL_ID=pool-edge-01"
    assert rendered =~ "SERVICERADAR_GNMI_DESIRED_BUCKET=serviceradar-gnmi-desired"

    files = CollectorBundleGenerator.managed_configuration(package, component, %{version: 1})
    assert Map.has_key?(files, "gnmi-collector.env")
    assert Map.has_key?(files, "gnmi-collector.json")

    config = Jason.decode!(files["gnmi-collector.json"])
    assert config["component_type"] == "gnmi-collector"
    assert config["pool_id"] == "pool-edge-01"
    assert config["desired_bucket"] == "serviceradar-gnmi-desired"
    assert config["nats_tls_required"] == true
    assert config["nats_tls_client_cert_path"] =~ "component.pem"
    refute Map.has_key?(config, "nats_creds_file")
    refute files["gnmi-collector.env"] =~ "nats_creds_file"
  end
end
