defmodule ServiceRadarWebNGWeb.CameraLive.LiveMetadataOverlaysTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.CameraLive.LiveMetadataOverlays

  @moduletag :db_free

  @cam_a "8030c2a1-927c-421d-981f-8880250d6c12"
  @cam_b "11111111-1111-4111-8111-111111111111"

  test "extracts matching stream-metadata overlays for the active camera and ignores unrelated cameras" do
    rows = [
      %{
        "id" => "evt-1",
        "log_provider" => "vantage_pos",
        "device" => %{"uid" => @cam_a},
        "metadata" => %{
          "camera_source_id" => @cam_a,
          "camera_source_ids" => [@cam_a],
          "timed_label" => "Refund · lane1 (demo-checkout) · tx…30d39956"
        }
      },
      %{
        "id" => "evt-2",
        "log_provider" => "vantage_pos",
        "device" => %{"uid" => @cam_b},
        "metadata" => %{
          "camera_source_id" => @cam_b,
          "timed_label" => "Sale · lane2"
        }
      },
      %{
        "id" => "evt-3",
        "log_provider" => "vantage_pos",
        "device" => %{},
        "metadata" => %{
          "camera_source_ids" => [@cam_b, @cam_a],
          "timed_label" => "Sale · lane1 (demo-checkout) · tx…61f0e99c"
        }
      },
      %{
        "id" => "evt-4",
        "log_provider" => "serviceradar.core",
        "device" => %{"uid" => @cam_a},
        "metadata" => %{}
      }
    ]

    extracted = LiveMetadataOverlays.extract_for_camera(rows, @cam_a)

    assert extracted == [
             %{id: "evt-1", label: "Refund · lane1 (demo-checkout) · tx…30d39956"},
             %{id: "evt-3", label: "Sale · lane1 (demo-checkout) · tx…61f0e99c"}
           ]
  end

  test "deduplicates, caps to max items, and expires pills by id" do
    existing = [
      %{id: "e1", label: "One"},
      %{id: "e2", label: "Two"},
      %{id: "e3", label: "Three"}
    ]

    merged =
      LiveMetadataOverlays.merge(
        existing,
        [%{id: "e2", label: "Two updated"}, %{id: "e4", label: "Four"}, %{id: "e5", label: "Five"}],
        4
      )

    assert Enum.map(merged, & &1.id) == ["e5", "e4", "e2", "e1"]
    assert Enum.map(LiveMetadataOverlays.expire(merged, "e4"), & &1.id) == ["e5", "e2", "e1"]
  end

  test "drops stale backfilled rows, trims older events in a flush batch, and suppresses seen IDs" do
    cam = "00000000-0000-4000-8000-000000000010"
    now_dt = ~U[2026-01-15 12:01:00.000Z]
    now_ms = DateTime.to_unix(now_dt, :millisecond)

    rows = [
      %{
        "id" => "stale-linked-1",
        "time" => "2026-01-15T12:00:25.000Z",
        "log_provider" => "vantage_pos",
        "activity_name" => "POS Sale",
        "device" => %{"uid" => cam},
        "metadata" => %{"camera_source_id" => cam}
      },
      %{
        "id" => "older-in-batch-2",
        "time" => "2026-01-15T12:00:50.000Z",
        "log_provider" => "vantage_pos",
        "activity_name" => "POS Refund",
        "device" => %{"uid" => cam},
        "metadata" => %{"camera_source_id" => cam}
      },
      %{
        "id" => "live-now-3",
        "time" => "2026-01-15T12:00:58.000Z",
        "log_provider" => "vantage_pos",
        "activity_name" => "POS Sale",
        "device" => %{"uid" => cam},
        "metadata" => %{"camera_source_id" => cam}
      }
    ]

    extracted = LiveMetadataOverlays.extract_for_camera(rows, cam, now_ms: now_ms)
    assert extracted == [%{id: "live-now-3", label: "POS Sale"}]

    # Re-emitting the same ID (e.g. segment linkage) within the seen window is suppressed.
    seen = LiveMetadataOverlays.record_seen(%{}, extracted, now_ms)

    assert LiveMetadataOverlays.extract_for_camera(rows, cam,
             now_ms: now_ms + 3_000,
             seen_ids: seen
           ) == []
  end

  test "collapses duplicate labels and caps default visible pills to 2" do
    merged =
      LiveMetadataOverlays.merge(
        [%{id: "e1", label: "POS Sale"}, %{id: "e2", label: "POS Void"}],
        [%{id: "e3", label: " pos sale "}]
      )

    assert Enum.map(merged, & &1.id) == ["e3", "e2"]

    assert []
           |> LiveMetadataOverlays.merge([
             %{id: "e5", label: "POS Sale"},
             %{id: "e6", label: "POS Void"},
             %{id: "e7", label: "POS Refund"}
           ])
           |> Enum.map(& &1.id) == ["e7", "e6"]
  end

  test "uses a 5s TTL, drops far-future timestamps, and bounds the seen-ID window by TTL and count" do
    assert LiveMetadataOverlays.ttl_ms() == 5_000

    cam = "00000000-0000-4000-8000-000000000011"
    now_dt = ~U[2026-01-15 12:01:00.000Z]
    now_ms = DateTime.to_unix(now_dt, :millisecond)

    future_row = %{
      "id" => "future-skew-1",
      "time" => "2026-01-15T12:01:30.000Z",
      "log_provider" => "vantage_pos",
      "activity_name" => "POS Sale",
      "device" => %{"uid" => cam},
      "metadata" => %{"camera_source_id" => cam}
    }

    assert LiveMetadataOverlays.extract_for_camera([future_row], cam, now_ms: now_ms) == []

    # Seen entries older than 120s are pruned and allow re-extraction; seen map is capped at 128 newest entries.
    expired_seen = %{"old-evt" => now_ms - 125_000}

    seeded =
      Enum.reduce(1..140, expired_seen, fn idx, acc ->
        LiveMetadataOverlays.record_seen(acc, [%{id: "seen-#{idx}", label: "Item #{idx}"}], now_ms + idx)
      end)

    refute Map.has_key?(seeded, "old-evt")
    assert map_size(seeded) == 128
    refute Map.has_key?(seeded, "seen-1")
    assert Map.has_key?(seeded, "seen-140")
  end
end
