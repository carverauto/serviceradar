defmodule ServiceRadar.Edge.SweepProjectionResultsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.SweepProjection
  alias Serviceradar.Edge.V1.SweepHostObservationV1
  alias Serviceradar.Edge.V1.SweepIcmpSummaryV1
  alias Serviceradar.Edge.V1.SweepObservationBatchV1
  alias Serviceradar.Edge.V1.SweepTestV1

  defp result(mac) do
    batch = %SweepObservationBatchV1{
      observed_at_unix_nano: 1_781_222_400_000_000_000,
      tested_checks: [%SweepTestV1{mode: :SWEEP_MODE_ICMP, protocol: :TRANSPORT_PROTOCOL_ICMP}],
      hosts: [
        %SweepHostObservationV1{
          address: <<192, 0, 2, 10>>,
          icmp: %SweepIcmpSummaryV1{outcome: :SWEEP_MODE_OUTCOME_SUCCESS, target_reached: true},
          mac: mac
        }
      ]
    }

    [result] =
      batch
      |> SweepObservationBatchV1.encode()
      |> SweepObservationBatchV1.decode()
      |> SweepProjection.results()

    assert %{"host_ip" => "192.0.2.10", "available" => true} = result
    result
  end

  test "the agent's MAC reaches the host result in its normalized form" do
    assert result(<<0x00, 0x00, 0x5E, 0x00, 0x53, 0x0A>>)["mac"] == "00005E00530A"
  end

  test "a host with no MAC, or one that names no interface, has no mac key" do
    for mac <- [
          "",
          <<0, 0, 0, 0, 0, 0>>,
          <<0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF>>,
          <<0x01, 0x00, 0x5E, 0x00, 0x53, 0x0A>>
        ] do
      refute Map.has_key?(result(mac), "mac")
    end
  end
end
