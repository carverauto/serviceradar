defmodule ServiceRadar.Camera.ArchiveStorageReportTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.ArchiveStorageReport

  @gib 1_073_741_824

  # 10 GiB a day kept 30 days is 300 GiB; at $0.02 per GiB that is $6 a month.
  test "projects the size and cost once retention is reached" do
    report = project(stored: 100, rates: [rate(10, 30)], price: "0.02")

    assert report.expected_bytes == 300 * @gib
    assert Decimal.equal?(report.cost.now, "2.00")
    assert Decimal.equal?(report.cost.expected, "6.00")
    assert report.cost.growth == nil
    assert report.free_bytes == nil
  end

  test "a space limit caps the expected size and cost" do
    report = project(stored: 150, limit: 200, rates: [rate(10, 30)], price: "0.02")

    assert report.free_bytes == 50 * @gib
    assert report.expected_bytes == 200 * @gib
    assert Decimal.equal?(report.cost.expected, "4.00")

    assert project(stored: 210, limit: 200).free_bytes == 0
    assert project(limit: 200, rates: [rate(10, :unlimited)]).expected_bytes == 200 * @gib
  end

  test "footage kept forever reports what each month adds" do
    report = project(rates: [rate(10, 30), rate(5, :unlimited)], price: "0.02")

    assert report.expected_bytes == :growing
    assert report.cost.expected == nil
    # Only the 5 GiB a day kept forever adds up: 150 GiB a month at $0.02.
    assert Decimal.equal?(report.cost.growth, "3.00")

    # A camera that uploads nothing does not make the archive grow.
    assert project(rates: [rate(10, 30), rate(0, :unlimited)]).expected_bytes == 300 * @gib
  end

  test "without a delete credential nothing expires" do
    fields = [enforced?: false, stored: 100, rates: [rate(10, 30), rate(5, :unlimited)]]
    report = project([price: "0.02"] ++ fields)

    assert report.expected_bytes == :growing
    assert Decimal.equal?(report.cost.growth, "9.00")
    assert project([limit: 900] ++ fields).expected_bytes == 900 * @gib

    # With no camera uploading, what is stored stays.
    assert project(enforced?: false, stored: 100).expected_bytes == 100 * @gib
  end

  test "footage that cannot be deleted stays in the expected size" do
    assert project(pinned: 40, rates: [rate(10, 30)]).expected_bytes == 340 * @gib
  end

  test "footage kept forever stays after its camera stops, and expiring footage does not" do
    # 100 GiB kept forever, 20 of them on hold, plus 50 GiB that expires with 5 on hold.
    streams = [stream(100, 20, :unlimited), stream(50, 5, 30)]
    fields = [stored: 150, pinned: 25, streams: streams, price: "0.02"]

    for rates <- [[], [rate(0, :unlimited)]] do
      report = project([rates: rates] ++ fields)
      assert report.expected_bytes == 105 * @gib
      assert Decimal.equal?(report.cost.expected, "2.10")
    end

    assert project([rates: [rate(10, 30)]] ++ fields).expected_bytes == 405 * @gib
    assert project([limit: 90] ++ fields).expected_bytes == 90 * @gib
  end

  test "a camera without a known rate makes the estimate incomplete instead of counting as zero" do
    unknown = %{rate(0, 30) | basis: :unknown}

    report = project(stored: 5, rates: [unknown], price: "0.02")
    assert report.estimate_incomplete?
    assert report.expected_bytes == nil
    assert report.cost.expected == nil
    assert Decimal.equal?(report.cost.now, "0.10")

    report = project(stored: 5, rates: [unknown, rate(10, 30)], price: "0.02")
    assert report.estimate_incomplete?
    assert report.expected_bytes == 300 * @gib
    assert Decimal.equal?(report.cost.expected, "6.00")

    # A camera measured as idle is a known zero, and a held upload adds nothing.
    report = project(stored: 5, rates: [rate(0, 30)])
    refute report.estimate_incomplete?
    assert report.expected_bytes == 0
    refute project(hosted?: true, rates: [unknown]).estimate_incomplete?
  end

  test "a hosted install without an applied plan holds uploads, so nothing grows" do
    fields = [stored: 100, pinned: 40, rates: [rate(10, 30), rate(5, :unlimited)]]

    assert project([hosted?: true] ++ fields).expected_bytes == 40 * @gib
    assert project([hosted?: true, enforced?: false] ++ fields).expected_bytes == 100 * @gib
    assert project([hosted?: true, limit: 200] ++ fields).expected_bytes == 200 * @gib
    assert project(fields).expected_bytes == :growing
  end

  test "daily averages use the last seven complete days and skip the days before the first upload" do
    # Today, the last figure, is still filling up.
    assert project(added: [0, 0, 4, 6, 1], first: ~D[2026-12-03]).added_per_day == 5 * @gib
    assert project(added: [100, 7, 7, 7, 7, 7, 7, 7, 1]).added_per_day == 7 * @gib
    assert project(added: [0, 0, 1], first: ~D[2026-12-03]).added_per_day == nil
    assert project(added: [0, 0, 0], first: nil).added_per_day == nil
  end

  test "idle days after the first upload count in the daily averages" do
    old = ~D[2026-10-01]
    assert project(added: [0, 0, 0, 0, 0, 0, 0, 7, 1], first: old).added_per_day == 1 * @gib
    assert project(added: [0, 0, 0], first: old).added_per_day == 0
  end

  test "there is no cost without a price, and a price of zero is a price" do
    assert project(stored: 100).cost == nil
    assert Decimal.equal?(project(stored: 100, price: "0").cost.now, 0)
  end

  defp project(fields) do
    ArchiveStorageReport.project(%{
      hosted?: Keyword.get(fields, :hosted?, false),
      stored_bytes: Keyword.get(fields, :stored, 0) * @gib,
      pinned_bytes: Keyword.get(fields, :pinned, 0) * @gib,
      limit_bytes: fields[:limit] && fields[:limit] * @gib,
      rates: Keyword.get(fields, :rates, []),
      streams: Keyword.get(fields, :streams, []),
      object_retention_enforced?: Keyword.get(fields, :enforced?, true),
      days: days(Keyword.get(fields, :added, [0])),
      first_upload_on: Keyword.get(fields, :first, ~D[2026-12-01]),
      price_per_gib_month: fields[:price] && Decimal.new(fields[:price])
    })
  end

  defp days(added) do
    for {gib, index} <- Enum.with_index(added) do
      %{date: Date.add(~D[2026-12-01], index), added_bytes: gib * @gib, removed_bytes: 0}
    end
  end

  defp stream(stored, pinned, days),
    do: %{stored_bytes: stored * @gib, pinned_bytes: pinned * @gib, retention_days: days}

  defp rate(gib_per_day, days),
    do: %{
      id: "camera",
      rate_bytes_per_day: gib_per_day * @gib,
      basis: :measured,
      retention_days: days
    }
end
