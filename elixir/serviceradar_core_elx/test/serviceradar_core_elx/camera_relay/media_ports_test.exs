defmodule ServiceRadarCoreElx.CameraRelay.MediaPortsTest do
  use ExUnit.Case, async: false

  alias ServiceRadarCoreElx.CameraRelay.MediaPorts

  # Below the ephemeral range, so nothing takes one of these ports by chance.
  @range 21_000..21_099

  test "without a range viewers keep the unbounded default" do
    ports = start_ports(port_range: nil)

    assert {:ok, []} = MediaPorts.checkout(ports)
  end

  test "each viewer gets its own port of the range, on the media networks only" do
    {a, b, c, d} = address = local_ipv4()
    ports = start_ports(port_range: "21000-21099", cidrs: "#{:inet.ntoa(address)}/32")

    assert {:ok, first} = MediaPorts.checkout(ports)
    assert {:ok, second} = MediaPorts.checkout(ports)

    assert [first_port] = first[:ice_port_range]
    assert [second_port] = second[:ice_port_range]
    assert first_port in @range and second_port in @range
    assert first_port != second_port

    assert first[:ice_ip_filter].(address)
    refute first[:ice_ip_filter].({a, b, c, Bitwise.bxor(d, 1)})
    refute first[:ice_ip_filter].({0, 0, 0, 0, 0, 0, 0, 1})
  end

  test "a full range refuses the next viewer until one leaves" do
    port = free_port()
    ports = start_ports(port_range: "#{port}-#{port}")
    viewer = start_supervised!({Agent, fn -> nil end})

    assert {:ok, options} = Agent.get(viewer, fn _ -> MediaPorts.checkout(ports) end)
    assert options[:ice_port_range] == [port]
    assert {:error, :webrtc_capacity} = MediaPorts.checkout(ports)

    :erlang.trace(ports, true, [:receive])
    :ok = stop_supervised(Agent)
    assert_receive {:trace, ^ports, :receive, {:DOWN, _ref, :process, ^viewer, _reason}}, 5_000

    assert {:ok, options} = MediaPorts.checkout(ports)
    assert options[:ice_port_range] == [port]
  end

  # A viewer offered a port that is already bound would get no candidate at all.
  test "a port another socket holds is not handed out" do
    port = free_port()
    ports = start_ports(port_range: "#{port}-#{port}", cidrs: "#{:inet.ntoa(local_ipv4())}/32")
    {:ok, socket} = :gen_udp.open(port, ip: local_ipv4())

    assert {:error, :webrtc_capacity} = MediaPorts.checkout(ports)

    :ok = :gen_udp.close(socket)
    assert {:ok, options} = MediaPorts.checkout(ports)
    assert options[:ice_port_range] == [port]
  end

  test "a host without an address on the media networks is reported as such" do
    ports = start_ports(port_range: "21000-21099", cidrs: "192.0.2.0/24")

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, :no_webrtc_media_address} = MediaPorts.checkout(ports)
    end)
  end

  test "settings are parsed, and unset ones leave ports unbounded" do
    assert MediaPorts.parse_config!(port_range: nil, cidrs: "") == %{port_range: nil, cidrs: []}

    assert MediaPorts.parse_config!(port_range: "20000-20499", cidrs: "192.0.2.0/24, 2001:db8::/32") ==
             %{port_range: 20_000..20_499, cidrs: [{{192, 0, 2, 0}, 24}, {{0x2001, 0xDB8, 0, 0, 0, 0, 0, 0}, 32}]}
  end

  test "a malformed setting stops the boot" do
    for range <- ["20000", "20499-20000", "0-100", "20000-70000", "a-b"] do
      assert_raise ArgumentError, ~r/port range/, fn -> MediaPorts.parse_config!(port_range: range) end
    end

    for cidrs <- ["192.0.2.0", "192.0.2.0/33", "media.example.com/24", "192.0.2.0/24,"] do
      assert_raise ArgumentError, ~r/CIDRs/, fn -> MediaPorts.parse_config!(cidrs: cidrs) end
    end
  end

  defp start_ports(config) do
    start_supervised!({MediaPorts, [name: :"media_ports_#{System.unique_integer([:positive])}"] ++ config})
  end

  defp free_port do
    probe = start_supervised!({MediaPorts, name: :media_ports_probe, port_range: "21000-21099"}, id: :probe)
    {:ok, options} = MediaPorts.checkout(probe)
    :ok = stop_supervised(:probe)
    hd(options[:ice_port_range])
  end

  defp local_ipv4 do
    {:ok, interfaces} = :inet.getifaddrs()

    hd(
      for {_name, options} <- interfaces,
          :loopback not in options[:flags],
          {_, _, _, _} = address <- Keyword.get_values(options, :addr),
          do: address
    )
  end
end
