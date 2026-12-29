defmodule ServiceRadar.NATS.ManagedCertificateAuthorizationIntegrationTest do
  @moduledoc """
  Proves the central certificate authorizer over a real Gnat exchange.

  The broker is a local process with no authorization and no auth callout.
  Readiness means this process subscribed, loaded a snapshot, and the stored
  account equals the configured deployment account.
  """
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.ComponentCertificateAuthority, as: Authority
  alias ServiceRadar.NATS.CertificateAuthorizationToken, as: Token
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.ManagedCertificateAuthorization, as: Authorizer
  alias ServiceRadar.NATS.ManagedCertificateConfiguration, as: Configuration
  alias ServiceRadar.NATS.ManagedCertificateSupervisor
  alias ServiceRadar.TestSupport.ManagedCertificateBroker, as: Broker

  @moduletag :integration
  @auth_subject "$SYS.REQ.USER.AUTH"
  @account Broker.account()

  test "a late broker greeting restarts only the initial client handshake" do
    {:ok, _} = Application.ensure_all_started(:gnat)

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, packet: :line])

    {:ok, port} = :inet.port(listener)

    peer =
      Task.async(fn ->
        # Withhold the greeting until Gnat abandons this connection.
        {:ok, first} = :gen_tcp.accept(listener, 5_000)
        {:error, :closed} = :gen_tcp.recv(first, 0, 5_000)
        {:ok, second} = :gen_tcp.accept(listener, 5_000)
        :ok = :gen_tcp.send(second, "INFO {}\r\n")
        {:ok, "CONNECT " <> _} = :gen_tcp.recv(second, 0, 5_000)
        {:ok, "SUB " <> _} = :gen_tcp.recv(second, 0, 5_000)
        :gen_tcp.close(second)
      end)

    assert is_pid(Broker.connect!(port))
    assert :ok = Task.await(peer)
    :ok = :gen_tcp.close(listener)
  end

  test "client startup failures report sanitized reasons without credentials" do
    {:ok, _} = Application.ensure_all_started(:gnat)
    secret_seed = "SUAA_SYNTHETIC_SECRET_SEED"
    opts = %{nkey_seed: secret_seed, auth_required: true}

    refused =
      assert_raise ExUnit.AssertionError, fn ->
        Broker.connect!(Broker.free_port(), opts)
      end

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, packet: :line])

    {:ok, port} = :inet.port(listener)

    peer =
      Task.async(fn ->
        {:ok, first} = :gen_tcp.accept(listener, 5_000)
        {:error, :closed} = :gen_tcp.recv(first, 0, 5_000)
        {:ok, second} = :gen_tcp.accept(listener, 5_000)
        {:error, :closed} = :gen_tcp.recv(second, 0, 5_000)
        {:error, :timeout} = :gen_tcp.accept(listener, 200)
        :ok
      end)

    timed_out =
      assert_raise ExUnit.AssertionError, fn ->
        Broker.connect!(port, opts)
      end

    for {message, expected} <- [
          {refused.message, "econnrefused"},
          {timed_out.message, "timed out waiting for info"}
        ] do
      assert message =~ expected
      refute message =~ secret_seed
      refute message =~ "nkey_seed"
      refute message =~ "{:child,"
    end

    assert :ok = Task.await(peer)
    :ok = :gen_tcp.close(listener)
  end

  @tag timeout: 120_000
  test "signed grants follow stored permissions and deny a certificate without them" do
    previous = Application.get_env(:serviceradar_core, Connection)
    previous_account = Application.get_env(:serviceradar, :nats_account_name)
    on_exit(fn -> restore_connection(previous) end)
    on_exit(fn -> restore_account(previous_account) end)
    Application.put_env(:serviceradar, :nats_account_name, @account)

    listen_port = Broker.free_port()
    assert listen_port != 4222
    log_path = Path.join(System.tmp_dir!(), "managed-cert-auth-#{listen_port}.log")
    args = ["-a", "127.0.0.1", "-p", Integer.to_string(listen_port), "-l", log_path]
    refute Enum.any?(args, &String.contains?(&1, "auth_callout"))

    executable = Broker.nats_server!()
    broker = Broker.open_broker(executable, args)
    {:os_pid, os_pid} = Port.info(broker, :os_pid)
    on_exit(fn -> Broker.stop_broker(broker, executable, os_pid) end)
    Broker.await_broker(listen_port)

    actor =
      :component_certificate_test
      |> SystemActor.system()
      |> Map.put(:permissions, MapSet.new(["settings.edge.manage"]))

    opts = [actor: actor]
    id = "example-core-#{System.unique_integer([:positive])}"
    leaf = leaf_certificate()

    assert {:ok, _component} =
             Authority.enroll_component(
               %{component_id: id, component_type: "core", partition_id: "example-partition"},
               opts
             )

    now = DateTime.truncate(DateTime.utc_now(), :second)

    assert {:ok, _certificate} =
             Authority.record_issuance(
               id,
               %{
                 fingerprint: leaf.fingerprint,
                 issuer_fingerprint: Broker.fingerprint("invented-issuer"),
                 serial_number: "41",
                 role: "client",
                 expected_generation: 1,
                 not_before: DateTime.shift(now, minute: -1),
                 not_after: DateTime.shift(now, hour: 1)
               },
               opts
             )

    assert {:ok, %{issuer_nkey: issuer_nkey, account_name: @account, auth_mode: "static_mtls"}} =
             Configuration.bootstrap(@account, actor)

    assert {:ok, before} = Authority.snapshot()
    assert leaf.fingerprint in before.allowed_fingerprints
    refute Map.has_key?(before.nats_permissions, leaf.fingerprint)

    Application.put_env(:serviceradar_core, Connection,
      host: "127.0.0.1",
      port: listen_port,
      tls: false
    )

    start_supervised_authorizer!()

    assert %{ready: true, reason: nil, auth_mode: "static_mtls", account_name: @account} =
             await_ready()

    %{public_key: user_nkey} = Token.new_key(:user)
    server = server_keypair()
    request = authorization_request(server, issuer_nkey, user_nkey, leaf.pem)
    client = Broker.connect!(listen_port)

    assert {:ok, denied} = request_decision(client, request, issuer_nkey)
    assert denied["nats"]["type"] == "authorization_response"
    assert denied["nats"]["error"] == "certificate not authorized"
    refute Map.has_key?(denied["nats"], "jwt")

    permissions = %{
      "publish" => ["example.events.>"],
      "subscribe" => [],
      "publish_deny" => ["example.events.private.>"],
      "subscribe_deny" => ["$SYS.>"]
    }

    assert {:ok, _} = Authority.set_infrastructure_permissions(id, 1, permissions, opts)
    assert {:ok, allowed} = await_allow(client, request, issuer_nkey)
    user = verify_response(allowed["nats"]["jwt"], issuer_nkey)
    assert user["aud"] == @account
    # Digest of these permissions from the Go local-leaf certificateGrantName.
    assert user["name"] ==
             leaf.fingerprint <>
               ".307204ef3090c4505ea7143186d121091f8c41439b0c5bb386c5edc7a324dbd7"

    assert user["sub"] == user_nkey
    assert user["nats"]["type"] == "user"

    assert user["nats"]["pub"] == %{
             "allow" => ["example.events.>"],
             "deny" => ["example.events.private.>"]
           }

    assert user["nats"]["sub"] == %{"deny" => [">", "$SYS.>"]}

    assert user["exp"] == DateTime.to_unix(DateTime.shift(now, hour: 1))

    broad = Map.put(permissions, "subscribe", [">"])
    assert {:ok, _} = Authority.set_infrastructure_permissions(id, 1, broad, opts)

    assert Enum.any?(1..40, fn _ ->
             Process.sleep(250)

             with {:ok, reply} <- request_decision(client, request, issuer_nkey),
                  jwt when is_binary(jwt) <- reply["nats"]["jwt"] do
               updated = verify_response(jwt, issuer_nkey)
               sub = updated["nats"]["sub"]

               updated["name"] != user["name"] and sub["allow"] == [">"] and
                 Enum.all?(
                   ["$SYS.>", "camera.recording.>", "_INBOX.serviceradar-integrity-forwarder.>"],
                   &(&1 in sub["deny"])
                 )
             else
               _ -> false
             end
           end)
  end

  @tag timeout: 180_000
  test "hub observes presented leaf certificates and revocation drops only that leaf" do
    previous = Application.get_env(:serviceradar_core, Connection)
    previous_account = Application.get_env(:serviceradar, :nats_account_name)
    on_exit(fn -> restore_connection(previous) end)
    on_exit(fn -> restore_account(previous_account) end)
    Application.put_env(:serviceradar, :nats_account_name, @account)

    actor =
      :component_certificate_test
      |> SystemActor.system()
      |> Map.put(:permissions, MapSet.new(["settings.edge.manage"]))

    opts = [actor: actor]

    assert {:ok, %{issuer_nkey: issuer, auth_nkey: auth, system_nkey: system}} =
             Configuration.bootstrap(@account, actor)

    assert {:ok, %{system_seed: system_seed}} = Configuration.credentials()

    dir = Path.join(System.tmp_dir!(), "managed-leaf-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    ca = Broker.issue_material!(dir, "ca", nil, nil)

    hub =
      Broker.issue_material!(
        dir,
        "hub",
        ca,
        "subjectAltName=IP:127.0.0.1,DNS:localhost\nextendedKeyUsage=serverAuth\n"
      )

    left =
      Broker.issue_material!(
        dir,
        "left",
        ca,
        "subjectAltName=DNS:left.synthetic.example\nextendedKeyUsage=clientAuth\n"
      )

    right =
      Broker.issue_material!(
        dir,
        "right",
        ca,
        "subjectAltName=DNS:right.synthetic.example\nextendedKeyUsage=clientAuth\n"
      )

    client_port = Broker.free_port()
    leaf_port = Broker.free_port()
    log_path = Path.join(dir, "hub.log")
    hub_config = Path.join(dir, "hub.conf")

    File.write!(
      hub_config,
      Broker.hub_config(client_port, leaf_port, issuer, auth, system, hub, ca)
    )

    executable = Broker.nats_server!()
    broker = Broker.open_broker(executable, ["-c", hub_config, "-l", log_path])
    {:os_pid, os_pid} = Port.info(broker, :os_pid)
    on_exit(fn -> Broker.stop_broker(broker, executable, os_pid) end)
    Broker.await_broker(client_port)

    left_component = Broker.enroll_leaf!("left", opts)
    right_component = Broker.enroll_leaf!("right", opts)
    left_issuance = Broker.leaf_issuance(left_component, left)
    right_issuance = Broker.leaf_issuance(right_component, right)
    Broker.record_leaf!(left_component, left_issuance, opts)
    Broker.record_leaf!(right_component, right_issuance, opts)
    Broker.activate_upstream!(left_component, left.fingerprint, opts)

    Application.put_env(:serviceradar_core, Connection,
      host: "127.0.0.1",
      port: client_port,
      tls: false
    )

    start_supervised_authorizer!()
    assert %{ready: true, reason: nil, account_name: @account} = await_ready()

    sys = Broker.connect!(client_port, %{nkey_seed: fn -> system_seed end, auth_required: true})

    left_spoke = Broker.start_spoke!(executable, dir, "spoke-left", leaf_port, left, ca)
    right_spoke = Broker.start_spoke!(executable, dir, "spoke-right", leaf_port, right, ca)
    on_exit(fn -> Broker.stop_broker(left_spoke.broker, executable, left_spoke.os_pid) end)
    on_exit(fn -> Broker.stop_broker(right_spoke.broker, executable, right_spoke.os_pid) end)

    assert Broker.await_leaf_members(sys, [left.fingerprint, right.fingerprint], log_path)
    assert Broker.await_upstream_observation(left_component.component_id, opts)

    bridge_left = Broker.connect!(left_spoke.port)
    bridge_right = Broker.connect!(right_spoke.port)
    left_ref = Process.monitor(bridge_left)
    right_ref = Process.monitor(bridge_right)
    subject = "serviceradar.control.example.managed.leaf"
    {:ok, _sid} = Gnat.sub(bridge_right, self(), subject)
    Process.sleep(300)
    :ok = Gnat.pub(bridge_left, subject, "before")
    assert_receive {:msg, %{body: "before", topic: ^subject}}, 5_000

    revoked_at = System.monotonic_time(:millisecond)

    assert {:ok, _} =
             Authority.revoke_certificate(left.fingerprint, "operator-revoke", opts)

    assert {:error, :certificate_revoked} =
             Authority.record_issuance(
               left_component.component_id,
               left_issuance,
               opts
             )

    assert Broker.await_leaf_members(sys, [right.fingerprint], log_path, [left.fingerprint])
    assert System.monotonic_time(:millisecond) - revoked_at < 5_000
    :ok = Gnat.pub(bridge_left, subject, "after")
    assert_no_bridged_delivery!(subject, bridge_left, left_ref, bridge_right, right_ref)
    assert Broker.stable_leaf_split(sys, left.fingerprint, right.fingerprint, log_path)
  end

  defp assert_no_bridged_delivery!(subject, bridge_left, left_ref, bridge_right, right_ref) do
    receive do
      {:msg, %{body: "after", topic: ^subject}} ->
        flunk("revoked leaf still bridged message on #{subject}")

      {:DOWN, ^left_ref, :process, ^bridge_left, reason} ->
        flunk("left bridge client exited unexpectedly: #{inspect(reason)}")

      {:DOWN, ^right_ref, :process, ^bridge_right, reason} ->
        flunk("right bridge client exited unexpectedly: #{inspect(reason)}")
    after
      1_000 ->
        :ok
    end
  end

  defp start_supervised_authorizer! do
    {:ok, _} = Application.ensure_all_started(:gnat)
    assert {:ok, pid} = ManagedCertificateSupervisor.start_link([])
    on_exit(fn -> stop_supervisor(pid) end)
    pid
  end

  defp await_ready(attempts \\ 50) do
    status = Authorizer.readiness()

    cond do
      status.ready ->
        status

      attempts == 0 ->
        flunk("authorizer did not become ready: #{inspect(status)}")

      true ->
        Process.sleep(500)
        await_ready(attempts - 1)
    end
  end

  defp await_allow(client, request, issuer_nkey, attempts \\ 40) do
    case request_decision(client, request, issuer_nkey) do
      {:ok, %{"nats" => %{"jwt" => _}} = claims} ->
        {:ok, claims}

      {:ok, %{"nats" => %{"error" => _}}} when attempts > 0 ->
        Process.sleep(250)
        await_allow(client, request, issuer_nkey, attempts - 1)

      other ->
        other
    end
  end

  defp request_decision(client, request, issuer_nkey) do
    case Gnat.request(client, @auth_subject, request, receive_timeout: 5_000) do
      {:ok, %{body: body}} -> {:ok, verify_response(body, issuer_nkey)}
      other -> other
    end
  end

  defp verify_response(token, issuer_nkey) do
    [header, body, signature] = String.split(token, ".")
    {:ok, header_json} = Base.url_decode64(header, padding: false)
    {:ok, body_json} = Base.url_decode64(body, padding: false)
    {:ok, raw_signature} = Base.url_decode64(signature, padding: false)
    assert Jason.decode!(header_json) == %{"typ" => "JWT", "alg" => "ed25519-nkey"}

    assert :crypto.verify(
             :eddsa,
             :none,
             header <> "." <> body,
             raw_signature,
             [raw_public_key(issuer_nkey, 0), :ed25519]
           )

    Jason.decode!(body_json)
  end

  defp authorization_request(server, issuer_nkey, user_nkey, leaf_pem) do
    now = System.system_time(:second)
    header = %{"typ" => "JWT", "alg" => "ed25519-nkey"}

    claims = %{
      "iss" => NKEYS.Keypair.public_key(server),
      "sub" => issuer_nkey,
      "aud" => "nats-authorization-request",
      "iat" => now,
      "exp" => now + 30,
      "nats" => %{
        "type" => "authorization_request",
        "version" => 2,
        "server_id" => %{"id" => NKEYS.Keypair.public_key(server)},
        "client_info" => %{"id" => 7},
        "user_nkey" => user_nkey,
        "client_tls" => %{"verified_chains" => [[leaf_pem]]}
      }
    }

    encoded_header = header |> Jason.encode!() |> Base.url_encode64(padding: false)
    encoded_body = claims |> Jason.encode!() |> Base.url_encode64(padding: false)
    unsigned = encoded_header <> "." <> encoded_body
    signature = server |> NKEYS.Keypair.sign(unsigned) |> Base.url_encode64(padding: false)
    unsigned <> "." <> signature
  end

  # nkeys 0.3.1 new_server/0 returns an empty seed. The request signer uses the
  # same seed wire format as CertificateAuthorizationToken.new_key/1, with the
  # server prefix, and stays in this test.
  defp server_keypair do
    prefix = 13
    bytes = <<18::5, prefix::5, 0::6, :crypto.strong_rand_bytes(32)::binary>>
    crc = NKEYS.CRC.compute(bytes)
    seed = Base.encode32(<<bytes::binary, crc::little-16>>, padding: false)
    {:ok, key} = NKEYS.Keypair.from_seed(seed)
    key
  end

  defp raw_public_key(encoded, prefix_byte) do
    {:ok, <<^prefix_byte, key::binary-size(32), _crc::little-16>>} =
      Base.decode32(encoded, padding: false)

    key
  end

  defp leaf_certificate do
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"client.example.com"]}
    alg = [{:digest, :sha256}, {:key, {:namedCurve, :secp256r1}}]

    data =
      :public_key.pkix_test_data(%{
        server_chain: %{root: alg, intermediates: [], peer: alg},
        client_chain: %{root: alg, intermediates: [], peer: alg ++ [{:extensions, [san]}]}
      })

    der = Keyword.fetch!(data.client_config, :cert)

    %{
      fingerprint: Broker.fingerprint(der),
      pem: :public_key.pem_encode([{:Certificate, der, :not_encrypted}])
    }
  end

  defp stop_supervisor(pid) do
    if is_pid(pid) and Process.alive?(pid), do: Supervisor.stop(pid, :normal, 5_000)
  catch
    :exit, _ -> :ok
  end

  defp restore_connection(nil), do: Application.delete_env(:serviceradar_core, Connection)

  defp restore_connection(value), do: Application.put_env(:serviceradar_core, Connection, value)

  defp restore_account(nil), do: Application.delete_env(:serviceradar, :nats_account_name)

  defp restore_account(value), do: Application.put_env(:serviceradar, :nats_account_name, value)
end
