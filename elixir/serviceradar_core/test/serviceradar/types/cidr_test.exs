defmodule ServiceRadar.Types.CidrTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Types.Cidr

  describe "dump_to_embedded/2" do
    test "dumps string CIDRs to JSON-encodable normalized strings and round-trips through cast_input/3" do
      for {input, expected} <- [
            {"192.0.2.0/24", "192.0.2.0/24"},
            {"198.51.100.10", "198.51.100.10/32"},
            {"2001:db8::/32", "2001:db8::/32"}
          ] do
        assert {:ok, dumped} = Ash.Type.dump_to_embedded(Cidr, input)
        assert dumped == expected
        assert {:ok, json} = Jason.encode(dumped)
        assert {:ok, decoded} = Jason.decode(json)
        assert {:ok, ^expected} = Ash.Type.cast_input(Cidr, decoded, [])
      end
    end

    test "dumps Postgrex.INET structs to JSON-encodable strings and round-trips through cast_input/3" do
      ipv4 = %Postgrex.INET{address: {192, 0, 2, 0}, netmask: 24}
      ipv6 = %Postgrex.INET{address: {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0}, netmask: 32}

      for {inet, expected} <- [{ipv4, "192.0.2.0/24"}, {ipv6, "2001:db8::/32"}] do
        assert {:ok, dumped} = Ash.Type.dump_to_embedded(Cidr, inet)
        assert dumped == expected
        assert {:ok, json} = Jason.encode(dumped)
        assert {:ok, decoded} = Jason.decode(json)
        assert {:ok, ^expected} = Ash.Type.cast_input(Cidr, decoded, [])
      end
    end

    test "returns {:ok, nil} for nil" do
      assert {:ok, nil} = Ash.Type.dump_to_embedded(Cidr, nil)
      assert {:ok, "null"} = Jason.encode(nil)
      assert {:ok, nil} = Ash.Type.cast_input(Cidr, nil, [])
    end

    test "returns :error for invalid values" do
      for invalid <- ["not-a-cidr", "192.0.2.0/33", "", 123, %{}] do
        assert :error = Ash.Type.dump_to_embedded(Cidr, invalid)
      end
    end
  end

  describe "cast_from_untrusted_embedded/2" do
    test "accepts addresses and CIDRs and returns the normalized string" do
      for {input, expected} <- [
            {"192.0.2.0/24", "192.0.2.0/24"},
            {"198.51.100.10", "198.51.100.10/32"},
            {" 203.0.113.0/24 ", "203.0.113.0/24"},
            {"2001:db8::/32", "2001:db8::/32"},
            {"2001:DB8::1", "2001:db8::1/128"}
          ] do
        assert Ash.Type.cast_from_untrusted_embedded(Cidr, input, []) == {:ok, expected}
      end
    end

    test "returns :error for every other value" do
      for invalid <- [
            "",
            " ",
            "not-a-cidr",
            "192.0.2.0/33",
            "192.0.2.0/-1",
            "192.0.2.0/24/24",
            "192.0.2.0/24 or true",
            "2001:db8::/129",
            "192.0.2.0/24\0",
            <<255, 254>>,
            5,
            1.5,
            true,
            :cidr,
            {192, 0, 2, 0},
            [],
            ["192.0.2.0/24"],
            %{},
            %{"address" => "192.0.2.0", "netmask" => 24}
          ] do
        assert Ash.Type.cast_from_untrusted_embedded(Cidr, invalid, []) == :error
      end
    end

    test "reads back what dump_to_embedded/2 wrote for a loaded value" do
      ipv4 = %Postgrex.INET{address: {192, 0, 2, 0}, netmask: 24}
      ipv6 = %Postgrex.INET{address: {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 0}, netmask: 32}

      for {inet, expected} <- [{ipv4, "192.0.2.0/24"}, {ipv6, "2001:db8::/32"}] do
        assert {:ok, loaded} = Ash.Type.cast_stored(Cidr, inet, [])
        assert {:ok, dumped} = Ash.Type.dump_to_embedded(Cidr, loaded)
        assert {:ok, decoded} = dumped |> Jason.encode!() |> Jason.decode()
        assert Ash.Type.cast_from_untrusted_embedded(Cidr, decoded, []) == {:ok, expected}
      end
    end
  end
end
