defmodule ServiceRadarCoreElx.Test.TurnServerFixture do
  @moduledoc false

  # A TURN server (RFC 5766, UDP) small enough to see into: `allocations/1`
  # returns the client address of every allocation it granted. Credentials follow
  # the shared-secret scheme of `IceCredentials.StaticSecret`. Like the relay it
  # stands for, it relays only to peers `:peer_allowed?` accepts. A `:notify` pid
  # gets `{:turn_allocated, server, client}` for every allocation.
  use GenServer

  alias ExSTUN.Message
  alias ExSTUN.Message.Attribute.ErrorCode
  alias ExSTUN.Message.Attribute.Nonce
  alias ExSTUN.Message.Attribute.Realm
  alias ExSTUN.Message.Attribute.Username
  alias ExSTUN.Message.Attribute.XORMappedAddress
  alias ExSTUN.Message.Type
  alias ExTURN.Attribute.ChannelNumber
  alias ExTURN.Attribute.Data
  alias ExTURN.Attribute.Lifetime
  alias ExTURN.Attribute.XORPeerAddress
  alias ExTURN.Attribute.XORRelayedAddress
  alias ServiceRadar.WebRTC.IceCredentials.StaticSecret

  @realm "turn.example.com"
  @nonce "fixture-nonce"

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def url(server), do: GenServer.call(server, :url)
  def allocations(server), do: GenServer.call(server, :allocations)

  @impl true
  def init(opts) do
    ip = Keyword.fetch!(opts, :ip)
    {:ok, socket} = :gen_udp.open(0, [:binary, ip: ip, active: true])

    {:ok,
     %{
       ip: ip,
       socket: socket,
       secret: Keyword.fetch!(opts, :secret),
       peer_allowed?: Keyword.fetch!(opts, :peer_allowed?),
       notify: opts[:notify],
       # client address => %{relay: socket, permissions: ips, channels: %{number => peer}}
       allocations: %{}
     }}
  end

  @impl true
  def handle_call(:url, _from, state) do
    {:ok, port} = :inet.port(state.socket)
    {:reply, "turn:#{:inet.ntoa(state.ip)}:#{port}?transport=udp", state}
  end

  def handle_call(:allocations, _from, state), do: {:reply, Map.keys(state.allocations), state}

  @impl true
  def handle_info({:udp, socket, ip, port, packet}, %{socket: socket} = state) do
    {:noreply, from_client(packet, {ip, port}, state)}
  end

  def handle_info({:udp, relay, ip, port, packet}, state) do
    {client, allocation} = Enum.find(state.allocations, fn {_client, allocation} -> allocation.relay == relay end)
    if ip in allocation.permissions, do: to_client(state, client, allocation, {ip, port}, packet)
    {:noreply, state}
  end

  defp from_client(<<1::2, _::bitstring>> = packet, client, state) do
    <<channel::16, length::16, data::binary-size(length), _padding::binary>> = packet
    allocation = Map.fetch!(state.allocations, client)
    relay(allocation, Map.fetch!(allocation.channels, channel), data)
    state
  end

  defp from_client(packet, client, state) do
    {:ok, message} = Message.decode(packet)
    handle_message(message.type, message, client, state)
  end

  defp handle_message(%Type{class: :request, method: method}, message, client, state) do
    case Message.get_attribute(message, Username) do
      {:ok, %Username{value: username}} ->
        key = Message.lt_key(username, StaticSecret.turn_credential(state.secret, username), @realm)
        :ok = Message.authenticate(message, key)
        {class, attributes, state} = handle_request(method, message, client, state)
        reply(state, client, message, class, attributes, key)
        state

      nil ->
        challenge = [%Nonce{value: @nonce}, %Realm{value: @realm}, %ErrorCode{code: 401}]
        reply(state, client, message, :error_response, challenge, nil)
        state
    end
  end

  defp handle_message(%Type{class: :indication, method: :send}, message, client, state) do
    {:ok, peer} = Message.get_attribute(message, XORPeerAddress)
    {:ok, data} = Message.get_attribute(message, Data)
    allocation = Map.fetch!(state.allocations, client)
    if peer.address in allocation.permissions, do: relay(allocation, {peer.address, peer.port}, data.value)
    state
  end

  # Address discovery (STUN binding) is not part of what this server stands for.
  defp handle_message(_type, _message, _client, state), do: state

  defp handle_request(:allocate, _message, {ip, port} = client, state) do
    {:ok, relay} = :gen_udp.open(0, [:binary, ip: state.ip, active: true])
    {:ok, relay_port} = :inet.port(relay)
    allocation = %{relay: relay, permissions: [], channels: %{}}
    if state.notify, do: send(state.notify, {:turn_allocated, self(), client})

    attributes = [
      %XORRelayedAddress{address: state.ip, port: relay_port},
      %Lifetime{value: 600},
      %XORMappedAddress{address: ip, port: port}
    ]

    {:success_response, attributes, put_in(state.allocations[client], allocation)}
  end

  defp handle_request(:refresh, _message, _client, state) do
    {:success_response, [%Lifetime{value: 600}], state}
  end

  # As in the stock server, only the address of a peer is checked.
  defp handle_request(method, message, client, state) when method in [:create_permission, :channel_bind] do
    {:ok, peer} = Message.get_attribute(message, XORPeerAddress)

    if state.peer_allowed?.(peer.address) do
      state = update_in(state.allocations[client].permissions, &[peer.address | &1])
      {:success_response, [], bind_channel(method, message, client, peer, state)}
    else
      {:error_response, [%ErrorCode{code: 403}], state}
    end
  end

  defp bind_channel(:create_permission, _message, _client, _peer, state), do: state

  defp bind_channel(:channel_bind, message, client, peer, state) do
    {:ok, %ChannelNumber{value: number}} = Message.get_attribute(message, ChannelNumber)
    put_in(state.allocations[client].channels[number], {peer.address, peer.port})
  end

  defp reply(state, {ip, port}, request, class, attributes, key) do
    response = Message.new(request.transaction_id, %Type{class: class, method: request.type.method}, attributes)
    response = if key, do: Message.with_integrity(response, key), else: response
    :ok = :gen_udp.send(state.socket, ip, port, Message.encode(response))
  end

  defp relay(allocation, {ip, port}, data), do: :ok = :gen_udp.send(allocation.relay, ip, port, data)

  defp to_client(state, {ip, port}, allocation, peer, data) do
    packet =
      case Enum.find(allocation.channels, fn {_number, bound} -> bound == peer end) do
        {number, _peer} -> <<number::16, byte_size(data)::16, data::binary>>
        nil -> data_indication(peer, data)
      end

    :ok = :gen_udp.send(state.socket, ip, port, packet)
  end

  defp data_indication({ip, port}, data) do
    %Type{class: :indication, method: :data}
    |> Message.new([%XORPeerAddress{address: ip, port: port}, %Data{value: data}])
    |> Message.encode()
  end
end
