defmodule ServiceRadarWebNG.OAuth.SessionLimitsAccessExpiryTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.OAuth.SessionLimits

  @moduletag :db_free

  # Access tokens normally last one hour (ServiceRadarWebNG.OAuth.access_ttl_seconds/0).
  @hour 3600
  @now ~U[2026-03-01 12:00:00.000000Z]
  @now_unix 1_772_366_400

  test "without a deadline the token gets the usual hour" do
    assert SessionLimits.access_expiry(nil, @now) == {:ok, @now_unix + @hour, @hour}
  end

  test "a deadline beyond the hour does not shorten the token" do
    assert SessionLimits.access_expiry(DateTime.shift(@now, second: 2 * @hour), @now) == {:ok, @now_unix + @hour, @hour}
  end

  test "a nearer deadline caps the signed expiry, rounding the remainder down" do
    deadline = DateTime.add(@now, 10_500, :millisecond)

    assert SessionLimits.access_expiry(deadline, @now) == {:ok, @now_unix + 10, 10}
  end

  test "the issue time is rounded up, so a token never reaches past the deadline" do
    now = DateTime.add(@now, 400, :millisecond)

    assert SessionLimits.access_expiry(DateTime.shift(@now, second: 2), now) == {:ok, @now_unix + 2, 1}
    assert SessionLimits.access_expiry(DateTime.add(@now, 1_300, :millisecond), now) == :expired
  end

  test "nothing is issued once no whole second is left" do
    assert SessionLimits.access_expiry(DateTime.shift(@now, second: 1), @now) == {:ok, @now_unix + 1, 1}
    assert SessionLimits.access_expiry(DateTime.add(@now, 999, :millisecond), @now) == :expired
    assert SessionLimits.access_expiry(@now, @now) == :expired
    assert SessionLimits.access_expiry(DateTime.shift(@now, second: -5), @now) == :expired
  end
end
