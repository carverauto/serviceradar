defmodule ServiceRadar.Security.DistributionIdentityTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Security.DistributionIdentity

  # The identities the Helm chart's distribution TLS options file passes as state.
  @identities [
    {:dns_id, ~c"serviceradar-core"},
    {:dns_id, ~c"serviceradar-agent-gateway"},
    {:dns_id, ~c"serviceradar-web-ng"}
  ]
  @identity_check [verify_fun: {&DistributionIdentity.verify/3, @identities}]

  setup do
    {:ok, _} = Application.ensure_all_started(:ssl)
    :ok
  end

  test "mutual TLS admits peers that present a chart service identity" do
    data = certificates(~c"serviceradar-core", ~c"serviceradar-web-ng")

    assert {:ok, :ok} =
             handshake(
               data.server_config ++ @identity_check,
               data.client_config ++ @identity_check
             )
  end

  test "the server refuses a client certificate without an exact service identity" do
    for name <- [~c"serviceradar-web-ng.example", ~c"web-ng", ~c"other-service"] do
      data = certificates(~c"serviceradar-core", name)

      assert {_client, {:error, {:tls_alert, {_, description}}}} =
               handshake(data.server_config ++ @identity_check, data.client_config)

      assert to_string(description) =~ "unexpected_distribution_identity",
             "client identity #{name} must be refused by the identity check"
    end
  end

  test "the client refuses a server certificate without an exact service identity" do
    data = certificates(~c"serviceradar-core.example", ~c"serviceradar-web-ng")

    assert {{:error, {:tls_alert, {_, description}}}, _server} =
             handshake(data.server_config, data.client_config ++ @identity_check)

    assert to_string(description) =~ "unexpected_distribution_identity"
  end

  test "an identity match never overrides an untrusted chain" do
    data = certificates(~c"serviceradar-core", ~c"serviceradar-web-ng")
    other = certificates(~c"serviceradar-core", ~c"serviceradar-web-ng")
    client_config = Keyword.put(data.client_config, :cacerts, other.client_config[:cacerts])

    assert {{:error, {:tls_alert, {:unknown_ca, _}}}, _server} =
             handshake(data.server_config, client_config ++ @identity_check)
  end

  # Returns {client_result, server_result} for one TLS 1.3 handshake with peer
  # verification on both sides, as Erlang distribution uses it.
  defp handshake(server_config, client_config) do
    common = [versions: [:"tlsv1.3"], verify: :verify_peer, active: false, mode: :binary]

    {:ok, listener} =
      :ssl.listen(0, server_config ++ common ++ [fail_if_no_peer_cert: true, reuseaddr: true])

    {:ok, {_, port}} = :ssl.sockname(listener)

    server =
      Task.async(fn ->
        with {:ok, transport} <- :ssl.transport_accept(listener, 5_000),
             {:ok, socket} <- :ssl.handshake(transport, 5_000),
             {:ok, "ping"} <- :ssl.recv(socket, 0, 5_000) do
          :ssl.close(socket)
        end
      end)

    client_options = client_config ++ common ++ [server_name_indication: :disable]

    client_result =
      case :ssl.connect(~c"127.0.0.1", port, client_options, 5_000) do
        {:ok, socket} ->
          :ssl.send(socket, "ping")
          # Wait for the server to finish so a late refusal is not reported as success.
          :ssl.recv(socket, 0, 5_000)
          :ssl.close(socket)

        error ->
          error
      end

    server_result = Task.await(server, 10_000)
    :ssl.close(listener)
    {client_result, server_result}
  end

  defp certificates(server_name, client_name) do
    alg = [{:digest, :sha256}, {:key, {:namedCurve, :secp256r1}}]

    :public_key.pkix_test_data(%{
      server_chain: %{root: alg, intermediates: [], peer: alg ++ [extensions: [san(server_name)]]},
      client_chain: %{root: alg, intermediates: [], peer: alg ++ [extensions: [san(client_name)]]}
    })
  end

  defp san(name), do: {:Extension, {2, 5, 29, 17}, false, [dNSName: name]}
end
