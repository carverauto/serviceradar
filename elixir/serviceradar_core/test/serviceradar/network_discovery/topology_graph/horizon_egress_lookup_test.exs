defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.HorizonEgressLookupTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkDiscovery.TopologyGraph.HorizonEgressLookup

  test "chunks requests to 64 entries, parses covered/not_covered/outages, and refreshes on input or generation change" do
    table = :"horizon_lookup_test_#{System.unique_integer([:positive])}"
    calls = fn -> [] end |> Agent.start_link() |> elem(1)

    addresses = for i <- 1..70, do: "203.0.113.#{i}"
    asns = [64_500, 64_501]

    http_post = fn url, body, _headers, _opts ->
      Agent.update(calls, &[%{url: url, body: body} | &1])

      addr_entries =
        Enum.map(body["addresses"], fn
          "203.0.113.1" ->
            %{
              "address" => "203.0.113.1",
              "status" => "covered",
              "covering_prefix" => %{
                "prefix" => "203.0.113.0/24",
                "rtbh_active" => false,
                "rpki" => %{
                  "status" => "evaluated",
                  "origins" => [
                    %{"origin_asn" => 64_502, "status" => "valid", "max_length" => 24}
                  ]
                }
              },
              "origin_asns" => [
                %{"asn" => 64_502, "as_name" => "Example Origin", "country_code" => "US"}
              ]
            }

          other ->
            %{"address" => other, "status" => "not_covered"}
        end)

      asn_entries =
        Enum.map(body["asns"], fn
          64_501 -> %{"asn" => 64_501, "outages" => [%{"id" => "out-1", "status" => "active"}]}
          asn -> %{"asn" => asn, "outages" => []}
        end)

      {:ok,
       %{
         status: 200,
         body: %{
           "rpki_stale" => false,
           "asns" => asn_entries,
           "prefixes" => [],
           "addresses" => addr_entries
         }
       }}
    end

    base_opts = [
      cache_table: table,
      now: ~U[2026-11-25 00:00:00Z],
      egress_scope: %{asns: asns, prefixes: ["203.0.113.0/24"], addresses: addresses},
      snapshot_generation: "2026-11-25T00:00:00Z",
      upstream_resolver: fn ->
        {:ok, %{base_url: "https://horizon.example.net", api_key: "secret"}}
      end,
      http_post: http_post
    ]

    # Verify fetch_status chunks > 64 addresses into bounded <= 64-entry batches.
    chunk_calls = fn -> [] end |> Agent.start_link() |> elem(1)

    assert {:ok, chunked} =
             HorizonEgressLookup.fetch_status(addresses, asns,
               now: ~U[2026-11-25 00:00:00Z],
               upstream_resolver: fn ->
                 {:ok, %{base_url: "https://horizon.example.net", api_key: "secret"}}
               end,
               http_post: fn url, body, headers, req_opts ->
                 Agent.update(chunk_calls, &[%{url: url, body: body} | &1])
                 http_post.(url, body, headers, req_opts)
               end
             )

    recorded_chunks = Agent.get(chunk_calls, &Enum.reverse/1)
    assert length(recorded_chunks) == 2

    assert Enum.all?(
             recorded_chunks,
             &(length(&1.body["addresses"]) <= 64 and length(&1.body["asns"]) <= 64)
           )

    assert MapSet.equal?(chunked.prefixes, MapSet.new(["203.0.113.0/24"]))
    assert MapSet.equal?(chunked.origin_asns, MapSet.new([64_502]))

    # Now verify ensure_egress_set caches within a generation and refreshes on a new generation.
    Agent.update(calls, fn _ -> [] end)

    assert {:ok, egress_set, meta1} = HorizonEgressLookup.ensure_egress_set(base_opts)
    assert meta1.lookup_ran? == true
    assert meta1.lookup_succeeded? == true
    assert egress_set.lookup_fresh? == true
    assert MapSet.equal?(egress_set.eligible_prefixes, MapSet.new(["203.0.113.0/24"]))
    assert MapSet.equal?(egress_set.eligible_asns, MapSet.new([64_500, 64_501, 64_502]))

    first_calls = Agent.get(calls, &Enum.reverse/1)
    assert length(first_calls) == 1

    asn_64501_node = Enum.find(meta1.lookup_nodes, &(&1.id == "asn:64501"))
    assert asn_64501_node.outage_state == "confirmed_outage"

    asn_64502_node = Enum.find(meta1.lookup_nodes, &(&1.id == "asn:64502"))
    assert asn_64502_node.label == "Example Origin"
    assert asn_64502_node.country_code == "US"

    # Same inputs + same snapshot generation hits cache without another HTTP request.
    assert {:ok, _set2, meta2} = HorizonEgressLookup.ensure_egress_set(base_opts)
    assert meta2.lookup_ran? == false
    assert length(Agent.get(calls, & &1)) == 1

    # New snapshot generation triggers one refresh.
    assert {:ok, _set3, meta3} =
             HorizonEgressLookup.ensure_egress_set(
               Keyword.put(base_opts, :snapshot_generation, "2026-11-25T00:05:00Z")
             )

    assert meta3.lookup_ran? == true
    assert length(Agent.get(calls, & &1)) == 2
  end

  test "preserves last successful lookup result and marks lookup_fresh? false on failure without widening" do
    table = :"horizon_lookup_fail_#{System.unique_integer([:positive])}"

    ok_post = fn _url, _body, _headers, _opts ->
      {:ok,
       %{
         status: 200,
         body: %{
           "rpki_stale" => false,
           "asns" => [%{"asn" => 64_500, "outages" => []}],
           "prefixes" => [],
           "addresses" => [
             %{
               "address" => "203.0.113.10",
               "status" => "covered",
               "covering_prefix" => %{
                 "prefix" => "203.0.113.0/24",
                 "rtbh_active" => false,
                 "rpki" => %{
                   "status" => "evaluated",
                   "origins" => [%{"origin_asn" => 64_505, "status" => "valid"}]
                 }
               },
               "origin_asns" => [%{"asn" => 64_505, "as_name" => "ISP-A"}]
             }
           ]
         }
       }}
    end

    opts = [
      cache_table: table,
      egress_scope: %{asns: [64_500], prefixes: ["203.0.113.0/24"], addresses: ["203.0.113.10"]},
      snapshot_generation: "2026-11-25T00:00:00Z",
      upstream_resolver: fn ->
        {:ok, %{base_url: "https://horizon.example.net", api_key: "secret"}}
      end,
      http_post: ok_post
    ]

    assert {:ok, set1, _} = HorizonEgressLookup.ensure_egress_set(opts)
    assert set1.lookup_fresh? == true
    assert MapSet.member?(set1.eligible_prefixes, "203.0.113.0/24")
    assert MapSet.member?(set1.eligible_asns, 64_505)

    # Now an egress address is added and Horizon returns 503.
    fail_opts =
      opts
      |> Keyword.put(:egress_scope, %{
        asns: [64_500, 64_501],
        prefixes: ["203.0.113.0/24", "198.51.100.0/24"],
        addresses: ["203.0.113.10", "198.51.100.20"]
      })
      |> Keyword.put(:http_post, fn _u, _b, _h, _o -> {:ok, %{status: 503, body: ""}} end)

    assert {:ok, set2, meta2} = HorizonEgressLookup.ensure_egress_set(fail_opts)
    assert meta2.lookup_ran? == true
    assert meta2.lookup_succeeded? == false
    assert set2.lookup_fresh? == false
    assert MapSet.equal?(set2.eligible_prefixes, MapSet.new(["203.0.113.0/24"]))
    assert MapSet.equal?(set2.eligible_asns, MapSet.new([64_500, 64_501, 64_505]))
  end

  test "validate_base_url enforces HTTPS and blocks loopback and metadata hosts" do
    assert {:ok, "https://horizon.example.net"} =
             HorizonEgressLookup.validate_base_url("https://horizon.example.net/")

    assert {:error, :invalid_upstream_url} =
             HorizonEgressLookup.validate_base_url("http://horizon.example.net")

    assert {:error, :invalid_upstream_url} =
             HorizonEgressLookup.validate_base_url("https://127.0.0.1:8443")

    assert {:error, :invalid_upstream_url} =
             HorizonEgressLookup.validate_base_url("https://169.254.169.254")

    assert {:error, :invalid_upstream_url} =
             HorizonEgressLookup.validate_base_url("https://metadata.google.internal")
  end
end
