defmodule ServiceRadar.TestSupport.ManagedCertificateBroker do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised: 1]

  alias ServiceRadar.Edge.ComponentCertificateAuthority, as: Authority
  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadar.Edge.ManagedCertificateLifecycle, as: Lifecycle
  alias ServiceRadar.Infrastructure.Agent

  @connz_subject "$SYS.REQ.SERVER.PING.CONNZ"
  @connz_attempt_timeout_ms 2_000
  @connz_request_budget_ms 4_000
  @connz_max_retries 1
  @account "EDGE"
  @sensitive_keys [:nkey_seed, :jwt, :password, :token, :user, :key, :keyfile, :ssl_opts]

  def account, do: @account

  # A listening socket can accept connections before a busy broker sends INFO.
  # Gnat exits during init after one second. Isolate startup from the test
  # process and allow just that handshake one more attempt, before any RPC.
  def connect!(port, opts \\ %{}) do
    settings = Map.merge(%{host: "127.0.0.1", port: port}, opts)
    spec = %{id: make_ref(), start: {Gnat, :start_link, [settings]}, restart: :temporary}

    result =
      case start_supervised(spec) do
        {:error, {"timed out waiting for info", _child}} -> start_supervised(spec)
        other -> other
      end

    case result do
      {:ok, client} ->
        client

      {:error, reason} ->
        flunk(
          "Gnat could not start a client for the local broker on port #{port}: #{format_startup_reason(reason)}"
        )
    end
  end

  def fingerprint(value), do: :sha256 |> :crypto.hash(value) |> Base.encode16(case: :lower)

  def nats_server! do
    staged =
      case System.fetch_env("TEST_TMPDIR") do
        {:ok, dir} -> Path.wildcard(Path.join(dir, "external/*/nats-server"))
        :error -> []
      end

    case staged do
      [path | _] ->
        path

      [] ->
        System.find_executable("nats-server") ||
          flunk("nats-server is not staged and not on PATH")
    end
  end

  def free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, reuseaddr: true])
    {:ok, {_address, port}} = :inet.sockname(socket)
    :ok = :gen_tcp.close(socket)
    if port == 4222, do: free_port(), else: port
  end

  def open_broker(executable, args) do
    Port.open({:spawn_executable, executable}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      args: args
    ])
  end

  def await_broker(port, attempts \\ 50) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 200) do
      {:ok, socket} ->
        :gen_tcp.close(socket)

      {:error, _reason} when attempts > 0 ->
        Process.sleep(100)
        await_broker(port, attempts - 1)

      other ->
        flunk("local broker did not accept connections: #{inspect(other)}")
    end
  end

  def stop_broker(broker, executable, os_pid) do
    if is_integer(os_pid) and is_binary(executable) do
      _ = System.cmd(executable, ["--signal", "quit=#{os_pid}"], stderr_to_stdout: true)
    end

    if is_port(broker) and Port.info(broker) do
      receive do
        {^broker, {:exit_status, _status}} -> :ok
      after
        5_000 -> Port.close(broker)
      end
    end
  end

  def issue_material!(dir, name, nil, _extension) do
    openssl!(
      [
        "req",
        "-x509",
        "-newkey",
        "ec",
        "-pkeyopt",
        "ec_paramgen_curve:prime256v1",
        "-nodes",
        "-keyout",
        "#{name}.key",
        "-out",
        "#{name}.pem",
        "-days",
        "2",
        "-subj",
        "/CN=synthetic-managed-ca"
      ],
      dir
    )

    pem = File.read!(Path.join(dir, "#{name}.pem"))
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)

    %{
      pem: pem,
      der: der,
      key: Path.join(dir, "#{name}.key"),
      cert: Path.join(dir, "#{name}.pem"),
      fingerprint: fingerprint(der)
    }
  end

  def issue_material!(dir, name, ca, extension) do
    openssl!(
      [
        "req",
        "-newkey",
        "ec",
        "-pkeyopt",
        "ec_paramgen_curve:prime256v1",
        "-nodes",
        "-keyout",
        "#{name}.key",
        "-out",
        "#{name}.csr",
        "-subj",
        "/CN=#{name}.synthetic.example"
      ],
      dir
    )

    File.write!(Path.join(dir, "#{name}.ext"), "basicConstraints=CA:FALSE\n#{extension}")

    openssl!(
      [
        "x509",
        "-req",
        "-in",
        "#{name}.csr",
        "-CA",
        ca.cert,
        "-CAkey",
        ca.key,
        "-CAserial",
        "ca.srl",
        "-CAcreateserial",
        "-out",
        "#{name}.pem",
        "-days",
        "2",
        "-extfile",
        "#{name}.ext"
      ],
      dir
    )

    pem = File.read!(Path.join(dir, "#{name}.pem"))
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)

    %{
      pem: pem,
      der: der,
      key: Path.join(dir, "#{name}.key"),
      cert: Path.join(dir, "#{name}.pem"),
      fingerprint: fingerprint(der)
    }
  end

  defp openssl!(args, dir) do
    executable = System.find_executable("openssl") || flunk("openssl is not on PATH")

    case System.cmd(executable, args, cd: dir, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> flunk("openssl failed (#{status}): #{output}")
    end
  end

  def hub_config(client_port, leaf_port, issuer, auth, system, hub, ca) do
    """
    server_name: hub-synthetic
    listen: 127.0.0.1:#{client_port}
    accounts {
      SYS: {
        users: [
          {nkey: #{Jason.encode!(system)}, permissions: {publish: {allow: ["$SYS.REQ.SERVER.*.CONNZ", "$SYS.REQ.SERVER.*.KICK"]}, subscribe: {allow: ["_INBOX.>"]}}}
        ]
      }
      AUTH: {
        users: [
          {nkey: #{Jason.encode!(auth)}, permissions: {subscribe: ["$SYS.REQ.USER.AUTH"], publish: ["$SYS._INBOX.>"]}}
        ]
      }
      EDGE: {}
    }
    system_account: SYS
    authorization: {auth_callout: {issuer: #{Jason.encode!(issuer)}, account: AUTH, auth_users: [#{Jason.encode!(auth)}, #{Jason.encode!(system)}]}}
    leafnodes {
      listen: 127.0.0.1:#{leaf_port}
      tls {
        cert_file: #{Jason.encode!(hub.cert)}
        key_file: #{Jason.encode!(hub.key)}
        ca_file: #{Jason.encode!(ca.cert)}
        verify: true
        timeout: 5
      }
    }
    """
  end

  def enroll_leaf!(name, opts) do
    unique = System.unique_integer([:positive])
    host = "host-#{name}-#{unique}"

    Agent
    |> Ash.Changeset.for_create(:register_connected, %{uid: host, name: host}, opts)
    |> Ash.create!(opts)

    site =
      EdgeSite
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Example #{name} site #{unique}", slug: "example-#{name}-#{unique}"},
        opts
      )
      |> Ash.create!(opts)

    assert {:ok, component} =
             Authority.enroll_component(
               %{
                 component_id: "#{name}-#{unique}",
                 component_type: "nats-leaf",
                 partition_id: "example-partition",
                 host_agent_id: host,
                 edge_site_id: site.id
               },
               opts
             )

    component
  end

  def record_leaf!(component, issuance, opts) do
    assert {:ok, _} =
             Authority.record_issuance(
               component.component_id,
               issuance,
               opts
             )
  end

  def leaf_issuance(component, material) do
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)

    %{
      fingerprint: material.fingerprint,
      issuer_fingerprint: fingerprint("synthetic-issuer"),
      serial_number: "71",
      role: "upstream_client",
      expected_generation: 1,
      host_agent_id: component.host_agent_id,
      not_before: DateTime.shift(now, minute: -1),
      not_after: DateTime.shift(now, hour: 2)
    }
  end

  def activate_upstream!(component, fingerprint, opts) do
    {:ok, preparing} = Lifecycle.rotate(component.component_id, opts)

    preparing
    |> Ash.Changeset.for_update(
      :progress,
      %{
        status: :installing,
        fingerprints: %{"upstream_client" => fingerprint},
        renew_after: DateTime.shift(DateTime.utc_now(), hour: 1)
      },
      opts
    )
    |> Ash.update!(opts)
    |> Ash.Changeset.for_update(:progress, %{status: :activated}, opts)
    |> Ash.update!(opts)
  end

  def start_spoke!(executable, dir, name, leaf_port, material, ca) do
    port = free_port()
    config = Path.join(dir, "#{name}.conf")

    File.write!(config, """
    server_name: #{name}
    listen: 127.0.0.1:#{port}
    leafnodes {
      remotes: [
        {
          url: "tls://127.0.0.1:#{leaf_port}"
          tls {
            cert_file: #{Jason.encode!(material.cert)}
            key_file: #{Jason.encode!(material.key)}
            ca_file: #{Jason.encode!(ca.cert)}
          }
        }
      ]
    }
    """)

    broker = open_broker(executable, ["-c", config, "-l", Path.join(dir, "#{name}.log")])
    {:os_pid, os_pid} = Port.info(broker, :os_pid)
    await_broker(port)
    %{broker: broker, os_pid: os_pid, port: port}
  end

  def await_leaf_members(client, required, log_path, absent \\ [], attempts \\ 40) do
    present =
      case leaf_fingerprints(client) do
        {:ok, found} -> found
        {:error, reason} -> flunk("CONNZ failed: #{inspect(reason)}\n#{log_tail(log_path)}")
      end

    cond do
      Enum.all?(required, &(&1 in present)) and Enum.all?(absent, &(&1 not in present)) ->
        true

      attempts == 0 ->
        flunk(
          "leaf certificates were #{inspect(present)}, wanted #{inspect(required)} without #{inspect(absent)}\n#{log_tail(log_path)}"
        )

      true ->
        Process.sleep(500)
        await_leaf_members(client, required, log_path, absent, attempts - 1)
    end
  end

  def stable_leaf_split(client, revoked, peer, log_path) do
    Enum.each(1..6, fn _ ->
      assert {:ok, present} = leaf_fingerprints(client)
      refute revoked in present, log_tail(log_path)
      assert peer in present
      Process.sleep(500)
    end)
  end

  def await_upstream_observation(component_id, opts, attempts \\ 40) do
    {:ok, operation} = Lifecycle.current(component_id, opts)
    receiver = get_in(operation.observed_roles, ["upstream_client", "receiver_id"])

    cond do
      is_binary(receiver) and String.starts_with?(receiver, "nats:") and
          receiver != "nats:hub-synthetic" ->
        true

      attempts == 0 ->
        flunk(
          "upstream certificate was not observed by a hub server: #{inspect(operation.observed_roles)}"
        )

      true ->
        Process.sleep(500)
        await_upstream_observation(component_id, opts, attempts - 1)
    end
  end

  defp leaf_fingerprints(client) do
    body = Jason.encode!(%{auth: true, acc: @account, offset: 0, limit: 256})

    case request_connz(client, body) do
      {:ok, %{body: response}} ->
        decoded = Jason.decode!(response)

        found =
          for %{"kind" => "Leafnode", "tls_peer_certs" => [%{"cert_sha256" => fingerprint} | _]} <-
                get_in(decoded, ["data", "connections"]) || [],
              do: String.downcase(fingerprint)

        {:ok, found}

      other ->
        {:error, other}
    end
  end

  defp request_connz(client, body) do
    deadline_ms = System.monotonic_time(:millisecond) + @connz_request_budget_ms
    do_request_connz(client, body, @connz_max_retries, deadline_ms)
  end

  defp do_request_connz(client, body, retries_left, deadline_ms) do
    remaining_ms = deadline_ms - System.monotonic_time(:millisecond)

    if remaining_ms <= 0 do
      {:error, :timeout}
    else
      timeout_ms = min(@connz_attempt_timeout_ms, remaining_ms)

      case Gnat.request(client, @connz_subject, body, receive_timeout: timeout_ms) do
        {:error, :timeout} when retries_left > 0 ->
          do_request_connz(client, body, retries_left - 1, deadline_ms)

        other ->
          other
      end
    end
  end

  defp format_startup_reason({reason, child})
       when is_tuple(child) and tuple_size(child) > 0 and elem(child, 0) == :child do
    format_startup_reason(reason)
  end

  defp format_startup_reason({reason, [{mod, fun, _, loc} | _]})
       when is_atom(mod) and is_atom(fun) and is_list(loc) do
    format_startup_reason(reason)
  end

  defp format_startup_reason(reason) when is_binary(reason), do: reason
  defp format_startup_reason(reason), do: reason |> sanitize_reason() |> inspect()

  defp sanitize_reason({reason, [{mod, fun, _, loc} | _]})
       when is_atom(mod) and is_atom(fun) and is_list(loc) do
    sanitize_reason(reason)
  end

  defp sanitize_reason({key, _value}) when key in @sensitive_keys, do: {key, :"[redacted]"}
  defp sanitize_reason(term) when is_atom(term) or is_binary(term) or is_number(term), do: term

  defp sanitize_reason(term) when is_tuple(term) do
    if tuple_size(term) > 0 and elem(term, 0) == :child do
      :"[child_spec]"
    else
      term |> Tuple.to_list() |> Enum.map(&sanitize_reason/1) |> List.to_tuple()
    end
  end

  defp sanitize_reason(%mod{}), do: mod
  defp sanitize_reason(term) when is_map(term), do: :"[redacted]"
  defp sanitize_reason([]), do: []

  defp sanitize_reason([head | tail] = list) do
    if List.ascii_printable?(list),
      do: list,
      else: [sanitize_reason(head) | sanitize_reason(tail)]
  end

  defp sanitize_reason(_term), do: :"[redacted]"

  defp log_tail(path) do
    case File.read(path) do
      {:ok, body} -> String.slice(body, -4_000, 4_000)
      _ -> ""
    end
  end
end
