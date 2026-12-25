defmodule ServiceRadar.Observability.ReverseDnsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Observability.ReverseDns

  test "parse_ip accepts IPv4, IPv6, CIDR, and IPv6 zone-ID suffixes" do
    assert {:ok, {192, 0, 2, 1}} = ReverseDns.parse_ip("192.0.2.1")
    assert {:ok, {192, 0, 2, 1}} = ReverseDns.parse_ip(" 192.0.2.1/24 ")
    assert {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} = ReverseDns.parse_ip("::1")
    assert {:ok, {0xFE80, 0, 0, 0, 0, 0, 0, 1}} = ReverseDns.parse_ip("fe80::1%eth0")
    assert {:ok, {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1}} = ReverseDns.parse_ip("2001:db8::1%eth0/64")
    assert {:ok, {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1}} = ReverseDns.parse_ip("2001:db8::1/64")
    assert {:error, "invalid_ip"} = ReverseDns.parse_ip("not-an-ip")
  end

  test "normalize_hostname strips trailing dots and rejects blanks" do
    assert {:ok, "router.lan"} = ReverseDns.normalize_hostname("router.lan.")
    assert {:ok, "router.lan"} = ReverseDns.normalize_hostname(~c"router.lan")
    assert {:error, "blank_hostname"} = ReverseDns.normalize_hostname("   ")
  end

  test "usable_hostname? rejects the IP itself and zone-suffixed IP literals" do
    assert ReverseDns.usable_hostname?("core-sw.example.com", "192.0.2.1")
    refute ReverseDns.usable_hostname?("192.0.2.1", "192.0.2.1")
    refute ReverseDns.usable_hostname?("fe80::1%eth0", "fe80::1")
    refute ReverseDns.usable_hostname?("2001:db8::1%eth0/64", "2001:db8::1")
    refute ReverseDns.usable_hostname?("", "192.0.2.1")
  end

  test "missing_or_ip_hostname? is true for blank or IP-shaped names including zone-IDs" do
    assert ReverseDns.missing_or_ip_hostname?(nil, "192.0.2.1")
    assert ReverseDns.missing_or_ip_hostname?("", "192.0.2.1")
    assert ReverseDns.missing_or_ip_hostname?("192.0.2.1", "192.0.2.1")
    assert ReverseDns.missing_or_ip_hostname?("fe80::1%eth0", "fe80::1")
    assert ReverseDns.missing_or_ip_hostname?("2001:db8::1%eth0/64", "2001:db8::1")
    refute ReverseDns.missing_or_ip_hostname?("leaf-01", "192.0.2.1")
  end

  test "lookup_status honors an injected resolver and timeout" do
    resolver = fn _tuple -> {:ok, "edge-gw.example"} end

    assert {"edge-gw.example", "ok", nil} =
             ReverseDns.lookup_status("10.1.2.3", resolver: resolver, timeout_ms: 200)
  end

  test "lookup_status records resolver errors" do
    resolver = fn _tuple -> {:error, :nxdomain} end

    assert {nil, "error", error} =
             ReverseDns.lookup_status("10.1.2.3", resolver: resolver, timeout_ms: 200)

    assert error =~ "nxdomain"
  end
end
