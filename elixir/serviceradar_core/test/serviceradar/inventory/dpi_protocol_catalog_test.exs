defmodule ServiceRadar.Inventory.DpiProtocolCatalogTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DpiProtocolCatalog

  @tag :visibility
  test "maps known IT, management, discovery, media, and OT/ICS protocols" do
    expected = [
      {"http1", "it", "standard"},
      {"http2", "it", "standard"},
      {"tls", "it", "standard"},
      {"dns", "it", "standard"},
      {"ssh", "management", "elevated"},
      {"ftp", "it", "elevated"},
      {"quic", "it", "standard"},
      {"mqtt", "iot_media", "standard"},
      {"bittorrent", "it", "elevated"},
      {"dhcp", "discovery", "standard"},
      {"dhcpv6", "discovery", "standard"},
      {"gnmi.candidate", "management", "elevated"},
      {"dhcpv4_asset", "discovery", "standard"},
      {"ssdp_upnp", "discovery", "standard"},
      {"rtsp_onvif", "iot_media", "standard"},
      {"ipp_jetdirect", "iot_media", "standard"},
      {"sip_sdp", "iot_media", "standard"},
      {"modbus_tcp", "ot_ics", "critical"},
      {"bacnet_ip", "ot_ics", "critical"},
      {"s7comm", "ot_ics", "critical"},
      {"dnp3", "ot_ics", "critical"},
      {"enip", "ot_ics", "critical"},
      {"opcua", "ot_ics", "critical"},
      {"iec104", "ot_ics", "critical"},
      {"profinet", "ot_ics", "critical"}
    ]

    for {key, category, sensitivity} <- expected do
      entry = DpiProtocolCatalog.lookup(key)
      assert entry.key == key
      assert entry.category == category
      assert entry.sensitivity == sensitivity
      assert is_binary(entry.label) and entry.label != ""
    end

    assert DpiProtocolCatalog.ot_ics?("modbus_tcp")
    assert DpiProtocolCatalog.ot_ics?("s7comm")
    refute DpiProtocolCatalog.ot_ics?("tls")

    assert DpiProtocolCatalog.sensitive_management?("ssh")
    assert DpiProtocolCatalog.sensitive_management?("gnmi.candidate")
    refute DpiProtocolCatalog.sensitive_management?("dhcp")
  end

  @tag :visibility
  test "provides safe dynamic fallback for unknown validated keys and rejects invalid keys" do
    unknown = DpiProtocolCatalog.lookup("CUSTOM.Proto_v2")
    assert unknown.key == "custom.proto_v2"
    assert unknown.label == "Custom Proto V2"
    assert unknown.category == "other"
    assert unknown.sensitivity == "standard"

    assert :error == DpiProtocolCatalog.normalize_key("")
    assert :error == DpiProtocolCatalog.normalize_key("..bad")
    assert :error == DpiProtocolCatalog.normalize_key(".leading")
    assert :error == DpiProtocolCatalog.normalize_key("trailing.")
    assert :error == DpiProtocolCatalog.normalize_key("bad space")
    assert :error == DpiProtocolCatalog.normalize_key("bad$char")
    assert :error == DpiProtocolCatalog.normalize_key(String.duplicate("a", 49))
  end
end
