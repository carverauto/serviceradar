defmodule ServiceRadar.Edge.NatsLeafConfigGeneratorTest do
  use ExUnit.Case, async: false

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
    @site %{
      id: "00000000-0000-4000-8000-000000000005",
      name: "NYC Office",
      slug: "nyc-office",
      nats_leaf_url: "tls://10.0.1.50:4222"
    }
    @leaf %{upstream_url: "tls://acme.nats.serviceradar.cloud:7422", local_listen: "0.0.0.0:4222"}

    setup do
      previous = Application.fetch_env(:serviceradar, :nats_leaf_require_hybrid_kex)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:serviceradar, :nats_leaf_require_hybrid_kex, value)
          :error -> Application.delete_env(:serviceradar, :nats_leaf_require_hybrid_kex)
        end
      end)

      :ok
    end

    test "parses remote URL, certificate, credentials, and strict upstream TLS in their owning blocks" do
      Application.delete_env(:serviceradar, :nats_leaf_require_hybrid_kex)

      parsed =
        @site
        |> NatsLeafConfigGenerator.generate_config(@leaf)
        |> parse_nats_config()

      local_tls = parsed["tls"]
      [remote] = get_in(parsed, ["leafnodes", "remotes"])
      remote_tls = remote["tls"]

      assert local_tls["cert_file"] == "/etc/nats/certs/nats-server.pem"
      assert local_tls["key_file"] == "/etc/nats/certs/nats-server-key.pem"
      assert local_tls["ca_file"] == "/etc/nats/certs/ca-chain.pem"
      assert local_tls["verify_and_map"] == true
      refute Map.has_key?(local_tls, "min_version")
      refute Map.has_key?(local_tls, "curve_preferences")

      assert remote["url"] == "tls://acme.nats.serviceradar.cloud:7422"
      refute Map.has_key?(remote, "credentials")
      assert remote_tls["cert_file"] == "/etc/nats/certs/nats-leaf.pem"
      assert remote_tls["key_file"] == "/etc/nats/certs/nats-leaf-key.pem"
      assert remote_tls["ca_file"] == "/etc/nats/certs/ca-chain.pem"
      assert remote_tls["min_version"] == "1.3"
      assert remote_tls["curve_preferences"] == ["X25519MLKEM768"]

      with_creds =
        @site
        |> NatsLeafConfigGenerator.generate_config(@leaf, with_credentials: true)
        |> parse_nats_config()

      [creds_remote] = get_in(with_creds, ["leafnodes", "remotes"])
      assert creds_remote["credentials"] == "/etc/nats/creds/account.creds"

      managed =
        @site
        |> NatsLeafConfigGenerator.generate_config(@leaf, managed_component_id: "example-leaf")
        |> parse_nats_config()

      managed_local_tls = managed["tls"]
      [managed_remote] = get_in(managed, ["leafnodes", "remotes"])
      managed_remote_tls = managed_remote["tls"]

      refute Map.has_key?(managed_local_tls, "min_version")
      refute Map.has_key?(managed_local_tls, "curve_preferences")
      assert managed_remote["account"] == "EDGE"
      assert managed_remote_tls["min_version"] == "1.3"
      assert managed_remote_tls["curve_preferences"] == ["X25519MLKEM768"]
    end

    test "omits strict upstream directives when deployment leaf compatibility is enabled" do
      Application.put_env(:serviceradar, :nats_leaf_require_hybrid_kex, false)

      parsed =
        @site
        |> NatsLeafConfigGenerator.generate_config(@leaf)
        |> parse_nats_config()

      [remote] = get_in(parsed, ["leafnodes", "remotes"])
      remote_tls = remote["tls"]

      refute Map.has_key?(remote_tls, "min_version")
      refute Map.has_key?(remote_tls, "curve_preferences")
      assert remote_tls["ca_file"] == "/etc/nats/certs/ca-chain.pem"
      assert remote_tls["cert_file"] == "/etc/nats/certs/nats-leaf.pem"
      assert remote_tls["key_file"] == "/etc/nats/certs/nats-leaf-key.pem"
    end

    @tag :tmp_dir
    test "generated leaf config enforces upstream hybrid policy and credentials on the packaged broker",
         %{tmp_dir: root} do
      {:ok, _} = Application.ensure_all_started(:ssl)
      broker = packaged_nats_broker!()

      local_pki = create_pki(Path.join(root, "pki-local"), "local")
      upstream_pki = create_pki(Path.join(root, "pki-upstream"), "upstream")

      hybrid_hub =
        start_hub_broker(broker, Path.join(root, "hub-hybrid"), upstream_pki,
          min_version: "1.3",
          curve_preferences: ["X25519MLKEM768"]
        )

      classical_hub =
        start_hub_broker(broker, Path.join(root, "hub-classical"), upstream_pki,
          curve_preferences: ["CurveP256"]
        )

      on_exit(fn ->
        stop_broker(broker, hybrid_hub)
        stop_broker(broker, classical_hub)
      end)

      # Strict default via deployment env: connects to hybrid hub, rejects classical hub,
      # and keeps the local listener compatible for classical clients under the local CA.
      Application.delete_env(:serviceradar, :nats_leaf_require_hybrid_kex)

      strict_leaf =
        start_generated_leaf(
          broker,
          Path.join(root, "leaf-strict-hybrid"),
          @site,
          "tls://localhost:#{hybrid_hub.leaf_port}",
          local_pki,
          upstream_pki
        )

      on_exit(fn -> stop_broker(broker, strict_leaf) end)

      assert eventually(fn -> hub_leaf_count(hybrid_hub.http_port) == {:ok, 1} end),
             "strict generated leaf failed to connect to hybrid hub\nleaf log:\n#{File.read(Path.join(root, "leaf-strict-hybrid/var/log/nats/nats.log")) |> inspect()}\nhub status: #{inspect(hub_leaf_count(hybrid_hub.http_port))}"

      assert :ok == verify_classical_local_client(strict_leaf.client_port, local_pki)

      strict_vs_classical =
        start_generated_leaf(
          broker,
          Path.join(root, "leaf-strict-classical"),
          @site,
          "tls://localhost:#{classical_hub.leaf_port}",
          local_pki,
          upstream_pki
        )

      on_exit(fn -> stop_broker(broker, strict_vs_classical) end)

      Process.sleep(600)
      assert hub_leaf_count(classical_hub.http_port) == {:ok, 0}

      # Compatibility mode via deployment env: connects to the classical-only hub using the
      # upstream CA and leaf client cert in leafnodes.remotes[].tls.
      Application.put_env(:serviceradar, :nats_leaf_require_hybrid_kex, false)

      compat_leaf =
        start_generated_leaf(
          broker,
          Path.join(root, "leaf-compat-classical"),
          @site,
          "tls://localhost:#{classical_hub.leaf_port}",
          local_pki,
          upstream_pki
        )

      on_exit(fn -> stop_broker(broker, compat_leaf) end)

      assert eventually(fn -> hub_leaf_count(classical_hub.http_port) == {:ok, 1} end),
             "compatibility generated leaf failed to connect to classical hub"

      # Credentials binding: default omits credentials; with_credentials: true requires the file.
      creds_root = Path.join(root, "creds-check")
      stage_managed_leaf_files(creds_root, local_pki, upstream_pki)

      no_creds_path = Path.join(creds_root, "etc/nats/no-creds.conf")
      with_creds_path = Path.join(creds_root, "etc/nats/with-creds.conf")

      File.write!(
        no_creds_path,
        relocate_leaf_config(
          NatsLeafConfigGenerator.generate_config(@site, @leaf),
          creds_root
        )
      )

      File.write!(
        with_creds_path,
        relocate_leaf_config(
          NatsLeafConfigGenerator.generate_config(@site, @leaf, with_credentials: true),
          creds_root
        )
      )

      {no_creds_out, no_creds_status} =
        System.cmd(broker, ["-t", "-c", no_creds_path], stderr_to_stdout: true)

      assert no_creds_status == 0, no_creds_out

      {with_creds_out, with_creds_status} =
        System.cmd(broker, ["-t", "-c", with_creds_path], stderr_to_stdout: true)

      assert with_creds_status == 0, with_creds_out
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

  defp packaged_nats_broker! do
    [broker] = Path.wildcard(Path.join(System.fetch_env!("TEST_TMPDIR"), "external/*/nats-server"))
    broker
  end

  defp create_pki(dir, label) do
    File.mkdir_p!(dir)
    alg = [{:digest, :sha256}, {:key, {:namedCurve, :secp256r1}}]
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost", iPAddress: <<127, 0, 0, 1>>]}

    root = :public_key.pkix_test_root_cert(String.to_charlist("synthetic-#{label}-ca"), alg)

    data =
      :public_key.pkix_test_data(%{
        server_chain: %{root: root, intermediates: [], peer: alg ++ [extensions: [san]]},
        client_chain: %{root: root, intermediates: [], peer: alg}
      })

    ca_pem = :public_key.pem_encode([{:Certificate, root.cert, :not_encrypted}])
    server_cert_pem = encode_cert_pem(Keyword.fetch!(data.server_config, :cert))
    server_key_pem = encode_key_pem(Keyword.fetch!(data.server_config, :key))
    client_cert_pem = encode_cert_pem(Keyword.fetch!(data.client_config, :cert))
    client_key_pem = encode_key_pem(Keyword.fetch!(data.client_config, :key))

    ca_path = Path.join(dir, "ca.pem")
    server_cert_path = Path.join(dir, "server.pem")
    server_key_path = Path.join(dir, "server-key.pem")
    client_cert_path = Path.join(dir, "client.pem")
    client_key_path = Path.join(dir, "client-key.pem")

    File.write!(ca_path, ca_pem)
    File.write!(server_cert_path, server_cert_pem)
    File.write!(server_key_path, server_key_pem)
    File.write!(client_cert_path, client_cert_pem)
    File.write!(client_key_path, client_key_pem)

    %{
      ca_path: ca_path,
      ca_pem: ca_pem,
      server_cert_path: server_cert_path,
      server_cert_pem: server_cert_pem,
      server_key_path: server_key_path,
      server_key_pem: server_key_pem,
      client_cert_path: client_cert_path,
      client_cert_pem: client_cert_pem,
      client_key_path: client_key_path,
      client_key_pem: client_key_pem
    }
  end

  defp encode_cert_pem(der), do: :public_key.pem_encode([{:Certificate, der, :not_encrypted}])
  defp encode_key_pem({type, der}), do: :public_key.pem_encode([{type, der, :not_encrypted}])

  defp start_hub_broker(broker, dir, pki, tls_opts) do
    File.mkdir_p!(dir)
    leaf_port = reserve_port()

    extra_tls =
      [
        case Keyword.get(tls_opts, :min_version) do
          nil -> ""
          v -> ~s(    min_version: "#{v}"\n)
        end,
        case Keyword.get(tls_opts, :curve_preferences) do
          nil ->
            ""

          curves ->
            encoded = Enum.map_join(curves, ", ", &Jason.encode!/1)
            "    curve_preferences: [#{encoded}]\n"
        end
      ]
      |> IO.iodata_to_binary()

    config_path = Path.join(dir, "hub.conf")

    File.write!(config_path, """
    server_name: "hub-#{Path.basename(dir)}"
    listen: 127.0.0.1:-1
    http: 127.0.0.1:-1
    leafnodes {
      listen: 127.0.0.1:#{leaf_port}
      tls {
        cert_file: #{Jason.encode!(pki.server_cert_path)}
        key_file: #{Jason.encode!(pki.server_key_path)}
        ca_file: #{Jason.encode!(pki.ca_path)}
        verify: true
    #{extra_tls}  }
    }
    """)

    broker
    |> start_broker_process(config_path, dir)
    |> Map.put(:leaf_port, leaf_port)
  end

  defp reserve_port do
    {:ok, sock} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, {_, port}} = :inet.sockname(sock)
    :gen_tcp.close(sock)
    port
  end

  defp start_generated_leaf(broker, root, site, upstream_url, local_pki, upstream_pki) do
    stage_managed_leaf_files(root, local_pki, upstream_pki)

    leaf = %{upstream_url: upstream_url, local_listen: "127.0.0.1:-1"}

    config =
      site
      |> NatsLeafConfigGenerator.generate_config(leaf, managed_component_id: "example-leaf")
      |> String.replace("listen: 0.0.0.0:4222", "listen: 127.0.0.1:-1")
      |> relocate_leaf_config(root)

    config_path = Path.join(root, "etc/nats/nats-server.conf")
    File.write!(config_path, config)
    start_broker_process(broker, config_path, root)
  end

  defp stage_managed_leaf_files(root, local_pki, upstream_pki) do
    config_dir = Path.join(root, "etc/nats")
    certs_dir = Path.join(root, "etc/nats/certs")
    component_dir = Path.join(root, "etc/serviceradar/managed-components/example-leaf")
    local_dir = Path.join([component_dir, "current", "local_server"])
    upstream_dir = Path.join([component_dir, "current", "upstream_client"])

    for dir <- [
          config_dir,
          certs_dir,
          local_dir,
          upstream_dir,
          Path.join(root, "var/log/nats"),
          Path.join(root, "var/lib/nats/jetstream")
        ] do
      File.mkdir_p!(dir)
    end

    File.write!(Path.join(certs_dir, "nats-server.pem"), local_pki.server_cert_pem)
    File.write!(Path.join(certs_dir, "nats-server-key.pem"), local_pki.server_key_pem)
    File.write!(Path.join(certs_dir, "nats-leaf.pem"), upstream_pki.client_cert_pem)
    File.write!(Path.join(certs_dir, "nats-leaf-key.pem"), upstream_pki.client_key_pem)
    File.write!(Path.join(certs_dir, "ca-chain.pem"), upstream_pki.ca_pem)

    File.write!(Path.join(local_dir, "component.pem"), local_pki.server_cert_pem)
    File.write!(Path.join(local_dir, "component-key.pem"), local_pki.server_key_pem)
    File.write!(Path.join(local_dir, "root.pem"), local_pki.ca_pem)

    File.write!(Path.join(upstream_dir, "component.pem"), upstream_pki.client_cert_pem)
    File.write!(Path.join(upstream_dir, "component-key.pem"), upstream_pki.client_key_pem)
    File.write!(Path.join(upstream_dir, "root.pem"), upstream_pki.ca_pem)

    File.write!(Path.join(component_dir, "local-auth.conf"), "accounts { EDGE { jetstream: enabled } }\n")
  end

  defp relocate_leaf_config(config, root) do
    config
    |> String.replace("/etc/", Path.join(root, "etc") <> "/")
    |> String.replace("/var/", Path.join(root, "var") <> "/")
  end

  defp start_broker_process(broker, config_path, ports_dir) do
    port =
      Port.open({:spawn_executable, broker}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", config_path, "--ports_file_dir", ports_dir]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    ports_file = Path.join(ports_dir, "nats-server_#{os_pid}.ports")

    ports =
      eventually(fn ->
        with {:ok, raw} <- File.read(ports_file),
             {:ok, decoded} <- Jason.decode(raw),
             %{"nats" => [_ | _]} <- decoded do
          decoded
        else
          _ -> false
        end
      end)

    assert is_map(ports), "nats-server failed to write ports file at #{ports_file}"

    %{
      port: port,
      os_pid: os_pid,
      client_port: parse_first_port(ports["nats"]),
      http_port: parse_first_port(ports["monitoring"]),
      leaf_port: parse_first_port(ports["leafnodes"])
    }
  end

  defp parse_first_port([uri | _]), do: URI.parse(uri).port
  defp parse_first_port(_), do: nil

  defp stop_broker(broker, %{os_pid: os_pid}) do
    System.cmd(broker, ["--signal", "quit=#{os_pid}"], stderr_to_stdout: true)
    :ok
  end

  defp hub_leaf_count(http_port) do
    with {:ok, sock} <- :gen_tcp.connect(~c"127.0.0.1", http_port, [:binary, active: false], 1_000),
         :ok <- :gen_tcp.send(sock, "GET /leafz HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"),
         {:ok, body} <- recv_all(sock, []),
         [_headers, json] <- String.split(body, "\r\n\r\n", parts: 2),
         {:ok, %{"leafs" => leafs}} when is_list(leafs) <- Jason.decode(json) do
      :gen_tcp.close(sock)
      {:ok, length(leafs)}
    else
      other -> {:error, other}
    end
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 1_000) do
      {:ok, chunk} -> recv_all(sock, [acc, chunk])
      {:error, :closed} -> {:ok, IO.iodata_to_binary(acc)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp verify_classical_local_client(port, local_pki) do
    {:ok, tcp} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :line], 2_000)

    try do
      {:ok, "INFO " <> _} = :gen_tcp.recv(tcp, 0, 2_000)
      :ok = :inet.setopts(tcp, packet: :raw)

      {:ok, tls_sock} =
        :ssl.connect(
          tcp,
          [
            verify: :verify_peer,
            server_name_indication: ~c"localhost",
            cacertfile: String.to_charlist(local_pki.ca_path),
            certfile: String.to_charlist(local_pki.client_cert_path),
            keyfile: String.to_charlist(local_pki.client_key_path),
            versions: [:"tlsv1.2"]
          ],
          2_000
        )

      :ssl.close(tls_sock)
      :ok
    after
      :gen_tcp.close(tcp)
    end
  end

  defp eventually(fun, attempts \\ 60)
  defp eventually(_fun, 0), do: false

  defp eventually(fun, attempts) do
    case fun.() do
      false ->
        Process.sleep(50)
        eventually(fun, attempts - 1)

      nil ->
        Process.sleep(50)
        eventually(fun, attempts - 1)

      result ->
        result
    end
  end

  defp parse_nats_config(text) do
    tokens = tokenize_nats(text, [])
    {map, []} = parse_nats_map(tokens, false, %{})
    map
  end

  defp tokenize_nats(<<>>, acc), do: Enum.reverse(acc)
  defp tokenize_nats(<<c, rest::binary>>, acc) when c in ~c" \t\r\n", do: tokenize_nats(rest, acc)

  defp tokenize_nats(<<"#", rest::binary>>, acc) do
    case :binary.split(rest, "\n") do
      [_comment, after_nl] -> tokenize_nats(after_nl, acc)
      [_comment] -> Enum.reverse(acc)
    end
  end

  defp tokenize_nats(<<"{", rest::binary>>, acc), do: tokenize_nats(rest, [:lbrace | acc])
  defp tokenize_nats(<<"}", rest::binary>>, acc), do: tokenize_nats(rest, [:rbrace | acc])
  defp tokenize_nats(<<"[", rest::binary>>, acc), do: tokenize_nats(rest, [:lbracket | acc])
  defp tokenize_nats(<<"]", rest::binary>>, acc), do: tokenize_nats(rest, [:rbracket | acc])
  defp tokenize_nats(<<":", rest::binary>>, acc), do: tokenize_nats(rest, [:colon | acc])
  defp tokenize_nats(<<"=", rest::binary>>, acc), do: tokenize_nats(rest, [:equals | acc])
  defp tokenize_nats(<<",", rest::binary>>, acc), do: tokenize_nats(rest, [:comma | acc])

  defp tokenize_nats(<<"\"", rest::binary>>, acc) do
    {str, remaining} = read_quoted(rest, [])
    tokenize_nats(remaining, [{:string, str} | acc])
  end

  defp tokenize_nats(bin, acc) do
    {word, remaining} = read_word(bin, [])
    tokenize_nats(remaining, [{:word, word} | acc])
  end

  defp read_quoted(<<"\\", c, rest::binary>>, acc), do: read_quoted(rest, [c | acc])

  defp read_quoted(<<"\"", rest::binary>>, acc),
    do: {acc |> Enum.reverse() |> List.to_string(), rest}

  defp read_quoted(<<c, rest::binary>>, acc), do: read_quoted(rest, [c | acc])

  defp read_word(<<>>, acc), do: {acc |> Enum.reverse() |> List.to_string(), <<>>}

  defp read_word(<<c, _::binary>> = rest, acc) when c in ~c" \t\r\n{}[],=#\"",
    do: {acc |> Enum.reverse() |> List.to_string(), rest}

  # Allow ':' inside unquoted values like 0.0.0.0:4222, while ending a key followed by ": " or ":\n".
  defp read_word(<<":", next, _::binary>> = rest, acc) when next in ~c" \t\r\n",
    do: {acc |> Enum.reverse() |> List.to_string(), rest}

  defp read_word(<<":">>, acc), do: {acc |> Enum.reverse() |> List.to_string(), <<":">>}
  defp read_word(<<c, rest::binary>>, acc), do: read_word(rest, [c | acc])

  defp parse_nats_map([], false, acc), do: {acc, []}
  defp parse_nats_map([:rbrace | rest], true, acc), do: {acc, rest}
  defp parse_nats_map([:comma | rest], expect_rbrace, acc), do: parse_nats_map(rest, expect_rbrace, acc)

  defp parse_nats_map([token | rest], expect_rbrace, acc) when elem(token, 0) in [:word, :string] do
    key = elem(token, 1)

    {value, remaining} =
      case rest do
        [:colon | tail] -> parse_nats_value(tail)
        [:equals | tail] -> parse_nats_value(tail)
        [:lbrace | _] -> parse_nats_value(rest)
        tail -> parse_nats_value(tail)
      end

    parse_nats_map(remaining, expect_rbrace, Map.put(acc, key, value))
  end

  defp parse_nats_value([:lbrace | rest]), do: parse_nats_map(rest, true, %{})
  defp parse_nats_value([:lbracket | rest]), do: parse_nats_list(rest, [])
  defp parse_nats_value([{:string, str} | rest]), do: {str, rest}
  defp parse_nats_value([{:word, "true"} | rest]), do: {true, rest}
  defp parse_nats_value([{:word, "false"} | rest]), do: {false, rest}
  defp parse_nats_value([{:word, word} | rest]), do: {word, rest}

  defp parse_nats_list([:rbracket | rest], acc), do: {Enum.reverse(acc), rest}
  defp parse_nats_list([:comma | rest], acc), do: parse_nats_list(rest, acc)

  defp parse_nats_list(tokens, acc) do
    {val, rest} = parse_nats_value(tokens)
    parse_nats_list(rest, [val | acc])
  end
end
