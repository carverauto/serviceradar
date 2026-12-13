defmodule ServiceRadar.Camera.RetentionCalculatorTest do
  use ExUnit.Case, async: true

  alias Ash.Error.Forbidden
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.CameraRecordingPolicies
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Camera.RecordingHolds
  alias ServiceRadar.Camera.RetentionCalculator

  @gb 1_000_000_000
  @rel_tol 1.0e-6

  describe "calculate_object_retention/2 F5 published test vectors V1-V6" do
    test "satisfies vectors V1 through V6 within 1e-6 relative tolerance" do
      # V1: one policy rate 108 GB/day, ret 30; available 400 GB -> T = 3.703704, binds capacity
      v1 =
        RetentionCalculator.calculate_object_retention(
          [%{id: "p1", rate_bytes_per_day: 108 * @gb, retention_days: 30}],
          %{available_bytes: 400 * @gb}
        )

      assert_rel_close(v1.capacity_days, 3.703704)
      [v1_p] = v1.policies
      assert_rel_close(v1_p.effective_days, 3.703704)
      assert v1_p.binding_bound == :capacity
      assert v1.archiving_paused? == false

      # V2: as V1 with available 1,600 GB -> T = 14.814815, binds capacity
      v2 =
        RetentionCalculator.calculate_object_retention(
          [%{id: "p1", rate_bytes_per_day: 108 * @gb, retention_days: 30}],
          %{available_bytes: 1_600 * @gb}
        )

      assert_rel_close(v2.capacity_days, 14.814815)
      [v2_p] = v2.policies
      assert_rel_close(v2_p.effective_days, 14.814815)
      assert v2_p.binding_bound == :capacity

      # V3: A: rate 50 GB/day, ret 7; B: rate 20 GB/day, ret 60; available 1,000 GB
      # -> T = 32.5; A effective 7 (time); B effective 32.5 (capacity)
      v3 =
        RetentionCalculator.calculate_object_retention(
          [
            %{id: "A", rate_bytes_per_day: 50 * @gb, retention_days: 7},
            %{id: "B", rate_bytes_per_day: 20 * @gb, retention_days: 60}
          ],
          %{available_bytes: 1_000 * @gb}
        )

      assert_rel_close(v3.capacity_days, 32.5)
      [v3_a, v3_b] = v3.policies
      assert v3_a.id == "A"
      assert v3_a.effective_days == 7
      assert v3_a.binding_bound == :time
      assert v3_b.id == "B"
      assert_rel_close(v3_b.effective_days, 32.5)
      assert v3_b.binding_bound == :capacity

      # V4: one policy rate 10 GB/day, ret 30; available 1,000 GB -> T infinite; effective 30; binds time
      v4 =
        RetentionCalculator.calculate_object_retention(
          [%{id: "p1", rate_bytes_per_day: 10 * @gb, retention_days: 30}],
          %{available_bytes: 1_000 * @gb}
        )

      assert v4.capacity_days == :infinity
      [v4_p] = v4.policies
      assert v4_p.effective_days == 30
      assert v4_p.binding_bound == :time
      assert v4.archiving_paused? == false

      # V5: one policy rate 10 GB/day, ret 30; available 0 (held bytes at low water, below high water)
      # -> T = 0; effective 0; binds capacity; uploads continue until non-reapable reaches high water
      v5 =
        RetentionCalculator.calculate_object_retention(
          [%{id: "p1", rate_bytes_per_day: 10 * @gb, retention_days: 30}],
          %{
            object_budget_mode: :limited,
            hard_limit_bytes: 1_000 * @gb,
            object_low_water_percent: 80,
            object_high_water_percent: 90,
            object_capacity_policy: :reap_oldest,
            non_reapable_bytes: 800 * @gb
          }
        )

      assert v5.available_bytes == 0
      assert v5.capacity_days == 0.0
      [v5_p] = v5.policies
      assert v5_p.effective_days == 0.0
      assert v5_p.binding_bound == :capacity
      assert v5.archiving_paused? == false

      # At object high water (900 GB non-reapable), uploads pause for capacity.
      v5_high =
        RetentionCalculator.calculate_object_retention(
          [%{id: "p1", rate_bytes_per_day: 10 * @gb, retention_days: 30}],
          %{
            object_budget_mode: :limited,
            hard_limit_bytes: 1_000 * @gb,
            object_low_water_percent: 80,
            object_high_water_percent: 90,
            object_capacity_policy: :reap_oldest,
            non_reapable_bytes: 900 * @gb
          }
        )

      assert v5_high.archiving_paused? == true

      # V6: one policy rate 20 GB/day, ret unlimited; available 500 GB -> T = 25; effective 25; binds capacity
      v6 =
        RetentionCalculator.calculate_object_retention(
          [%{id: "p1", rate_bytes_per_day: 20 * @gb, retention_days: :unlimited}],
          %{available_bytes: 500 * @gb}
        )

      assert_rel_close(v6.capacity_days, 25.0)
      [v6_p] = v6.policies
      assert_rel_close(v6_p.effective_days, 25.0)
      assert v6_p.binding_bound == :capacity
    end

    test "unlimited object budget mode and 3-branch C3a days_to_capacity" do
      unlimited =
        RetentionCalculator.calculate_object_retention(
          [
            %{id: "finite", rate_bytes_per_day: 50 * @gb, retention_days: 30},
            %{id: "unlim", rate_bytes_per_day: 20 * @gb, retention_days: :unlimited}
          ],
          %{object_budget_mode: :unlimited}
        )

      assert unlimited.capacity_days == :infinity
      assert unlimited.days_to_capacity == :not_filling
      assert unlimited.archiving_paused? == false

      assert Enum.map(unlimited.policies, &{&1.id, &1.effective_days, &1.binding_bound}) == [
               {"finite", 30, :time},
               {"unlim", :unlimited, :unlimited}
             ]

      # Branch 2: reap_oldest uses (high_water_bytes - non_reapable_bytes) / non_reapable_growth
      assert RetentionCalculator.days_to_capacity(%{
               object_budget_mode: :limited,
               object_capacity_policy: :reap_oldest,
               high_water_bytes: 900 * @gb,
               non_reapable_bytes: 200 * @gb,
               non_reapable_growth_bytes_per_day: 0
             }) == :not_filling

      assert_rel_close(
        RetentionCalculator.days_to_capacity(%{
          object_budget_mode: :limited,
          object_capacity_policy: :reap_oldest,
          high_water_bytes: 900 * @gb,
          non_reapable_bytes: 200 * @gb,
          non_reapable_growth_bytes_per_day: 100 * @gb
        }),
        7.0
      )

      # Branch 3: stop_archiving or nil uses (hard_limit_bytes - usage_bytes) / total_rate
      for policy <- [:stop_archiving, nil] do
        assert_rel_close(
          RetentionCalculator.days_to_capacity(%{
            object_budget_mode: :limited,
            object_capacity_policy: policy,
            hard_limit_bytes: 1_000 * @gb,
            usage_bytes: 250 * @gb,
            total_rate_bytes_per_day: 50 * @gb
          }),
          15.0
        )
      end
    end
  end

  describe "rate_from_history_or_nominal/1 (C3a)" do
    test "uses max(24h, 7d/7) with >= 24h history, 1.02 nominal estimate below 24h, and unknown without bitrate" do
      measured =
        RetentionCalculator.rate_from_history_or_nominal(%{
          history_seconds: 86_400,
          trailing_24h_bytes: 40 * @gb,
          trailing_7d_bytes: 350 * @gb,
          nominal_bitrate_bps: 4_000_000
        })

      assert measured == %{bytes_per_day: 50.0 * @gb, basis: :measured}

      estimated =
        RetentionCalculator.rate_from_history_or_nominal(%{
          history_seconds: 3_600,
          trailing_24h_bytes: 99 * @gb,
          nominal_bitrate_bps: 4_000_000
        })

      assert estimated.basis == :estimated
      assert_rel_close(estimated.bytes_per_day, 4_000_000 * 86_400 / 8.0 * 1.02)

      assert RetentionCalculator.rate_from_history_or_nominal(%{
               history_seconds: 600,
               nominal_bitrate_bps: nil
             }) == %{bytes_per_day: 0.0, basis: :unknown}
    end
  end

  describe "calculate_pinned_bytes/1, calculate_local_window/1, and C5 time_to_full" do
    test "counts holds once across P1, P3, and P4 per design C1a holds table" do
      # Row 1: overwrite_oldest, 8 GB pending (of which 2 GB held) -> 8 GB total, not 10 GB
      r1 =
        RetentionCalculator.calculate_pinned_bytes(%{
          local_only_full_policy: :overwrite_oldest,
          p1_unarchived_bytes: 8 * @gb
        })

      assert r1.total_pinned_bytes == 8 * @gb

      # Row 2: stop_when_full, 20 GB local-only (of which 5 GB held) -> 20 GB total, not 25 GB
      r2 =
        RetentionCalculator.calculate_pinned_bytes(%{
          local_only_full_policy: :stop_when_full,
          kind_b_local_only_bytes: 20 * @gb,
          held_kind_b_bytes: 5 * @gb
        })

      assert r2.p3 == 20 * @gb
      assert r2.p4 == 0
      assert r2.total_pinned_bytes == 20 * @gb

      # Row 3: overwrite_oldest, 5 GB held local-only -> P3 = 0, P4 = 5 GB
      r3 =
        RetentionCalculator.calculate_pinned_bytes(%{
          local_only_full_policy: :overwrite_oldest,
          kind_b_local_only_bytes: 20 * @gb,
          held_kind_b_bytes: 5 * @gb
        })

      assert r3.p3 == 0
      assert r3.p4 == 5 * @gb
      assert r3.total_pinned_bytes == 5 * @gb
    end

    test "reproduces C1a mixed-member window and C5 pinned-growth time-to-full worked examples" do
      # 90.2 GB budget, 72.2 GB low water, 81.2 GB high water; 500 kB/s archived (24h age), 15 kB/s local-only
      base = %{
        effective_budget_bytes: 90_200_000_000,
        low_water_bytes: 72_200_000_000,
        high_water_bytes: 81_200_000_000,
        archived_rate_bytes_per_sec: 500_000,
        local_only_rate_bytes_per_sec: 15_000,
        max_local_age_mode: :limited,
        max_local_age_seconds: 86_400,
        local_only_max_age_mode: :unlimited,
        local_window_alert_mode: :enabled,
        local_window_alert_seconds: 3_600
      }

      # 1. overwrite_oldest, 0 pinned: archived 24h (max_age), local-only ~22.4d..29.3d (budget), not filling
      m_overwrite =
        RetentionCalculator.calculate_local_window(
          Map.merge(base, %{local_only_full_policy: :overwrite_oldest, pinned_bytes: 0})
        )

      assert m_overwrite.kinds.archived.window_low_seconds == 86_400.0
      assert m_overwrite.kinds.archived.binding_bound == :max_age
      assert m_overwrite.kinds.local_only.binding_bound == :budget
      assert_in_delta m_overwrite.kinds.local_only.window_low_seconds / 86_400, 22.376, 0.05
      assert m_overwrite.time_to_full_seconds == :not_filling

      # 2. stop_when_full, 20 GB pinned: archived 24h at both ends, TTF = (90.2 GB - 20 GB) / 15 kB/s ~= 54.17 days
      m_20gb =
        RetentionCalculator.calculate_local_window(
          Map.merge(base, %{local_only_full_policy: :stop_when_full, pinned_bytes: 20 * @gb})
        )

      assert m_20gb.kinds.archived.window_low_seconds == 86_400.0
      assert m_20gb.kinds.archived.window_high_seconds == 86_400.0
      assert m_20gb.kinds.archived.binding_bound == :max_age
      assert m_20gb.kinds.local_only.binding_bound == :pinned
      assert_in_delta m_20gb.time_to_full_seconds / 86_400, 54.166, 0.05
      assert m_20gb.below_window_alert? == false

      # 3. stop_when_full, 75 GB pinned (between low and high water): 0 to ~3.44 h, alert triggered on low=0
      m_75gb =
        RetentionCalculator.calculate_local_window(
          Map.merge(base, %{
            storage_mode: :local_and_archive,
            local_only_full_policy: :stop_when_full,
            pinned_bytes: 75 * @gb
          })
        )

      assert m_75gb.window_low_seconds == 0.0
      assert_in_delta m_75gb.window_high_seconds / 3_600, 3.444, 0.05
      assert m_75gb.below_window_alert? == true

      # 4. stop_when_full, 82.8 GB pinned (above high water): single 0, TTF ~= 5.71 days
      m_82gb =
        RetentionCalculator.calculate_local_window(
          Map.merge(base, %{
            storage_mode: :local_and_archive,
            local_only_full_policy: :stop_when_full,
            pinned_bytes: 82_800_000_000
          })
        )

      assert m_82gb.window_low_seconds == 0.0
      assert m_82gb.window_high_seconds == 0.0
      assert_in_delta m_82gb.time_to_full_seconds / 86_400, 5.709, 0.05

      # 5. C5 age ceiling stops pinned growth: stop_when_full, 7d local_only_max_age, 15 kB/s, 1.3 GB on disk
      m_capped =
        RetentionCalculator.calculate_local_window(%{
          effective_budget_bytes: 90_200_000_000,
          local_only_rate_bytes_per_sec: 15_000,
          local_only_full_policy: :stop_when_full,
          local_only_max_age_mode: :limited,
          local_only_max_age_seconds: 604_800,
          pinned_bytes: 1_300_000_000,
          current_p3_bytes: 1_300_000_000
        })

      assert m_capped.time_to_full_seconds == :not_filling
    end

    test "detects block-cap binding bound and reports rate statuses cleanly" do
      # 1 TiB volume (~840 GB budget), 120 kbit/s camera (15 kB/s, 320 blocks/day), max_blocks 131,072
      block_capped =
        RetentionCalculator.calculate_local_window(%{
          storage_mode: :local_only,
          effective_budget_bytes: 923_589_767_332,
          local_only_full_policy: :overwrite_oldest,
          local_only_max_age_mode: :unlimited,
          r15m_bytes_per_sec: 15_000,
          history_seconds: 3_600,
          max_blocks: 131_072,
          block_rate_per_sec: 320 / 86_400
        })

      assert block_capped.block_cap_binds? == true
      assert block_capped.binding_bound == :block_cap
      assert_in_delta block_capped.block_cap_seconds / 86_400, 409.6, 0.1

      # Not recording when enabled_policy_count == 0
      not_rec = RetentionCalculator.calculate_local_window(%{enabled_policy_count: 0})
      assert not_rec.status == :not_recording
      assert not_rec.binding_bound == :not_recording

      # Estimated when < 15m history with nominal bitrate
      est =
        RetentionCalculator.calculate_local_window(%{
          history_seconds: 300,
          estimated_bitrate_bps: 4_000_000,
          enabled_policy_count: 1
        })

      assert est.status == :estimated
      assert est.rate_bytes_per_sec == 500_000.0

      # No recent ingest when 15m rate is 0 but 6h rate > 0
      stale =
        RetentionCalculator.calculate_local_window(%{
          history_seconds: 7_200,
          r15m_bytes_per_sec: 0,
          r6h_bytes_per_sec: 250_000,
          enabled_policy_count: 1
        })

      assert stale.status == :no_recent_ingest
      assert stale.rate_bytes_per_sec == 250_000.0
    end
  end

  describe "usage_summary/1 authorization and loader aggregation" do
    test "enforces settings.recording.view|manage|operate and aggregates receipts and blocks" do
      unpermitted = %{id: "u-none", role: :viewer, permissions: MapSet.new()}
      assert {:error, %Forbidden{}} = RetentionCalculator.usage_summary(actor: unpermitted)

      viewer = %{
        id: "u-view",
        role: :viewer,
        permissions: MapSet.new(["settings.recording.view"])
      }

      now = ~U[2026-11-16 12:00:00Z]
      binding_id = "00000000-0000-4000-8000-000000000077"
      storage_id = "00000000-0000-4000-8000-000000000088"

      settings = %{
        RecordingArchiveSettings.default_settings()
        | active_archive_binding_id: binding_id,
          archive_enabled: true,
          archive_retention_mode: :limited,
          archive_retention_days: 1,
          max_local_age_mode: :limited,
          max_local_age_seconds: 172_800
      }

      receipts = [
        %{
          verified_at: DateTime.shift(now, hour: -2),
          objects: [%{"length" => 1_000_000}, %{"length" => 2_000_000}]
        },
        %{
          verified_at: DateTime.shift(now, day: -2),
          objects: [%{"length" => 4_000_000}]
        }
      ]

      blocks = [
        %{storage_id: storage_id, inserted_at: DateTime.shift(now, minute: -5)},
        %{storage_id: storage_id, inserted_at: DateTime.shift(now, hour: -1)}
      ]

      assert {:ok, summary} =
               RetentionCalculator.usage_summary(
                 actor: viewer,
                 now: now,
                 loaders: %{
                   settings_loader: fn -> {:ok, settings} end,
                   receipts_loader: fn ^binding_id -> {:ok, receipts} end,
                   blocks_loader: fn -> {:ok, blocks} end
                 }
               )

      assert summary.archive.archive_used_bytes == 7_000_000
      assert summary.archive.archived_block_count == 2
      assert summary.archive.archived_object_count == 3
      assert summary.archive.trailing_24h_bytes == 3_000_000
      assert summary.archive.trailing_7d_bytes == 7_000_000
      assert summary.archive.rate_basis == :measured
      assert summary.archive.measured_rate_bytes_per_day == 3_000_000.0
      assert summary.local_blocks.total_reserved_blocks == 2
      assert summary.local_blocks.trailing_15m_blocks == 1
      assert summary.local_blocks.trailing_6h_blocks == 2
      assert summary.shorter_archive_than_local? == true
      assert summary.object_retention_enforced? == false
    end

    test "sums usage across all bindings sharing {endpoint, bucket}, excludes deleted catalog entries, and reports other buckets separately (C3a)" do
      viewer = %{
        id: "u-bucket-view",
        role: :viewer,
        permissions: MapSet.new(["settings.recording.view"])
      }

      now = ~U[2026-11-16 12:00:00Z]
      b_prev_same = "00000000-0000-4000-8000-000000000101"
      b_active_same = "00000000-0000-4000-8000-000000000102"
      b_other_bucket = "00000000-0000-4000-8000-000000000103"
      storage_id = "00000000-0000-4000-8000-000000000201"

      bindings = [
        %{
          id: b_prev_same,
          endpoint: "https://objects.example.com",
          bucket: "recordings-shared",
          namespace: "recordings/v1"
        },
        %{
          id: b_active_same,
          endpoint: "https://objects.example.com",
          bucket: "recordings-shared",
          namespace: "recordings/v2"
        },
        %{
          id: b_other_bucket,
          endpoint: "https://objects.example.com",
          bucket: "recordings-retired",
          namespace: "recordings/v1"
        }
      ]

      settings = %{
        RecordingArchiveSettings.default_settings()
        | active_archive_binding_id: b_active_same,
          archive_enabled: true,
          object_budget_mode: :limited,
          object_budget_bytes: 100_000_000,
          object_capacity_policy: :reap_oldest,
          local_only_full_policy: :stop_when_full
      }

      k_verified_old_gen = String.duplicate("1", 64)
      k_deleting_active = String.duplicate("2", 64)
      k_pending_active = String.duplicate("3", 64)
      k_deleted_active = String.duplicate("4", 64)
      k_quarantine_same = String.duplicate("5", 64)
      k_other_bucket = String.duplicate("6", 64)

      receipts = [
        %{
          id: "00000000-0000-4000-8000-000000000301",
          storage_id: storage_id,
          block_key: k_verified_old_gen,
          archive_binding_id: b_prev_same,
          verified_at: DateTime.shift(now, hour: -4),
          objects: [%{"length" => 3_000_000}, %{"length" => 1_000_000}]
        },
        %{
          id: "00000000-0000-4000-8000-000000000302",
          storage_id: storage_id,
          block_key: k_deleting_active,
          archive_binding_id: b_active_same,
          verified_at: DateTime.shift(now, hour: -30),
          objects: [%{"length" => 2_500_000}]
        },
        # Append-only receipt for an already-deleted archive copy must NOT count in usage.
        %{
          id: "00000000-0000-4000-8000-000000000303",
          storage_id: storage_id,
          block_key: k_deleted_active,
          archive_binding_id: b_active_same,
          verified_at: DateTime.shift(now, day: -3),
          objects: [%{"length" => 9_000_000}]
        },
        %{
          id: "00000000-0000-4000-8000-000000000304",
          storage_id: storage_id,
          block_key: k_other_bucket,
          archive_binding_id: b_other_bucket,
          verified_at: DateTime.shift(now, hour: -6),
          objects: [%{"length" => 8_000_000}, %{"length" => 500_000}]
        }
      ]

      catalog_entries = [
        %{
          id: "00000000-0000-4000-8000-000000000401",
          storage_id: storage_id,
          block_key: k_verified_old_gen,
          local_state: :present,
          archive_state: :verified,
          archive_binding_id: b_prev_same,
          nvr_archive_receipt_id: "00000000-0000-4000-8000-000000000301",
          media_bytes: 3_800_000,
          sealed_at: DateTime.shift(now, minute: -10),
          archived_at: DateTime.shift(now, hour: -4)
        },
        %{
          id: "00000000-0000-4000-8000-000000000402",
          storage_id: storage_id,
          block_key: k_deleting_active,
          local_state: :reclaimed,
          archive_state: :deleting,
          archive_binding_id: b_active_same,
          nvr_archive_receipt_id: "00000000-0000-4000-8000-000000000302",
          media_bytes: 2_400_000,
          sealed_at: DateTime.shift(now, hour: -30),
          archived_at: DateTime.shift(now, hour: -30)
        },
        %{
          id: "00000000-0000-4000-8000-000000000403",
          storage_id: storage_id,
          block_key: k_pending_active,
          local_state: :present,
          archive_state: :pending,
          archive_binding_id: b_active_same,
          media_bytes: 1_500_000,
          sealed_at: DateTime.shift(now, minute: -2)
        },
        %{
          id: "00000000-0000-4000-8000-000000000404",
          storage_id: storage_id,
          block_key: k_deleted_active,
          local_state: :present,
          archive_state: :deleted,
          archive_deleted_reason: :object_capacity,
          archive_binding_id: b_active_same,
          nvr_archive_receipt_id: "00000000-0000-4000-8000-000000000303",
          media_bytes: 8_800_000,
          sealed_at: DateTime.shift(now, day: -3),
          archived_at: DateTime.shift(now, day: -3)
        },
        %{
          id: "00000000-0000-4000-8000-000000000405",
          storage_id: storage_id,
          block_key: k_quarantine_same,
          local_state: :quarantined,
          archive_state: :verified,
          quarantine_binding_id: b_prev_same,
          quarantined_bytes: 700_000
        }
      ]

      assert {:ok, summary} =
               RetentionCalculator.usage_summary(
                 actor: viewer,
                 now: now,
                 loaders: %{
                   settings_loader: fn -> {:ok, settings} end,
                   bindings_loader: fn -> {:ok, bindings} end,
                   all_receipts_loader: fn -> {:ok, receipts} end,
                   catalog_loader: fn -> {:ok, catalog_entries} end,
                   blocks_loader: fn -> {:ok, []} end
                 }
               )

      assert summary.archive.active_bucket == %{
               endpoint: "https://objects.example.com",
               bucket: "recordings-shared"
             }

      assert summary.archive.same_bucket_binding_count == 2

      assert summary.archive.same_bucket_binding_ids == [
               b_prev_same,
               b_active_same
             ]

      # Same-bucket verified+deleting (4.0M + 2.5M) + quarantine (0.7M) = 7.2M, uploads in flight
      # (1.5M) reported apart (deleted 9.0M receipt and other-bucket 8.5M receipt are both excluded!)
      assert summary.archive.verified_and_deleting_bytes == 6_500_000
      assert summary.archive.uploads_in_flight_bytes == 1_500_000
      assert summary.archive.uploads_in_flight_count == 1
      assert summary.archive.quarantine_object_bytes == 700_000
      assert summary.archive.archive_used_bytes == 7_200_000
      assert summary.archive.archived_block_count == 2
      assert summary.archive.oldest_verified_at == DateTime.shift(now, hour: -30)

      # The deleted copy was uploaded this week, so it counts in the upload rate only.
      assert summary.archive.trailing_24h_bytes == 4_000_000
      assert summary.archive.trailing_7d_bytes == 15_500_000
      assert summary.archive.history_seconds == 3 * 86_400

      # Non-reapable bytes default from catalog: quarantine (0.7M)
      assert summary.object_projection.non_reapable_bytes == 700_000
      assert summary.object_projection.usage_bytes == 7_200_000

      # Other bucket is reported separately and excluded from the active bucket budget.
      assert summary.archive.other_buckets_count == 1
      assert summary.archive.other_buckets_used_bytes == 8_500_000

      assert [
               %{
                 endpoint: "https://objects.example.com",
                 bucket: "recordings-retired",
                 binding_ids: [^b_other_bucket],
                 binding_count: 1,
                 used_bytes: 8_500_000,
                 archived_block_count: 1,
                 archived_object_count: 2
               }
             ] = summary.archive.other_buckets

      # Local catalog rates & pinned bytes:
      # 15m sealed catalog media_bytes = 3.8M + 1.5M = 5.3M -> 5,300,000 / 900 B/s
      assert_rel_close(summary.local_blocks.catalog_r15m_bytes_per_sec, 5_300_000 / 900.0)
      assert summary.local_blocks.unarchived_local_bytes == 1_500_000
      assert summary.local_blocks.quarantined_local_bytes == 700_000
      assert summary.local_blocks.local_only_after_archive_bytes == 8_800_000
      assert summary.local_blocks.local_only_after_archive_count == 1

      assert summary.local_blocks.oldest_local_only_after_archive_at ==
               DateTime.shift(now, day: -3)

      assert summary.local_projection.pinned_bytes == 2_200_000

      assert summary.holds == %{
               active_hold_count: 0,
               held_archive_bytes: 0,
               held_local_pinned_bytes: 0,
               held_archive_missing_count: 0
             }
    end

    test "counts another bucket of the same control-plane storage, and not an operator's old one" do
      active = "00000000-0000-4000-8000-000000000211"
      other = "00000000-0000-4000-8000-000000000212"

      for {active_ref, other_ref, counted} <- [
            {"example-storage", "example-storage", 5_000_000},
            {"example-storage", "another-storage", 0},
            {"operator:example", "operator:example", 0}
          ] do
        bindings =
          for {id, ref, bucket} <- [{active, active_ref, "new"}, {other, other_ref, "old"}] do
            %{
              id: id,
              provisioning_ref: ref,
              endpoint: "https://objects.example.com",
              bucket: bucket
            }
          end

        stored = %{
          id: "00000000-0000-4000-8000-000000000411",
          storage_id: "00000000-0000-4000-8000-000000000111",
          block_key: String.duplicate("a", 64),
          local_state: :evicted,
          archive_state: :verified,
          archive_binding_id: other,
          media_bytes: 5_000_000,
          archived_at: ~U[2026-11-16 00:00:00Z]
        }

        assert {:ok, %{archive: archive}} =
                 RetentionCalculator.usage_summary(
                   actor: SystemActor.system(:retention_test),
                   now: ~U[2026-11-17 00:00:00Z],
                   loaders: %{
                     settings_loader: fn ->
                       {:ok,
                        %{
                          RecordingArchiveSettings.default_settings()
                          | active_archive_binding_id: active
                        }}
                     end,
                     bindings_loader: fn -> {:ok, bindings} end,
                     all_receipts_loader: fn -> {:ok, []} end,
                     catalog_loader: fn -> {:ok, [stored]} end,
                     blocks_loader: fn -> {:ok, []} end
                   }
                 )

        assert {active_ref, other_ref, archive.archive_used_bytes} ==
                 {active_ref, other_ref, counted}
      end
    end

    test "C.19 & PD5: integrates accepted holds into held_archive_bytes, non_reapable_bytes, held_local_pinned_bytes, and disjoint C1a pinned_bytes without double-counting" do
      viewer = %{
        id: "viewer-holds",
        role: :admin,
        permissions: MapSet.new(["settings.recording.view"])
      }

      now = ~U[2026-11-16 16:00:00Z]
      b_active = "00000000-0000-4000-8000-000000000501"
      storage_id = "00000000-0000-4000-8000-000000000509"
      camera_id = "00000000-0000-4000-8000-000000000510"
      profile_main = "00000000-0000-4000-8000-000000000511"
      profile_sub = "00000000-0000-4000-8000-000000000512"

      bindings = [
        %{
          id: b_active,
          endpoint: "https://objects.example.com",
          bucket: "recordings-holds",
          namespace: "nvr/v1"
        }
      ]

      # Object budget = 10_000_000 (high water 90% = 9_000_000, low water 80% = 8_000_000),
      # local_only_full_policy = :overwrite_oldest so kind (b) is only pinned when held (P4).
      settings = %{
        RecordingArchiveSettings.default_settings()
        | active_archive_binding_id: b_active,
          archive_enabled: true,
          local_only_full_policy: :overwrite_oldest,
          object_budget_mode: :limited,
          object_budget_bytes: 10_000_000,
          object_high_water_percent: 90,
          object_low_water_percent: 80,
          object_capacity_policy: :reap_oldest
      }

      k_verified = String.duplicate("a", 64)
      k_pending = String.duplicate("b", 64)
      k_local_only = String.duplicate("c", 64)
      k_deleted_arch = String.duplicate("d", 64)
      k_missing_arch = String.duplicate("e", 64)
      k_unavail = String.duplicate("f", 64)

      receipts = [
        %{
          id: "00000000-0000-4000-8000-000000000601",
          storage_id: storage_id,
          block_key: k_verified,
          archive_binding_id: b_active,
          verified_at: DateTime.shift(now, hour: -2),
          objects: [%{name: "media.m4s", length: 7_500_000}]
        }
      ]

      catalog_entries = [
        # 1. Archive-verified & held: pins :archive (7.5M object bytes), local copy (7.2M) stays EVICTABLE!
        %{
          id: "00000000-0000-4000-8000-000000000701",
          camera_source_id: camera_id,
          stream_profile_id: profile_main,
          storage_id: storage_id,
          block_key: k_verified,
          timeline_start_us: 1_000_000,
          timeline_end_us: 5_000_000,
          local_state: :present,
          archive_state: :verified,
          archive_binding_id: b_active,
          nvr_archive_receipt_id: "00000000-0000-4000-8000-000000000601",
          media_bytes: 7_200_000,
          sealed_at: DateTime.shift(now, hour: -2)
        },
        # 2. Pending upload & held: pins :local (2.0M). Already in P1 -> counted ONCE in local pinned_bytes,
        #    and not in the bucket yet, so not in non_reapable_bytes.
        %{
          id: "00000000-0000-4000-8000-000000000702",
          camera_source_id: camera_id,
          stream_profile_id: profile_main,
          storage_id: storage_id,
          block_key: k_pending,
          timeline_start_us: 5_000_000,
          timeline_end_us: 9_000_000,
          local_state: :present,
          archive_state: :pending,
          archive_binding_id: b_active,
          media_bytes: 2_000_000,
          sealed_at: DateTime.shift(now, minute: -5)
        },
        # 3. Local-only (kind b) & held under overwrite_oldest: pins :local (3.0M) -> counted in P4!
        %{
          id: "00000000-0000-4000-8000-000000000703",
          camera_source_id: camera_id,
          stream_profile_id: profile_sub,
          storage_id: storage_id,
          block_key: k_local_only,
          timeline_start_us: 2_000_000,
          timeline_end_us: 6_000_000,
          local_state: :present,
          archive_state: :not_required,
          media_bytes: 3_000_000,
          sealed_at: DateTime.shift(now, minute: -10)
        },
        # 4. Archive already deleted & held: pins :local (1.2M) -> counted in P4!
        %{
          id: "00000000-0000-4000-8000-000000000704",
          camera_source_id: camera_id,
          stream_profile_id: profile_main,
          storage_id: storage_id,
          block_key: k_deleted_arch,
          timeline_start_us: 9_000_000,
          timeline_end_us: 12_000_000,
          local_state: :present,
          archive_state: :deleted,
          archive_deleted_reason: :object_capacity,
          archive_binding_id: b_active,
          media_bytes: 1_200_000,
          sealed_at: DateTime.shift(now, day: -2)
        },
        # 5. Archive missing while local present & held: pins :local (1.1M, in P1)
        #    and increments held_archive_missing_count.
        %{
          id: "00000000-0000-4000-8000-000000000705",
          camera_source_id: camera_id,
          stream_profile_id: profile_main,
          storage_id: storage_id,
          block_key: k_missing_arch,
          timeline_start_us: 12_000_000,
          timeline_end_us: 15_000_000,
          local_state: :present,
          archive_state: :missing,
          archive_binding_id: b_active,
          media_bytes: 1_100_000,
          sealed_at: DateTime.shift(now, day: -1)
        },
        # 6. Listed in hold's unavailable_blocks -> NEVER claimed by hold!
        %{
          id: "00000000-0000-4000-8000-000000000706",
          camera_source_id: camera_id,
          stream_profile_id: profile_main,
          storage_id: storage_id,
          block_key: k_unavail,
          timeline_start_us: 15_000_000,
          timeline_end_us: 18_000_000,
          local_state: :reclaiming,
          archive_state: :not_required,
          media_bytes: 4_000_000,
          sealed_at: DateTime.shift(now, day: -3)
        }
      ]

      holds = [
        %{
          id: "00000000-0000-4000-8000-000000000801",
          camera_source_id: camera_id,
          stream_profile_id: nil,
          start_us: 0,
          end_us: 20_000_000,
          kind: :investigation,
          state: :accepted,
          unavailable_blocks: [
            %{"catalog_entry_id" => "00000000-0000-4000-8000-000000000706"}
          ]
        },
        # Released hold must be ignored
        %{
          id: "00000000-0000-4000-8000-000000000802",
          camera_source_id: camera_id,
          stream_profile_id: nil,
          start_us: 0,
          end_us: 20_000_000,
          kind: :export,
          state: :released,
          unavailable_blocks: []
        }
      ]

      assert {:ok, summary} =
               RetentionCalculator.usage_summary(
                 actor: viewer,
                 now: now,
                 loaders: %{
                   settings_loader: fn -> {:ok, settings} end,
                   bindings_loader: fn -> {:ok, bindings} end,
                   all_receipts_loader: fn -> {:ok, receipts} end,
                   catalog_loader: fn -> {:ok, catalog_entries} end,
                   holds_loader: fn -> {:ok, holds} end,
                   blocks_loader: fn -> {:ok, []} end
                 }
               )

      # Object tier: only the held archive copy (7.5M) is non-reapable
      assert summary.archive.held_archive_bytes == 7_500_000
      assert summary.archive.held_archive_block_count == 1
      assert summary.archive.catalog_non_reapable_bytes == 7_500_000
      assert summary.object_projection.non_reapable_bytes == 7_500_000

      # Local tier:
      # held_local_pinned_bytes = pending (2.0M) + local_only (3.0M) + deleted_arch (1.2M) + missing_arch (1.1M) = 7.3M
      # (NOT counting the 7.2M local copy of the archive-verified entry!)
      assert summary.local_blocks.held_local_pinned_bytes == 7_300_000
      assert summary.local_blocks.held_local_pinned_count == 4

      # Disjoint C1a pinned_bytes = P1 (3.1M) + P4 (local_only 3.0M + deleted_arch 1.2M = 4.2M) = 7.3M
      # (Each held entry counted ONCE!)
      assert summary.local_projection.pinned_bytes == 7_300_000

      assert summary.holds == %{
               active_hold_count: 1,
               held_archive_bytes: 7_500_000,
               held_local_pinned_bytes: 7_300_000,
               held_archive_missing_count: 1
             }

      # RecordingHolds.for_catalog_entries/2 via :loaders seam:
      assert {:error, %Forbidden{}} =
               RecordingHolds.for_catalog_entries(catalog_entries,
                 actor: %{id: "unpermitted", role: :viewer, permissions: MapSet.new()}
               )

      assert {:ok, per_entry} =
               RecordingHolds.for_catalog_entries(catalog_entries,
                 actor: viewer,
                 loaders: %{holds_loader: fn _cam_ids -> {:ok, holds} end}
               )

      assert per_entry["00000000-0000-4000-8000-000000000701"] == %{
               pinned_copy: :archive,
               hold_count: 1,
               kinds: [:investigation],
               hold_ids: ["00000000-0000-4000-8000-000000000801"],
               archive_missing?: false
             }

      assert per_entry["00000000-0000-4000-8000-000000000703"].pinned_copy == :local
      assert per_entry["00000000-0000-4000-8000-000000000705"].pinned_copy == :local
      assert per_entry["00000000-0000-4000-8000-000000000705"].archive_missing? == true

      # Entry recorded in unavailable_blocks is never claimed by the hold!
      assert per_entry["00000000-0000-4000-8000-000000000706"] == %{
               pinned_copy: nil,
               hold_count: 0,
               kinds: [],
               hold_ids: [],
               archive_missing?: false
             }
    end

    test "queued uploads do not pause archiving; stored bytes at the limit do" do
      gib = 1_073_741_824
      binding_id = "00000000-0000-4000-8000-000000000951"
      now = ~U[2026-11-16 12:00:00Z]

      viewer = %{
        id: "viewer-backlog",
        role: :viewer,
        permissions: MapSet.new(["settings.recording.view"])
      }

      settings = %{
        RecordingArchiveSettings.default_settings()
        | active_archive_binding_id: binding_id,
          archive_enabled: true,
          object_budget_mode: :limited,
          object_budget_bytes: 30 * gib,
          object_capacity_policy: :reap_oldest
      }

      for {archive_state, bytes, used, queued, paused?} <- [
            {:pending, 28 * gib, 0, 28 * gib, false},
            {:failed_retryable, 40 * gib, 0, 40 * gib, false},
            {:verified, 28 * gib, 28 * gib, 0, false},
            {:verified, 30 * gib, 30 * gib, 0, true}
          ] do
        entry = %{
          id: "00000000-0000-4000-8000-000000000952",
          storage_id: "00000000-0000-4000-8000-000000000953",
          block_key: String.duplicate("9", 64),
          local_state: :present,
          archive_state: archive_state,
          archive_binding_id: binding_id,
          media_bytes: bytes,
          sealed_at: DateTime.shift(now, hour: -1)
        }

        assert {:ok, summary} =
                 RetentionCalculator.usage_summary(
                   actor: viewer,
                   now: now,
                   loaders: %{
                     settings_loader: fn -> {:ok, settings} end,
                     catalog_loader: fn -> {:ok, [entry]} end
                   }
                 )

        assert summary.archive.archive_used_bytes == used
        assert summary.archive.uploads_in_flight_bytes == queued
        assert summary.object_projection.non_reapable_bytes == 0
        assert summary.object_projection.archiving_paused? == paused?
      end
    end

    test "A.2.1: integrates enabled continuous CameraRecordingPolicy overrides and nominal profile bitrates into usage_summary/1" do
      viewer = %{
        id: "viewer-policies",
        role: :admin,
        permissions: MapSet.new(["settings.recording.view"])
      }

      settings = %{
        RecordingArchiveSettings.default_settings()
        | active_archive_binding_id: "00000000-0000-4000-8000-000000000901",
          archive_enabled: true,
          archive_retention_mode: :limited,
          archive_retention_days: 30,
          object_budget_mode: :limited,
          object_budget_bytes: 1_250 * @gb,
          object_high_water_percent: 90,
          object_low_water_percent: 80,
          object_capacity_policy: :reap_oldest
      }

      policies = [
        %{
          id: "pol-limited",
          camera_source_id: "00000000-0000-4000-8000-000000000911",
          stream_profile_id: "00000000-0000-4000-8000-000000000921",
          mode: :continuous,
          nvr_member: "nvr-0",
          storage: :local_and_archive,
          archive_retention_override_mode: :limited,
          archive_retention_days_override: 7,
          stream_profile: %{
            id: "00000000-0000-4000-8000-000000000921",
            metadata: %{"nominal_bitrate_bps" => 4_000_000}
          }
        },
        %{
          id: "pol-unlimited",
          camera_source_id: "00000000-0000-4000-8000-000000000912",
          stream_profile_id: "00000000-0000-4000-8000-000000000922",
          mode: :continuous,
          nvr_member: "nvr-0",
          storage: :local_and_archive,
          archive_retention_override_mode: :unlimited,
          archive_retention_days_override: nil,
          stream_profile: %{
            id: "00000000-0000-4000-8000-000000000922",
            metadata: %{"nominal_bitrate_bps" => 2_000_000}
          }
        },
        %{
          id: "pol-off",
          camera_source_id: "00000000-0000-4000-8000-000000000913",
          stream_profile_id: "00000000-0000-4000-8000-000000000923",
          mode: :off,
          nvr_member: nil,
          storage: :local_and_archive,
          archive_retention_override_mode: :inherit,
          archive_retention_days_override: nil,
          stream_profile: %{
            id: "00000000-0000-4000-8000-000000000923",
            metadata: %{"nominal_bitrate_bps" => 8_000_000}
          }
        }
      ]

      assert {:ok, summary} =
               RetentionCalculator.usage_summary(
                 actor: viewer,
                 loaders: %{
                   settings_loader: fn -> {:ok, settings} end,
                   policies_loader: fn -> {:ok, policies} end
                 }
               )

      assert summary.policies.total_count == 3
      assert summary.policies.continuous_count == 2
      assert summary.policies.archiving_count == 2
      assert summary.policies.total_nominal_bitrate_bps == 6_000_000
      assert summary.archive.rate_basis == :estimated

      [p_lim, p_unlim] = summary.object_projection.policies
      assert p_lim.id == "pol-limited"
      assert p_lim.configured_days == 7
      assert p_lim.effective_days == 7
      assert p_lim.binding_bound == :time

      assert p_unlim.id == "pol-unlimited"
      assert p_unlim.configured_days == :unlimited
      assert p_unlim.binding_bound == :capacity
      assert is_number(p_unlim.effective_days) and p_unlim.effective_days > 7
    end

    test "a camera whose day of uploads was overwritten keeps its measured rate" do
      now = ~U[2026-12-20 12:00:00Z]
      viewer = %{id: "v1", role: :viewer, permissions: MapSet.new(["settings.recording.view"])}
      binding_id = "00000000-0000-4000-8000-000000000a01"
      camera_id = "00000000-0000-4000-8000-000000000a02"
      profile_id = "00000000-0000-4000-8000-000000000a03"

      settings = %{
        RecordingArchiveSettings.default_settings()
        | active_archive_binding_id: binding_id,
          archive_enabled: true,
          object_budget_mode: :limited,
          object_budget_bytes: 30 * @gb,
          object_capacity_policy: :reap_oldest
      }

      policy = %{
        id: "pol-overwritten",
        camera_source_id: camera_id,
        stream_profile_id: profile_id,
        mode: :continuous,
        nvr_member: "nvr-0",
        storage: :local_and_archive,
        archive_retention_override_mode: :inherit,
        archive_retention_days_override: nil,
        stream_profile: %{id: profile_id, metadata: %{}}
      }

      copy = fn state, hours_ago, bytes ->
        %{
          camera_source_id: camera_id,
          stream_profile_id: profile_id,
          local_state: :reclaimed,
          archive_state: state,
          archive_binding_id: binding_id,
          media_bytes: bytes,
          sealed_at: DateTime.shift(now, hour: -hours_ago),
          archived_at: DateTime.shift(now, hour: -hours_ago)
        }
      end

      entries = [
        copy.(:verified, 6, 25 * @gb),
        copy.(:deleted, 20, 60 * @gb),
        copy.(:deleted, 30, 40 * @gb),
        copy.(:deleted, 24 * 8, 900 * @gb)
      ]

      loaders = %{
        settings_loader: fn -> {:ok, settings} end,
        policies_loader: fn -> {:ok, [policy]} end,
        catalog_loader: fn -> {:ok, entries} end,
        archive_usage_loader: fn ^binding_id ->
          {:ok, %{stored_bytes: 25 * @gb, pinned_bytes: 0}}
        end
      }

      assert {:ok, %{archive: archive} = summary} =
               RetentionCalculator.usage_summary(actor: viewer, now: now, loaders: loaders)

      assert archive.archive_used_bytes == 25 * @gb
      assert archive.oldest_verified_at == DateTime.shift(now, hour: -6)
      assert archive.history_seconds == 30 * 3_600
      assert archive.trailing_24h_bytes == 85 * @gb
      assert archive.trailing_7d_bytes == 125 * @gb

      assert [%{rate_basis: :measured, rate_bytes_per_day: rate}] =
               summary.object_projection.policies

      assert_rel_close(rate, 85 * @gb)

      assert {:ok, preview} =
               CameraRecordingPolicies.what_if_preview(Map.delete(policy, :id),
                 actor: viewer,
                 settings: settings,
                 now: now,
                 loaders: %{loaders | policies_loader: fn -> {:ok, []} end}
               )

      assert preview.candidate_object_policy.rate_basis == :measured
      assert_rel_close(preview.candidate_object_policy.rate_bytes_per_day, 85 * @gb)
    end
  end

  defp assert_rel_close(actual, expected) do
    assert is_number(actual)
    denom = max(abs(expected), 1.0e-12)
    assert abs(actual - expected) / denom <= @rel_tol
  end
end
