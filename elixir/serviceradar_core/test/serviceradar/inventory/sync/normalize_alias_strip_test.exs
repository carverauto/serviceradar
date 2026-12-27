defmodule ServiceRadar.Inventory.Sync.NormalizeAliasStripTest do
  @moduledoc """
  A refused address takes every alias input naming it, however the address is spelled. RFC 4291
  section 2.2 makes `2001:db8::1` and `2001:db8:0:0:0:0:0:1` one address; documentation
  addresses only (RFC 3849, RFC 5737).
  """

  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.Sync.Normalize

  test "an expanded IPv6 alias of a compressed refused address is stripped" do
    metadata = %{
      "_alias_last_seen_ip" => "2001:DB8:0:0:0:0:0:1",
      "ip_alias:2001:db8:0:0:0:0:0:1" => "seen",
      "alt_ip:2001:db8::2" => "kept",
      "hostname" => "host01.example.com"
    }

    assert Normalize.strip_ip_alias_inputs(metadata, "2001:db8::1") == %{
             "alt_ip:2001:db8::2" => "kept",
             "hostname" => "host01.example.com"
           }
  end

  test "an IPv4 alias is stripped only when it names the refused address" do
    metadata = %{"ip_alias:192.0.2.10" => "seen", "ip_alias:192.0.2.11" => "kept"}

    assert Normalize.strip_ip_alias_inputs(metadata, " 192.0.2.10 ") == %{
             "ip_alias:192.0.2.11" => "kept"
           }
  end
end
