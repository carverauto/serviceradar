defmodule ServiceRadar.Edge.NatsLeafConfigGeneratorTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.NatsLeafConfigGenerator

  test "renders exact assignment subject permissions without a broad events grant" do
    config =
      NatsLeafConfigGenerator.render_direct_leaf_authorization([
        %{
          component_id: "addon-ff68b63bec90435e952b24e211067596",
          partition_id: "partition-a",
          # The renderer must ignore any accidental material fields; the leaf
          # bundle receives only the certificate identity and subject scope.
          certificate_pem: "-----BEGIN CERTIFICATE-----secret",
          private_key_pem: "-----BEGIN PRIVATE KEY-----secret",
          scope: %{
            "publish" => [
              "events.otlp.traces.>",
              "events.otlp.metrics.>",
              "logs.otel",
              "$JS.API.STREAM.INFO.events"
            ],
            "subscribe" => ["_INBOX.>", "$JS.ACK.events.>"]
          }
        }
      ])

    assert config =~ "CN=addon-ff68b63bec90435e952b24e211067596.partition-a.serviceradar"
    assert config =~ "events.otlp.traces.>"
    assert config =~ "$JS.ACK.events.>"
    refute config =~ "BEGIN CERTIFICATE"
    refute config =~ "BEGIN PRIVATE KEY"
    refute config =~ "\"events.>\""
    refute config =~ "account_seed"
  end

  test "managed sites use independent JetStream domains" do
    site = %{
      id: "00000000-0000-4000-8000-000000000123",
      name: "Example site",
      slug: "example-site"
    }

    leaf = %{upstream_url: "tls://hub.example.test:7422", local_listen: "0.0.0.0:4222"}

    config =
      NatsLeafConfigGenerator.generate_config(site, leaf, managed_component_id: "example-leaf")

    assert config =~ "domain: edge_00000000000040008000000000000123"
    assert config =~ ~s(account: "EDGE")
    refute config =~ "verify_and_map"

    other =
      NatsLeafConfigGenerator.generate_config(
        %{site | id: "00000000-0000-4000-8000-000000000124"},
        leaf,
        managed_component_id: "example-other-leaf"
      )

    assert other =~ "domain: edge_00000000000040008000000000000124"
    refute other =~ "domain: edge_00000000000040008000000000000123"
  end

  @tag :tmp_dir
  test "the packaged broker loads managed authorization relative to its config file", %{
    tmp_dir: root
  } do
    site = %{
      id: "00000000-0000-4000-8000-000000000125",
      name: "Example site",
      slug: "example-site"
    }

    leaf = %{upstream_url: "tls://hub.example.com:7422", local_listen: "0.0.0.0:4222"}
    config_dir = Path.join(root, "etc/nats")
    component_dir = Path.join(root, "etc/serviceradar/managed-components/example-leaf")
    File.mkdir_p!(config_dir)

    %{cert: der, key: key} =
      :public_key.pkix_test_root_cert(~c"example-leaf", key: {:namedCurve, :secp256r1})

    certificate = :public_key.pem_encode([{:Certificate, der, :not_encrypted}])
    private_key = :public_key.pem_encode([:public_key.pem_entry_encode(elem(key, 0), key)])

    for role <- ["local_server", "upstream_client"] do
      directory = Path.join([component_dir, "current", role])
      File.mkdir_p!(directory)
      File.write!(Path.join(directory, "component.pem"), certificate)
      File.write!(Path.join(directory, "component-key.pem"), private_key)
      File.write!(Path.join(directory, "root.pem"), certificate)
    end

    include_path = Path.join(component_dir, "local-auth.conf")
    File.write!(include_path, "accounts { EDGE { jetstream: enabled } }\n")

    # Relocate the package's absolute file paths into the disposable filesystem.
    # Leave relative paths intact so the broker owns include resolution.
    config =
      site
      |> NatsLeafConfigGenerator.generate_config(leaf, managed_component_id: "example-leaf")
      |> String.replace("/etc/", Path.join(root, "etc") <> "/")
      |> String.replace("/var/", Path.join(root, "var") <> "/")

    config_path = Path.join(config_dir, "nats-server.conf")
    File.write!(config_path, config)

    [broker] =
      Path.wildcard(Path.join(System.fetch_env!("TEST_TMPDIR"), "external/*/nats-server"))

    {output, status} =
      System.cmd(broker, ["-t", "-c", config_path], stderr_to_stdout: true, cd: root)

    assert status == 0, output

    File.rm!(include_path)

    {output, status} =
      System.cmd(broker, ["-t", "-c", config_path], stderr_to_stdout: true, cd: root)

    assert status != 0
    assert output =~ "local-auth.conf"
  end

  describe "client_url/1" do
    test "a wildcard bind becomes the loopback TLS URL collectors dial" do
      assert NatsLeafConfigGenerator.client_url("0.0.0.0:4222") == "tls://127.0.0.1:4222"
      assert NatsLeafConfigGenerator.client_url("*:4222") == "tls://127.0.0.1:4222"
      assert NatsLeafConfigGenerator.client_url("[::]:4222") == "tls://[::1]:4222"
    end

    test "a specific listen address keeps its host" do
      assert NatsLeafConfigGenerator.client_url("192.0.2.10:4222") == "tls://192.0.2.10:4222"
      assert NatsLeafConfigGenerator.client_url("tls://127.0.0.1:4222") == "tls://127.0.0.1:4222"
    end

    test "a missing listen address defaults to loopback" do
      assert NatsLeafConfigGenerator.client_url(nil) == "tls://127.0.0.1:4222"
      assert NatsLeafConfigGenerator.client_url("  ") == "tls://127.0.0.1:4222"
    end
  end

  describe "edge-site leaf bundle templates" do
    @site %{name: "NYC Office", slug: "nyc-office", nats_leaf_url: "tls://10.0.1.50:4222"}
    @leaf %{upstream_url: "tls://acme.nats.serviceradar.cloud:7422", local_listen: "0.0.0.0:4222"}

    test "the leaf remote dials the leaf server's upstream URL" do
      config = NatsLeafConfigGenerator.generate_config(@site, @leaf)

      assert config =~ ~s(url: "tls://acme.nats.serviceradar.cloud:7422")
      assert config =~ ~s(cert_file: "/etc/nats/certs/nats-leaf.pem")
    end

    test "references account creds only when the bundle ships them" do
      refute NatsLeafConfigGenerator.generate_config(@site, @leaf) =~ "credentials:"

      assert NatsLeafConfigGenerator.generate_config(@site, @leaf, with_credentials: true) =~
               ~s(credentials: "/etc/nats/creds/account.creds")
    end

    test "setup script manages the serviceradar-nats unit with packaged ownership" do
      script = NatsLeafConfigGenerator.generate_setup_script(@site)

      assert script =~ "UNIT=serviceradar-nats"
      assert script =~ ~s(systemctl restart "$UNIT")
      refute script =~ "nats-server.service"
      refute script =~ "systemctl enable nats-server"
      assert script =~ "-o nats -g serviceradar"
      refute script =~ "nats:nats"
      assert script =~ "nats-server -c nats/nats-leaf.conf -t"
      refute script =~ "account.creds"

      assert NatsLeafConfigGenerator.generate_setup_script(@site, with_credentials: true) =~
               "creds/account.creds /etc/nats/creds/account.creds"
    end

    test "setup script is valid bash" do
      path = Path.join(System.tmp_dir!(), "leaf-setup-#{System.unique_integer([:positive])}.sh")

      File.write!(
        path,
        NatsLeafConfigGenerator.generate_setup_script(@site, with_credentials: true)
      )

      on_exit(fn -> File.rm(path) end)

      assert {_, 0} = System.cmd("bash", ["-n", path], stderr_to_stdout: true)
    end
  end

  describe "native MQTT listener on edge leaf" do
    @site %{
      id: "00000000-0000-4000-8000-000000000199",
      name: "Site Alpha",
      slug: "site-alpha"
    }
    @leaf %{upstream_url: "tls://hub.example.test:7422", local_listen: "0.0.0.0:4222"}

    test "omits mqtt block by default" do
      config = NatsLeafConfigGenerator.generate_config(@site, @leaf)
      refute config =~ "mqtt {"
    end

    test "renders TLS MQTT listener on port 8883 with bounded max_payload when enabled" do
      config =
        NatsLeafConfigGenerator.generate_config(@site, @leaf, mqtt: %{enabled: true})

      assert config =~ "max_payload: 65536"
      assert config =~ "mqtt {"
      assert config =~ "port: 8883"
      assert config =~ ~s(cert_file: "/etc/nats/certs/nats-server.pem")
      assert config =~ "verify: false"
    end

    test "renders mTLS verification when verify is true" do
      config =
        NatsLeafConfigGenerator.generate_config(@site, @leaf,
          mqtt: %{enabled: true, verify: true}
        )

      assert config =~ "verify: true"
      assert config =~ "verify_and_map: true"
    end

    test "refuses plaintext MQTT without explicit allow_insecure_plaintext" do
      assert_raise ArgumentError, ~r/allow_insecure_plaintext/, fn ->
        NatsLeafConfigGenerator.generate_config(@site, @leaf, mqtt: %{enabled: true, tls: false})
      end
    end

    test "allows plaintext MQTT only when allow_insecure_plaintext is explicitly true" do
      config =
        NatsLeafConfigGenerator.generate_config(@site, @leaf,
          mqtt: %{enabled: true, port: 1883, tls: false, allow_insecure_plaintext: true}
        )

      assert config =~ "port: 1883"
      [_, after_mqtt] = String.split(config, "mqtt {", parts: 2)
      [mqtt_section, _] = String.split(after_mqtt, "leafnodes {", parts: 2)
      refute mqtt_section =~ "tls {"
    end
  end
end
