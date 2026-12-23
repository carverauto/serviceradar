defmodule ServiceRadarCoreElx.CameraRelay.MediaPorts do
  @moduledoc """
  Hands each WebRTC viewer, camera or remote desktop, its own UDP port from the
  configured media range.

  With a range configured, a TURN server and a NetworkPolicy can admit exactly
  those ports of this pod, and a viewer that finds none free is refused instead
  of being offered a connection that cannot work. Without a range nothing is
  bounded: viewers bind ephemeral ports on every local address.

  A viewer uses its port on every local address inside `:cidrs` (all addresses
  when that list is empty). The port belongs to the process that checked it out
  and returns when that process ends, to the back of the queue, so the port of a
  viewer that just left is the last one reused.

  Configuration (`config :serviceradar_core_elx, #{inspect(__MODULE__)}`), as
  text from the release environment and parsed when this process starts:

    * `:port_range` - `"min-max"`, from `SERVICERADAR_WEBRTC_MEDIA_PORT_RANGE`;
      unset for no bound;
    * `:cidrs` - comma separated networks, from `SERVICERADAR_WEBRTC_MEDIA_CIDRS`.
  """

  use GenServer

  require Logger

  @type refusal :: :webrtc_capacity | :no_webrtc_media_address

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    config = Keyword.merge(Application.get_env(:serviceradar_core_elx, __MODULE__, []), opts)
    GenServer.start_link(__MODULE__, parse_config!(config), name: name)
  end

  @doc """
  The ICE options of a new viewer owned by the calling process: `[]` when no
  range is configured, otherwise its port and the address filter.
  """
  @spec checkout(GenServer.server()) :: {:ok, keyword()} | {:error, refusal()}
  def checkout(server \\ __MODULE__), do: GenServer.call(server, :checkout)

  @doc """
  Whether `address` and `port` are inside the configured media networks and port
  range. Always false when no range is configured.
  """
  @spec media_socket?(GenServer.server(), :inet.ip_address(), :inet.port_number()) :: boolean()
  def media_socket?(server \\ __MODULE__, address, port), do: GenServer.call(server, {:media_socket?, address, port})

  @doc """
  Parses the settings. Raises on a malformed value, so a bad setting stops the
  boot rather than unbounding the ports.
  """
  @spec parse_config!(keyword()) :: %{port_range: Range.t() | nil, cidrs: [{:inet.ip_address(), non_neg_integer()}]}
  def parse_config!(config) do
    %{port_range: port_range!(config[:port_range]), cidrs: cidrs!(config[:cidrs])}
  end

  @impl true
  def init(%{port_range: range, cidrs: cidrs}) do
    {:ok,
     %{
       range: range,
       free: :queue.from_list(Enum.to_list(range || [])),
       in_use: %{},
       cidrs: cidrs
     }}
  end

  @impl true
  def handle_call(:checkout, _from, %{range: nil} = state), do: {:reply, {:ok, []}, state}

  def handle_call(:checkout, {owner, _tag}, state) do
    case media_addresses(state.cidrs) do
      [] ->
        Logger.error("No local address is inside the WebRTC media networks; refusing WebRTC viewers")
        {:reply, {:error, :no_webrtc_media_address}, state}

      addresses ->
        case take_port(state.free, :queue.len(state.free), addresses) do
          {nil, free} ->
            {:reply, {:error, :webrtc_capacity}, %{state | free: free}}

          {port, free} ->
            in_use = Map.put(state.in_use, Process.monitor(owner), port)
            cidrs = state.cidrs
            options = [ice_port_range: [port], ice_ip_filter: &media_address?(&1, cidrs)]
            {:reply, {:ok, options}, %{state | free: free, in_use: in_use}}
        end
    end
  end

  def handle_call({:media_socket?, address, port}, _from, state) do
    {:reply, state.range != nil and port in state.range and media_address?(address, state.cidrs), state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _owner, _reason}, state) do
    {port, in_use} = Map.pop!(state.in_use, ref)
    {:noreply, %{state | in_use: in_use, free: :queue.in(port, state.free)}}
  end

  # A free port can still be bound: by another program, or by a peer connection
  # that is a moment behind its viewer. Such a port goes to the back.
  defp take_port(free, 0, _addresses), do: {nil, free}

  defp take_port(free, attempts, addresses) do
    {{:value, port}, rest} = :queue.out(free)

    if Enum.any?(addresses, &taken?(&1, port)) do
      take_port(:queue.in(port, rest), attempts - 1, addresses)
    else
      {port, rest}
    end
  end

  # Any other error means the address cannot be bound at all, such as a
  # link-local one without its interface. ex_ice skips those addresses too.
  defp taken?(address, port) do
    case :gen_udp.open(port, [family(address), ip: address]) do
      {:ok, socket} ->
        :ok = :gen_udp.close(socket)
        false

      {:error, reason} ->
        reason == :eaddrinuse
    end
  end

  # The addresses ex_ice gathers host candidates on: every one but loopback.
  defp media_addresses(cidrs) do
    {:ok, interfaces} = :inet.getifaddrs()

    for {_name, options} <- interfaces,
        :loopback not in Keyword.get(options, :flags, []),
        address <- Keyword.get_values(options, :addr),
        media_address?(address, cidrs),
        do: address
  end

  defp media_address?(_address, []), do: true

  defp media_address?(address, cidrs) do
    Enum.any?(cidrs, fn {network, prefix_length} ->
      tuple_size(network) == tuple_size(address) and
        prefix(address, prefix_length) == prefix(network, prefix_length)
    end)
  end

  defp prefix(address, length) do
    <<prefix::bitstring-size(^length), _host::bitstring>> = address_bits(address)
    prefix
  end

  defp address_bits(address) do
    size = address_size(address)
    for part <- Tuple.to_list(address), into: <<>>, do: <<part::size(div(size, tuple_size(address)))>>
  end

  defp address_size({_, _, _, _}), do: 32
  defp address_size(_ipv6), do: 128

  defp family({_, _, _, _}), do: :inet
  defp family(_ipv6), do: :inet6

  defp port_range!(value) when value in [nil, ""], do: nil

  defp port_range!(value) do
    with [first, last] <- String.split(value, "-"),
         {first, ""} <- Integer.parse(first),
         {last, ""} <- Integer.parse(last),
         true <- first in 1025..65_535 and last in first..65_535//1 do
      first..last
    else
      _invalid ->
        raise ArgumentError, "WebRTC media port range must be min-max with 1025 <= min <= max <= 65535"
    end
  end

  defp cidrs!(value) when value in [nil, ""], do: []

  defp cidrs!(value) do
    value
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> cidr!()))
  end

  defp cidr!(value) do
    with [address, length] <- String.split(value, "/"),
         {:ok, network} <- address |> String.to_charlist() |> :inet.parse_strict_address(),
         {length, ""} <- Integer.parse(length),
         true <- length in 0..address_size(network) do
      {network, length}
    else
      _invalid -> raise ArgumentError, "WebRTC media networks must be a comma separated list of CIDRs"
    end
  end
end
