defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.ExternalPruneSweepTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.NetworkDiscovery.TopologyGraph.ExternalPruneSweep

  test "does not run when rollout gate is closed" do
    assert {:skipped, :rollout_gate_closed} =
             ExternalPruneSweep.run_step(
               prune_sweep_enabled?: false,
               scan_page_fun: fn _, _, _ -> flunk("must not scan when rollout gate is closed") end,
               delete_items_fun: fn _, _ ->
                 flunk("must not delete when rollout gate is closed")
               end
             )
  end

  test "prunes out-of-set entities, re-checks membership at delete time, paces by budget, resumes watermark, and logs one summary line" do
    state =
      fn ->
        %{
          watermark: nil,
          egress_set: %{
            eligible_asns: MapSet.new([64_500]),
            eligible_prefixes: MapSet.new(["203.0.113.0/24"]),
            has_egress_addresses?: true,
            lookup_fresh?: true
          },
          deleted: %{},
          scanned_cursors: []
        }
      end
      |> Agent.start_link()
      |> elem(1)

    pages = %{
      "external_edges" => [
        %{
          "uid" => "0x1",
          "uid_num" => 1,
          "phase" => "external_edges",
          "kind" => "EGRESSES_TO",
          "src_is_internal" => true,
          "dst_kind" => "ASN",
          "dst_asn" => 64_500
        },
        %{
          "uid" => "0x2",
          "uid_num" => 2,
          "phase" => "external_edges",
          "kind" => "AS_REL_PROVIDER",
          "src_is_internal" => false,
          "dst_kind" => "ASN",
          "dst_asn" => 64_500
        },
        %{
          "uid" => "0x3",
          "uid_num" => 3,
          "phase" => "external_edges",
          "kind" => "IXP_MEMBER",
          "src_is_internal" => false,
          "dst_kind" => "IXP"
        }
      ],
      "prefixes" => [
        %{
          "uid" => "0x10",
          "uid_num" => 16,
          "phase" => "prefixes",
          "entity_id" => "203.0.113.0/24",
          "kind" => "Prefix"
        },
        %{
          "uid" => "0x11",
          "uid_num" => 17,
          "phase" => "prefixes",
          "entity_id" => "198.51.100.0/24",
          "kind" => "Prefix"
        },
        %{
          "uid" => "0x12",
          "uid_num" => 18,
          "phase" => "prefixes",
          "entity_id" => "192.0.2.0/24",
          "kind" => "Prefix"
        }
      ],
      "external_nodes" => [
        %{
          "uid" => "0x20",
          "uid_num" => 32,
          "phase" => "external_nodes",
          "entity_id" => "asn:64500",
          "kind" => "ASN",
          "asn" => 64_500
        },
        %{
          "uid" => "0x21",
          "uid_num" => 33,
          "phase" => "external_nodes",
          "entity_id" => "asn:64599",
          "kind" => "ASN",
          "asn" => 64_599
        },
        %{
          "uid" => "0x22",
          "uid_num" => 34,
          "phase" => "external_nodes",
          "entity_id" => "vantage:probe-1",
          "kind" => "Vantage"
        }
      ]
    }

    scan_fun = fn phase, after_uid, page_size ->
      Agent.update(
        state,
        &Map.update!(&1, :scanned_cursors, fn c -> [{phase, after_uid} | c] end)
      )

      # Simulate entity 198.51.100.0/24 becoming eligible right after scanning the prefixes page.
      if phase == "prefixes" do
        Agent.update(state, fn st ->
          put_in(
            st,
            [:egress_set, :eligible_prefixes],
            MapSet.put(st.egress_set.eligible_prefixes, "198.51.100.0/24")
          )
        end)
      end

      matching =
        pages
        |> Map.fetch!(phase)
        |> Enum.filter(&(&1["uid_num"] > after_uid))

      page_items = Enum.take(matching, page_size)

      next_after =
        case List.last(page_items) do
          nil -> after_uid
          item -> item["uid_num"]
        end

      {:ok,
       %{
         "phase" => phase,
         "items" => page_items,
         "next_after_uid" => next_after,
         "has_more" => length(matching) > page_size
       }}
    end

    delete_fun = fn phase, uids ->
      Agent.update(state, fn st ->
        Map.update!(st, :deleted, fn d -> Map.update(d, phase, uids, &(&1 ++ uids)) end)
      end)

      {:ok, length(uids)}
    end

    wm_store = %{
      load: fn -> Agent.get(state, & &1.watermark) end,
      save: fn wm -> Agent.update(state, &Map.put(&1, :watermark, wm)) end
    }

    opts = [
      prune_sweep_enabled?: true,
      page_size: 10,
      delete_budget: 1,
      scan_page_fun: scan_fun,
      delete_items_fun: delete_fun,
      egress_set_loader: fn -> {:ok, Agent.get(state, & &1.egress_set)} end,
      watermark_store: wm_store
    ]

    # Step 1 hits delete_budget: 1 on external_edges (deletes 0x2, stops at after_uid 2).
    assert {:in_progress, wm1} = ExternalPruneSweep.run_step(opts)
    assert wm1.phase == "external_edges"
    assert wm1.after_uid == 2
    assert wm1.deleted_edges == 1

    # Simulate restart: a fresh run_pass call loads the persisted watermark (after_uid: 2)
    # and does NOT re-scan uid 1 or 2.
    log =
      capture_log([level: :info], fn ->
        assert {:pass_complete, summary} = ExternalPruneSweep.run_pass(opts)
        assert summary.pass_id == 1
        assert summary.deleted_edges == 2
        assert summary.deleted_prefixes == 1
        assert summary.deleted_nodes == 2
        assert summary.deferred == 0
      end)

    assert log =~ "Horizon egress online prune pass complete: pass_id=1"
    assert length(Regex.scan(~r/Horizon egress online prune pass complete:/, log)) == 1

    final = Agent.get(state, & &1)
    assert final.deleted["external_edges"] == ["0x2", "0x3"]
    # 0x11 (198.51.100.0/24) became eligible mid-pass and was NOT deleted!
    assert final.deleted["prefixes"] == ["0x12"]
    assert final.deleted["external_nodes"] == ["0x21", "0x22"]
    # Cursors never re-scanned after_uid 0 for external_edges after restart.
    assert Enum.count(final.scanned_cursors, &(&1 == {"external_edges", 0})) == 1
    assert final.watermark.pass_id == 2
    assert final.watermark.phase == "external_edges"
    assert final.watermark.after_uid == 0
  end

  test "defers lookup-dependent prefix and ASN deletes while lookup_fresh? is false, but still prunes non-projected kinds" do
    deleted = fn -> [] end |> Agent.start_link() |> elem(1)
    wm_agent = fn -> nil end |> Agent.start_link() |> elem(1)

    pages = %{
      "external_edges" => [
        %{
          "uid" => "0x1",
          "uid_num" => 1,
          "phase" => "external_edges",
          "kind" => "AS_REL_PROVIDER"
        },
        %{
          "uid" => "0x2",
          "uid_num" => 2,
          "phase" => "external_edges",
          "kind" => "EGRESSES_TO",
          "src_is_internal" => true,
          "dst_kind" => "ASN",
          "dst_asn" => 64_555
        }
      ],
      "prefixes" => [
        %{
          "uid" => "0x10",
          "uid_num" => 16,
          "phase" => "prefixes",
          "entity_id" => "192.0.2.0/24",
          "kind" => "Prefix"
        }
      ],
      "external_nodes" => [
        %{
          "uid" => "0x20",
          "uid_num" => 32,
          "phase" => "external_nodes",
          "entity_id" => "asn:64555",
          "kind" => "ASN",
          "asn" => 64_555
        },
        %{
          "uid" => "0x21",
          "uid_num" => 33,
          "phase" => "external_nodes",
          "entity_id" => "saas:app-1",
          "kind" => "SaasTarget"
        }
      ]
    }

    stale_egress_set = %{
      eligible_asns: MapSet.new([64_500]),
      eligible_prefixes: MapSet.new(),
      has_egress_addresses?: true,
      lookup_fresh?: false
    }

    opts = [
      prune_sweep_enabled?: true,
      scan_page_fun: fn phase, after_uid, _size ->
        items = Enum.filter(Map.fetch!(pages, phase), &(&1["uid_num"] > after_uid))

        {:ok,
         %{"phase" => phase, "items" => items, "next_after_uid" => after_uid, "has_more" => false}}
      end,
      delete_items_fun: fn phase, uids ->
        Agent.update(deleted, &(&1 ++ Enum.map(uids, fn u -> {phase, u} end)))
        {:ok, length(uids)}
      end,
      egress_set_loader: fn -> {:ok, stale_egress_set} end,
      watermark_store: %{
        load: fn -> Agent.get(wm_agent, & &1) end,
        save: fn wm -> Agent.update(wm_agent, fn _ -> wm end) end
      }
    ]

    assert {:pass_complete, summary} = ExternalPruneSweep.run_pass(opts)
    assert summary.deferred == 3
    assert summary.deleted_edges == 1
    assert summary.deleted_prefixes == 0
    assert summary.deleted_nodes == 1

    assert Agent.get(deleted, & &1) == [
             {"external_edges", "0x1"},
             {"external_nodes", "0x21"}
           ]
  end

  test "keeps in-set router-to-prefix EGRESSES_TO edges, defers out-of-set when lookup is stale, and deletes when fresh" do
    in_set_edge = %{
      "phase" => "external_edges",
      "kind" => "EGRESSES_TO",
      "src_is_internal" => true,
      "dst_kind" => "Prefix",
      "dst_id" => "203.0.113.0/24"
    }

    out_of_set_edge = %{
      "phase" => "external_edges",
      "kind" => "EGRESSES_TO",
      "src_is_internal" => true,
      "dst_kind" => "Prefix",
      "dst_id" => "198.51.100.0/24"
    }

    external_src_edge = %{
      "phase" => "external_edges",
      "kind" => "EGRESSES_TO",
      "src_is_internal" => false,
      "dst_kind" => "Prefix",
      "dst_id" => "203.0.113.0/24"
    }

    fresh_set = %{
      eligible_asns: MapSet.new([64_500]),
      eligible_prefixes: MapSet.new(["203.0.113.0/24"]),
      has_egress_addresses?: true,
      lookup_fresh?: true
    }

    stale_set = %{fresh_set | lookup_fresh?: false}

    assert ExternalPruneSweep.classify_item(in_set_edge, fresh_set) == :keep
    assert ExternalPruneSweep.classify_item(out_of_set_edge, fresh_set) == :delete
    assert ExternalPruneSweep.classify_item(out_of_set_edge, stale_set) == :defer
    assert ExternalPruneSweep.classify_item(external_src_edge, fresh_set) == :delete
  end
end
