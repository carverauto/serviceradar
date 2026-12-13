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
    assert Decimal.equal?(report.cost.growth, "9.00")

    # A camera that uploads nothing does not make the archive grow.
    assert project(rates: [rate(10, 30), rate(0, :unlimited)]).expected_bytes == 300 * @gib
  end

  test "footage that cannot be deleted stays in the expected size" do
    assert project(pinned: 40, rates: [rate(10, 30)]).expected_bytes == 340 * @gib
  end

  test "daily averages use the last seven complete days and skip the days before the first upload" do
    # Today, the last figure, is still filling up.
    assert project(added: [0, 0, 4, 6, 1]).added_per_day == 5 * @gib
    assert project(added: [100, 7, 7, 7, 7, 7, 7, 7, 1]).added_per_day == 7 * @gib
    assert project(added: [0, 0, 1]).added_per_day == nil
  end

  test "there is no cost without a price, and a price of zero is a price" do
    assert project(stored: 100).cost == nil
    assert Decimal.equal?(project(stored: 100, price: "0").cost.now, 0)
  end

  defp project(fields) do
    ArchiveStorageReport.project(%{
      stored_bytes: Keyword.get(fields, :stored, 0) * @gib,
      pinned_bytes: Keyword.get(fields, :pinned, 0) * @gib,
      limit_bytes: fields[:limit] && fields[:limit] * @gib,
      rates: Keyword.get(fields, :rates, []),
      days: days(Keyword.get(fields, :added, [0])),
      price_per_gib_month: fields[:price] && Decimal.new(fields[:price])
    })
  end

  defp days(added) do
    for {gib, index} <- Enum.with_index(added) do
      %{date: Date.add(~D[2026-12-01], index), added_bytes: gib * @gib, removed_bytes: 0}
    end
  end

  defp rate(gib_per_day, days),
    do: %{id: "camera", rate_bytes_per_day: gib_per_day * @gib, retention_days: days}
end
