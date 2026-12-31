defmodule ServiceRadar.Edge.NatsLeafConfigGeneratorTest do
  use ExUnit.Case, async: true

  import ServiceRadar.TestSupport.LeafSettings, only: [leaf_settings: 1]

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

    leaf = %{upstream_url: "tls://hub.example.com:7422", local_listen: "0.0.0.0:4222"}

    config =
      NatsLeafConfigGenerator.generate_config(site, leaf, managed_component_id: "example-leaf")

    assert leaf_settings(config).domain == "edge_00000000000040008000000000000123"
    assert leaf_settings(config).account == "EDGE"
    refute config =~ "verify_and_map"

    other =
      NatsLeafConfigGenerator.generate_config(
        %{site | id: "00000000-0000-4000-8000-000000000124"},
        leaf,
        managed_component_id: "example-other-leaf"
      )

    assert leaf_settings(other).domain == "edge_00000000000040008000000000000124"
    assert leaf_settings(other).account == "EDGE"
  end

  test "unmanaged sites also derive unique domains and deny raw telemetry exports" do
    site = %{
      id: "00000000-0000-4000-8000-000000000234",
      name: "Remote Office",
      slug: "remote-office"
    }

    leaf = %{upstream_url: "tls://hub.example.com:7422", local_listen: "0.0.0.0:4222"}
    config = NatsLeafConfigGenerator.generate_config(site, leaf)

    assert leaf_settings(config).domain == "edge_00000000000040008000000000000234"
    denied = leaf_settings(config).deny_exports

    for subject <- [
          "logs.>",
          "otel.>",
          "flows.raw.>",
          "traps.snmp.>",
          "arancini.>",
          "events.>",
          "metrics.>"
        ] do
      assert subject in denied
    end

    refute Enum.any?(denied, &String.starts_with?(&1, ["$JS.", "_INBOX."]))
  end

  test "a slug cannot replace the site ID" do
    leaf = %{upstream_url: "tls://hub.example.com:7422", local_listen: "0.0.0.0:4222"}

    assert_raise ArgumentError, fn ->
      NatsLeafConfigGenerator.generate_config(%{name: "Lab", slug: "lab-west"}, leaf)
    end

    assert_raise ArgumentError, ~r/unique JetStream domain/, fn ->
      NatsLeafConfigGenerator.generate_config(%{name: "Unnamed", slug: nil}, leaf)
    end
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
    @site %{
      id: "00000000-0000-4000-8000-000000000198",
      name: "NYC Office",
      slug: "nyc-office",
      nats_leaf_url: "tls://192.0.2.50:4222"
    }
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
    @leaf %{upstream_url: "tls://hub.example.com:7422", local_listen: "0.0.0.0:4222"}

    test "omits mqtt block by default" do
      config = NatsLeafConfigGenerator.generate_config(@site, @leaf)
      assert mqtt_block(config) == nil
    end

    test "renders a TLS MQTT listener on 8883 that only admits mapped client certificates" do
      config = NatsLeafConfigGenerator.generate_config(@site, @leaf, mqtt: %{enabled: true})

      assert %{
               "port" => "8883",
               "tls" => %{
                 "cert_file" => ~s("/etc/nats/certs/nats-server.pem"),
                 "key_file" => ~s("/etc/nats/certs/nats-server-key.pem"),
                 "ca_file" => ~s("/etc/nats/certs/ca-chain.pem"),
                 "verify" => "true",
                 "verify_and_map" => "true"
               }
             } == mqtt_block(config)

      refute Enum.any?(String.split(config, "\n"), &String.starts_with?(&1, "max_payload"))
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

      assert %{"port" => "1883"} == mqtt_block(config)
    end
  end

  describe "compile_addon_config/3" do
    @addon_site %{
      id: "00000000-0000-4000-8000-000000000301",
      name: "Edge Site Alpha",
      slug: "edge-site-alpha"
    }
    @addon_leaf %{
      upstream_url: "tls://nats-hub.example.test:7422",
      local_listen: "0.0.0.0:4222"
    }

    test "compiles structured native add-on config with managed TLS paths, local_auth_file, and One-Path denies" do
      assert {:ok, config} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 managed_component_id: "leaf-edge-site-alpha",
                 jetstream_max_memory: "512M",
                 jetstream_max_file: "4G",
                 mqtt: %{enabled: true}
               )

      assert config["server_name"] == "nats-edge-site-alpha"
      assert config["jetstream_domain"] == "edge_00000000000040008000000000000301"
      assert config["store_dir"] == "/var/lib/serviceradar/addons/nats-leaf/jetstream"
      assert config["local_listen"] == "0.0.0.0:4222"
      assert config["monitor_listen"] == "127.0.0.1:8222"
      assert config["upstream_url"] == "tls://nats-hub.example.test:7422"
      assert config["jetstream_max_memory"] == "512M"
      assert config["jetstream_max_file"] == "4G"
      assert config["account"] == "EDGE"

      assert config["local_auth_file"] ==
               "/etc/serviceradar/managed-components/leaf-edge-site-alpha/local-auth.conf"

      assert config["lame_duck_duration"] == "30s"
      assert config["lame_duck_grace_period"] == "5s"
      assert config["debug"] == false
      assert config["verify_and_map"] == false
      assert config["require_hybrid_kex"] == true
      assert "logs.>" in config["deny_exports"]
      assert "metrics.>" in config["deny_exports"]
      refute Map.has_key?(config, "creds_content")
      refute Map.has_key?(config, "creds_file")
      refute Map.has_key?(config, "direct_leaf_identities")

      assert config["local_tls"] == %{
               "cert_file" =>
                 "/etc/serviceradar/managed-components/leaf-edge-site-alpha/current/local_server/component.pem",
               "key_file" =>
                 "/etc/serviceradar/managed-components/leaf-edge-site-alpha/current/local_server/component-key.pem",
               "ca_file" =>
                 "/etc/serviceradar/managed-components/leaf-edge-site-alpha/current/local_server/root.pem"
             }

      assert config["upstream_tls"]["cert_file"] ==
               "/etc/serviceradar/managed-components/leaf-edge-site-alpha/current/upstream_client/component.pem"

      assert config["mqtt"]["port"] == 8883
      assert config["mqtt"]["tls"] == true
    end

    test "supports direct_leaf_identities without local_auth_file and honours explicit local_auth_file override" do
      assert {:ok, direct_cfg} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 direct_leaf_identities: [
                   %{
                     component_id: "addon-synthetic-01",
                     partition_id: "partition-a",
                     certificate_pem: "-----BEGIN CERTIFICATE-----synthetic",
                     private_key_pem: "-----BEGIN PRIVATE KEY-----synthetic",
                     scope: %{
                       "publish" => ["events.otlp.metrics.>"],
                       "subscribe" => ["_INBOX.>"]
                     }
                   }
                 ]
               )

      refute Map.has_key?(direct_cfg, "local_auth_file")
      assert direct_cfg["verify_and_map"] == true
      assert [identity] = direct_cfg["direct_leaf_identities"]
      assert identity["component_id"] == "addon-synthetic-01"
      assert identity["partition_id"] == "partition-a"
      refute Map.has_key?(identity, "certificate_pem")
      refute Map.has_key?(identity, "private_key_pem")

      assert {:ok, override_cfg} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 managed_component_id: "leaf-edge-site-alpha",
                 local_auth_file: "/etc/serviceradar/custom/local-auth.conf"
               )

      assert override_cfg["local_auth_file"] == "/etc/serviceradar/custom/local-auth.conf"
      assert override_cfg["verify_and_map"] == false

      assert {:ok, disabled_cfg} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 managed_component_id: "leaf-edge-site-alpha",
                 local_auth_file: nil,
                 direct_leaf_identities: [
                   %{
                     component_id: "addon-synthetic-01",
                     partition_id: "partition-a",
                     scope: %{"publish" => ["events.>"], "subscribe" => ["_INBOX.>"]}
                   }
                 ]
               )

      refute Map.has_key?(disabled_cfg, "local_auth_file")
      assert disabled_cfg["verify_and_map"] == false
    end

    test "supports inline PEMs and creds_content and redacts secrets cleanly" do
      fake_ca = "SYNTH-CA-PEM"
      fake_cert = "SYNTH-CERT-PEM"
      fake_key = "SYNTH-KEY-PEM"
      fake_creds = "SYNTH-NKEY-CREDS"

      assert {:ok, config} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 creds_content: fake_creds,
                 local_tls: %{ca_pem: fake_ca, cert_pem: fake_cert, key_pem: fake_key},
                 upstream_tls: %{ca_pem: fake_ca, cert_pem: fake_cert, key_pem: fake_key}
               )

      assert config["creds_content"] == fake_creds
      assert config["local_tls"]["key_pem"] == fake_key

      redacted = NatsLeafConfigGenerator.redact_addon_config(config)
      assert redacted["creds_content"] == "[REDACTED]"

      for tls_key <- ["local_tls", "upstream_tls"], field <- ["ca_pem", "cert_pem", "key_pem"] do
        assert redacted[tls_key][field] == "[REDACTED]"
      end

      assert redacted["server_name"] == "nats-edge-site-alpha"
    end

    test "rejects mixed/partial TLS without echoing secret material, invalid limits, and non-loopback monitor" do
      secret_marker = "SYNTHETIC-SECRET-DO-NOT-ECHO"

      assert {:error, {:invalid_local_tls, msg}} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 local_tls: %{
                   cert_file: "/etc/nats/certs/nats-server.pem",
                   key_pem: secret_marker
                 }
               )

      assert msg =~ "mix"
      refute msg =~ secret_marker

      assert {:error, {:invalid_upstream_tls, partial_msg}} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 upstream_tls: %{ca_pem: secret_marker, cert_pem: secret_marker}
               )

      assert partial_msg =~ "key_pem"
      refute partial_msg =~ secret_marker

      assert {:error, {:invalid_jetstream_max_file, _}} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 jetstream_max_file: "0"
               )

      assert {:error, {:invalid_jetstream_max_memory, _}} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 jetstream_max_memory: "unlimited"
               )

      assert {:error, {:invalid_monitor_listen, _}} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 monitor_listen: "0.0.0.0:8222"
               )

      assert {:error, {:missing_site_id, _}} =
               NatsLeafConfigGenerator.compile_addon_config(
                 %{name: "No ID", slug: "no-id"},
                 @addon_leaf
               )

      assert {:error, {:invalid_mqtt, _}} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 mqtt: %{enabled: true, tls: false}
               )

      assert {:error, {:invalid_credentials, _}} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 creds_content: secret_marker,
                 creds_file: "/etc/nats/creds/account.creds"
               )

      assert {:error, {:invalid_lame_duck_duration, _}} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 lame_duck_duration: "15s"
               )

      assert {:error, {:invalid_lame_duck_grace_period, _}} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 lame_duck_duration: "30s",
                 lame_duck_grace_period: "30s"
               )

      assert {:error, {:invalid_local_auth_file, _}} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 managed_component_id: "leaf-edge-site-alpha",
                 direct_leaf_identities: [
                   %{
                     component_id: "addon-synthetic-01",
                     partition_id: "partition-a",
                     scope: %{"publish" => ["events.>"], "subscribe" => ["_INBOX.>"]}
                   }
                 ]
               )

      assert {:error, {:invalid_local_auth_file, _}} =
               NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                 local_auth_file: "/etc/serviceradar/local-auth.conf",
                 direct_leaf_identities: [
                   %{
                     component_id: "addon-synthetic-01",
                     partition_id: "partition-a",
                     scope: %{"publish" => ["events.>"], "subscribe" => ["_INBOX.>"]}
                   }
                 ]
               )

      for bad_path <- [
            "relative/local-auth.conf",
            "/etc/serviceradar/../nats/local-auth.conf",
            "/etc/serviceradar/\"local-auth.conf",
            "/etc/serviceradar/local-auth.conf\n",
            ""
          ] do
        assert {:error, {:invalid_local_auth_file, _}} =
                 NatsLeafConfigGenerator.compile_addon_config(@addon_site, @addon_leaf,
                   local_auth_file: bad_path
                 )
      end
    end
  end

  # Reads the top-level `mqtt { ... }` block of a generated NATS config into a
  # nested map of `key => value` strings, so assertions bind to that listener.
  defp mqtt_block(config) do
    lines =
      config
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))

    case Enum.drop_while(lines, &(&1 != "mqtt {")) do
      ["mqtt {" | rest] ->
        {block, _rest} = parse_block(rest, %{})
        block

      [] ->
        nil
    end
  end

  defp parse_block(["}" | rest], acc), do: {acc, rest}

  defp parse_block([line | rest], acc) do
    case Regex.run(~r/\A([a-z_]+)\s*\{\z/, line) do
      [_, key] ->
        {child, rest} = parse_block(rest, %{})
        parse_block(rest, Map.put(acc, key, child))

      nil ->
        [key, value] = String.split(line, ":", parts: 2)
        parse_block(rest, Map.put(acc, String.trim(key), String.trim(value)))
    end
  end
end
