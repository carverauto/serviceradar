defmodule ServiceRadar.TestSupport.RelayStatusFixtures do
  @moduledoc "Invented status documents of a TURN relay, as `go/pkg/turnrelay` writes them."

  @doc ~s(A complete document. `changes` maps a path, such as `["client_udp", "packets_in"]`, to a value.)
  @spec document(map()) :: map()
  def document(changes \\ %{}) do
    Enum.reduce(changes, base(), fn {path, value}, document ->
      put_in(document, path, value)
    end)
  end

  defp base do
    %{
      "instance" => "relay-a",
      "started_at" => "2026-12-01T08:00:00.123456789Z",
      "ready" => true,
      "draining" => false,
      "allocations" => 6,
      "relay_ports" => %{
        "in_use" => 6,
        "capacity" => 100,
        "refused_allocations" => %{"quota" => 0, "ports" => 0, "draining" => 0}
      },
      "client_udp" => udp(2),
      "relay_udp" => udp(6),
      "client_tcp" => %{
        "connections" => 1,
        "max_connections" => 500,
        "refused_connections" => 0,
        "bytes_in" => 0,
        "bytes_out" => 0
      },
      "auth_rejected" => 0,
      "permissions_refused" => 0,
      "media" => %{
        "resolved" => true,
        "addresses" => 1,
        "age_seconds" => 2.5,
        "stale" => false,
        "lookup_failures" => 0
      },
      "cpu" => %{
        "usage_usec" => 0,
        "periods" => 0,
        "throttled_periods" => 0,
        "throttled_usec" => 0
      }
    }
  end

  defp udp(sockets) do
    %{
      "sockets" => sockets,
      "receive_buffer" => %{"requested_bytes" => 8_388_608, "granted_bytes" => 4_194_304},
      "send_buffer" => %{"requested_bytes" => 8_388_608, "granted_bytes" => 0},
      "receive_drops" => 0,
      "packets_in" => 0,
      "bytes_in" => 0,
      "packets_out" => 0,
      "bytes_out" => 0,
      "send_errors" => 0,
      "denied_in" => 0,
      "denied_out" => 0
    }
  end
end
