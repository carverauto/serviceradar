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
    @site %{id: "00000000-0000-4000-8000-000000000198", name: "NYC Office", slug: "nyc-office", nats_leaf_url: "tls://192.0.2.50:4222"}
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

  defp leaf_settings(config) do
    {[], fields} =
      config
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reduce({[], %{}}, fn line, {path, acc} ->
        case {path, line} do
          {_, "#" <> _} -> {path, acc}
          {["jetstream"], "domain:" <> value} -> {path, Map.put(acc, :domain, String.trim(value))}
          {["", "remotes", "leafnodes"], "deny_exports:" <> list} ->
            {path, Map.put(acc, :deny_exports, Jason.decode!(list))}
          {["", "remotes", "leafnodes"], "account:" <> name} ->
            {path, Map.put(acc, :account, Jason.decode!(name))}
          {[_ | rest], close} when close in ["}", "]", "},", "],"] -> {rest, acc}
          _ ->
            if String.ends_with?(line, ["{", "["]) do
              name = String.trim_trailing(line, String.last(line)) |> String.trim() |> String.trim_trailing("=") |> String.trim()
              {[name | path], acc}
            else
              {path, acc}
            end
        end
      end)

    fields
  end
end
