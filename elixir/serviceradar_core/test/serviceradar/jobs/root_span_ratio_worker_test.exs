defmodule ServiceRadar.Jobs.RootSpanRatioWorkerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Jobs.RootSpanRatioWorker

  @threshold 0.85
  @min_spans 1000

  describe "evaluate/4" do
    test "skips when total is below the floor" do
      assert RootSpanRatioWorker.evaluate(0, 0, @min_spans, @threshold) == :skip
      assert RootSpanRatioWorker.evaluate(999, 999, @min_spans, @threshold) == :skip
    end

    test "evaluates exactly at the floor" do
      assert {:ok, ratio} = RootSpanRatioWorker.evaluate(1000, 100, @min_spans, @threshold)
      assert_in_delta ratio, 0.1, 1.0e-9
    end

    test "healthy ratio below the threshold" do
      assert {:ok, ratio} = RootSpanRatioWorker.evaluate(10_000, 500, @min_spans, @threshold)
      assert_in_delta ratio, 0.05, 1.0e-9
    end

    test "ratio exactly at the threshold is not a breach (strictly greater)" do
      assert {:ok, ratio} = RootSpanRatioWorker.evaluate(10_000, 8_500, @min_spans, @threshold)
      assert_in_delta ratio, 0.85, 1.0e-9
    end

    test "ratio above the threshold breaches" do
      assert {:breach, ratio} =
               RootSpanRatioWorker.evaluate(10_000, 8_501, @min_spans, @threshold)

      assert_in_delta ratio, 0.8501, 1.0e-9
    end

    test "all-root pathology breaches" do
      assert {:breach, ratio} =
               RootSpanRatioWorker.evaluate(5_000, 5_000, @min_spans, @threshold)

      assert ratio == 1.0
    end

    test "zero roots is healthy" do
      assert {:ok, +0.0} = RootSpanRatioWorker.evaluate(5_000, 0, @min_spans, @threshold)
    end

    test "respects a custom floor and threshold" do
      assert RootSpanRatioWorker.evaluate(99, 99, 100, 0.5) == :skip
      assert {:breach, _} = RootSpanRatioWorker.evaluate(100, 51, 100, 0.5)
      assert {:ok, _} = RootSpanRatioWorker.evaluate(100, 50, 100, 0.5)
    end
  end

  test "the warehouse count covers the same window, bounded by a UTC literal" do
    sql = RootSpanRatioWorker.warehouse_counts_sql(~U[2026-01-15 10:15:30Z])

    assert sql =~ "COUNT(*) AS total_spans"
    assert sql =~ "SUM(CASE WHEN parent_span_id IS NULL THEN 1 ELSE 0 END) AS root_spans"
    assert sql =~ "otel_traces WHERE `timestamp` > '2026-01-15 10:00:30'"
    refute sql =~ "NOW()"
  end

  describe "count_spans/1" do
    test "excludes linked consumer root spans from broken-parent ratio while retaining unlinked consumer roots and children" do
      links =
        Jason.encode!([
          %{"trace_id" => "0102030405060708090a0b0c0d0e0f10", "span_id" => "1112131415161718"}
        ])

      linked_consumer_roots =
        for _idx <- 1..10 do
          %{parent_span_id: nil, kind: 5, links: links}
        end

      server_and_children = [
        %{parent_span_id: nil, kind: 2, links: nil},
        %{parent_span_id: "bbbbbbbb00000001", kind: 1, links: nil},
        %{parent_span_id: "bbbbbbbb00000001", kind: 1, links: nil},
        %{parent_span_id: "bbbbbbbb00000001", kind: 5, links: links},
        %{parent_span_id: "bbbbbbbb00000001", kind: 1, links: nil}
      ]

      unlinked_consumer_root = %{parent_span_id: nil, kind: 5, links: nil}
      rows = linked_consumer_roots ++ server_and_children ++ [unlinked_consumer_root]

      assert length(rows) == 16
      assert {6, 2} = RootSpanRatioWorker.count_spans(rows)
      assert {:ok, ratio} = RootSpanRatioWorker.evaluate(6, 2, 5, @threshold)
      assert_in_delta ratio, 2 / 6, 1.0e-9
    end

    test "excludes JSON-ingested linked consumer root spans while counting JSON unlinked consumer roots" do
      linked_json_consumer = %{
        parent_span_id: nil,
        kind: 5,
        links:
          Jason.encode!([
            %{
              "trace_id" => "33333333333333333333333333333333",
              "span_id" => "4444444444444444"
            }
          ])
      }

      unlinked_nil_consumer = %{parent_span_id: nil, kind: 5, links: nil}

      non_consumer_root_with_links = %{
        parent_span_id: nil,
        kind: 2,
        links:
          Jason.encode!([
            %{
              "trace_id" => "33333333333333333333333333333333",
              "span_id" => "4444444444444444"
            }
          ])
      }

      assert {2, 2} =
               RootSpanRatioWorker.count_spans([
                 linked_json_consumer,
                 unlinked_nil_consumer,
                 non_consumer_root_with_links
               ])
    end
  end
end
