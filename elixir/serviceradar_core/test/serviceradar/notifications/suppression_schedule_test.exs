defmodule ServiceRadar.Notifications.SuppressionScheduleTest do
  use ExUnit.Case, async: true

  import ServiceRadar.TestSupport.SuppressionFixtures

  alias ServiceRadar.Notifications.Suppression

  @now now()
  @past past()
  @future future()
  @alert_id alert_id()
  @route_id route_id()
  @business_hours business_hours()

  describe ":schedule in UTC" do
    test "inside an :active_within window the dispatch proceeds" do
      assert Suppression.evaluate(Map.put(base(), :schedule, schedule())) == :allow
      assert Suppression.schedule_active?(schedule(), @now) == {:ok, true}
    end

    test "outside an :active_within window the dispatch is withheld" do
      overnight = %{now: ~U[2026-08-11 02:00:00.000000Z]}
      context = base() |> Map.merge(overnight) |> Map.put(:schedule, schedule())

      assert {:suppress, :schedule, detail} = Suppression.evaluate(context)
      assert detail.schedule_id == "schedule-1"
      assert detail.timezone == "Etc/UTC"
      assert detail.mode == :active_within
    end

    test ":active_outside inverts the window set" do
      inverted = schedule(%{mode: :active_outside})

      assert {:suppress, :schedule, _} =
               Suppression.evaluate(Map.put(base(), :schedule, inverted))

      overnight = %{base() | now: ~U[2026-08-11 02:00:00.000000Z]}
      assert Suppression.evaluate(Map.put(overnight, :schedule, inverted)) == :allow
    end

    test "the day of week is honoured" do
      sunday_only = schedule(%{windows: [%{@business_hours | "days" => ["sun"]}]})

      assert Suppression.schedule_active?(sunday_only, @now) == {:ok, false}

      assert {:suppress, :schedule, _} =
               Suppression.evaluate(Map.put(base(), :schedule, sunday_only))
    end

    test "window start is inclusive and window end is exclusive" do
      assert Suppression.schedule_active?(schedule(), ~U[2026-08-11 09:00:00.000000Z]) ==
               {:ok, true}

      assert Suppression.schedule_active?(schedule(), ~U[2026-08-11 16:59:59.999999Z]) ==
               {:ok, true}

      assert Suppression.schedule_active?(schedule(), ~U[2026-08-11 17:00:00.000000Z]) ==
               {:ok, false}

      assert Suppression.schedule_active?(schedule(), ~U[2026-08-11 08:59:59.999999Z]) ==
               {:ok, false}
    end

    test "any window in the set may match" do
      split = schedule(%{windows: [%{@business_hours | "end_time" => "12:00"}, evening_window()]})

      assert Suppression.schedule_active?(split, ~U[2026-08-11 10:00:00.000000Z]) == {:ok, true}
      assert Suppression.schedule_active?(split, ~U[2026-08-11 14:00:00.000000Z]) == {:ok, false}
      assert Suppression.schedule_active?(split, ~U[2026-08-11 19:00:00.000000Z]) == {:ok, true}
    end

    test "windows are read with string keys, atom keys, day atoms, and Time structs" do
      atom_keyed =
        schedule(%{
          windows: [%{days: [:tue], start_time: ~T[09:00:00], end_time: ~T[17:00:00]}]
        })

      assert Suppression.schedule_active?(atom_keyed, @now) == {:ok, true}

      seconds_form = schedule(%{windows: [%{@business_hours | "start_time" => "09:00:00"}]})
      assert Suppression.schedule_active?(seconds_form, @now) == {:ok, true}
    end

    test "the UTC aliases resolve without a time zone database" do
      for zone <- ~w(UTC Etc/UTC utc etc/utc GMT Z Zulu) do
        assert Suppression.schedule_active?(schedule(%{timezone: zone}), @now) == {:ok, true},
               "zone #{zone} must resolve"
      end
    end

    test "a nil or disabled schedule never gates a route" do
      assert Suppression.schedule_active?(nil, @now) == {:ok, true}
      assert Suppression.evaluate(Map.put(base(), :schedule, nil)) == :allow

      disabled = schedule(%{enabled: false, windows: [%{@business_hours | "days" => ["sun"]}]})
      assert Suppression.schedule_active?(disabled, @now) == {:ok, true}
      assert Suppression.evaluate(Map.put(base(), :schedule, disabled)) == :allow
    end
  end

  describe "IANA schedule wall time" do
    test "the dispatcher-resolved local wall clock evaluates a non-UTC zone" do
      new_york = schedule(%{timezone: "America/New_York"})

      assert Suppression.schedule_active?(new_york, @now,
               local_datetime: ~N[2026-08-11 10:00:00.000000]
             ) == {:ok, true}

      assert Suppression.schedule_active?(new_york, ~U[2026-08-11 02:00:00.000000Z],
               local_datetime: ~N[2026-08-10 22:00:00.000000]
             ) == {:ok, false}
    end

    test "evaluate uses the resolved wall clock instead of failing open" do
      new_york = schedule(%{timezone: "America/New_York", mode: :active_within})
      overnight = %{base() | now: ~U[2026-08-11 02:00:00.000000Z]}

      context =
        overnight
        |> Map.put(:schedule, new_york)
        |> Map.put(:schedule_local_datetime, ~N[2026-08-10 22:00:00.000000])

      assert {:suppress, :schedule, %{timezone: "America/New_York"}} =
               Suppression.evaluate(context)
    end
  end

  describe ":schedule that cannot be evaluated" do
    # A schedule this evaluator cannot resolve must never be the thing that
    # silences a deployment: schedule_active?/2 reports the defect loudly and
    # evaluate/1 fails open. Save-time validation prevents this path for new
    # configuration; it remains defensive for legacy rows and database errors.

    test "an unresolved non-UTC zone remains an explicit typed error" do
      new_york = schedule(%{timezone: "America/New_York"})

      assert Suppression.schedule_active?(new_york, @now) ==
               {:error, {:unsupported_timezone, "America/New_York"}}
    end

    test "a schedule with no windows is an error and allows" do
      for windows <- [[], nil, "not a list"] do
        empty = schedule(%{windows: windows})

        assert Suppression.schedule_active?(empty, @now) == {:error, :no_windows}
        assert Suppression.evaluate(Map.put(base(), :schedule, empty)) == :allow
      end
    end

    test "a malformed window is reported by index and allows" do
      cases = [
        %{"days" => ["funday"], "start_time" => "09:00", "end_time" => "17:00"},
        %{"days" => [], "start_time" => "09:00", "end_time" => "17:00"},
        %{"start_time" => "09:00", "end_time" => "17:00"},
        %{"days" => ["tue"], "start_time" => "9:00", "end_time" => "17:00"},
        %{"days" => ["tue"], "start_time" => "09:00"},
        "not a map"
      ]

      for window <- cases do
        broken = schedule(%{windows: [window]})

        assert {:error, {:invalid_window, 0, message}} =
                 Suppression.schedule_active?(broken, @now)

        assert is_binary(message)
        assert Suppression.evaluate(Map.put(base(), :schedule, broken)) == :allow
      end
    end

    test "an unknown mode is an error and allows" do
      nonsense = schedule(%{mode: :active_sometimes})

      assert Suppression.schedule_active?(nonsense, @now) ==
               {:error, {:invalid_mode, :active_sometimes}}

      assert Suppression.evaluate(Map.put(base(), :schedule, nonsense)) == :allow
    end
  end

  describe ":snoozed is derived, not a state" do
    test "a future snooze on a live alert withholds the dispatch" do
      for status <- [:pending, :escalated] do
        context =
          put_in(base(), [:alert], %{id: @alert_id, status: status, snooze_until: @future})

        assert {:suppress, :snoozed, detail} = Suppression.evaluate(context)
        assert detail.snooze_until == @future
        assert detail.status == status
      end
    end

    test "an elapsed snooze no longer suppresses" do
      context = put_in(base(), [:alert], %{id: @alert_id, status: :pending, snooze_until: @past})

      assert Suppression.evaluate(context) == :allow
    end

    test "the snooze boundary is exclusive: snooze_until == now is already expired" do
      refute Suppression.snoozed?(%{status: :pending, snooze_until: @now}, @now)
      assert Suppression.snoozed?(%{status: :pending, snooze_until: @future}, @now)
    end

    test "snooze is meaningless outside the live statuses" do
      for status <- [:acknowledged, :resolved, :suppressed] do
        refute Suppression.snoozed?(%{status: status, snooze_until: @future}, @now)
      end
    end

    test "an alert with no snooze is not snoozed" do
      refute Suppression.snoozed?(%{status: :pending, snooze_until: nil}, @now)
      refute Suppression.snoozed?(%{status: :pending}, @now)
      refute Suppression.snoozed?(nil, @now)
    end
  end

  describe ":throttled" do
    test "a dispatch inside the route throttle window is withheld" do
      context =
        base()
        |> Map.put(:route, %{id: @route_id, throttle_seconds: 300})
        |> Map.put(:last_dispatch_at, DateTime.shift(@now, minute: -1))

      assert {:suppress, :throttled, detail} = Suppression.evaluate(context)
      assert detail.throttle_seconds == 300
      assert detail.effective_seconds == 300
      assert detail.next_eligible_at == DateTime.shift(@now, minute: 4)
    end

    test "a dispatch at the throttle boundary proceeds" do
      context =
        base()
        |> Map.put(:route, %{id: @route_id, throttle_seconds: 300})
        |> Map.put(:last_dispatch_at, DateTime.shift(@now, minute: -5))

      assert Suppression.evaluate(context) == :allow
    end

    test "the rule cooldown is the floor: the longer of the two windows wins" do
      # Route narrows (lengthens) the cadence - accepted.
      route_longer =
        base()
        |> Map.put(:route, %{id: @route_id, throttle_seconds: 900})
        |> Map.put(:rule, %{cooldown_seconds: 600})
        |> Map.put(:last_dispatch_at, DateTime.shift(@now, second: -700))

      assert {:suppress, :throttled, detail} = Suppression.evaluate(route_longer)
      assert detail.effective_seconds == 900

      # Route tries to widen (shorten) the cadence - the rule floor still holds.
      route_shorter =
        base()
        |> Map.put(:route, %{id: @route_id, throttle_seconds: 300})
        |> Map.put(:rule, %{cooldown_seconds: 600})
        |> Map.put(:last_dispatch_at, DateTime.shift(@now, second: -400))

      assert {:suppress, :throttled, detail} = Suppression.evaluate(route_shorter)
      assert detail.effective_seconds == 600
      assert detail.cooldown_seconds == 600
      assert detail.throttle_seconds == 300
    end

    test "the rule cooldown alone throttles" do
      context =
        base()
        |> Map.put(:rule, %{cooldown_seconds: 600})
        |> Map.put(:last_dispatch_at, DateTime.shift(@now, minute: -2))

      assert {:suppress, :throttled, detail} = Suppression.evaluate(context)
      assert detail.effective_seconds == 600
    end

    test "no prior dispatch and no configured window both allow" do
      configured = Map.put(base(), :route, %{id: @route_id, throttle_seconds: 300})
      assert Suppression.evaluate(configured) == :allow

      dispatched = Map.put(base(), :last_dispatch_at, DateTime.shift(@now, second: -1))
      assert Suppression.evaluate(dispatched) == :allow
    end

    test "an explicit throttle map wins over the route and rule" do
      context =
        base()
        |> Map.put(:route, %{id: @route_id, throttle_seconds: 30})
        |> Map.put(:throttle, %{
          throttle_seconds: 3600,
          last_dispatch_at: DateTime.shift(@now, minute: -1)
        })

      assert {:suppress, :throttled, detail} = Suppression.evaluate(context)
      assert detail.effective_seconds == 3600
    end

    test "resolution close-outs are never throttled by an active cadence window" do
      base_throttled =
        base()
        |> Map.put(:route, %{id: @route_id, throttle_seconds: 300})
        |> Map.put(:rule, %{cooldown_seconds: 600})
        |> Map.put(:last_dispatch_at, DateTime.shift(@now, second: -30))

      explicit_throttled = trigger(base(), :throttled)

      for reason <- [:resolve, "resolve"] do
        assert Suppression.evaluate(Map.put(base_throttled, :lifecycle_reason, reason)) == :allow

        assert Suppression.evaluate(Map.put(explicit_throttled, :lifecycle_reason, reason)) ==
                 :allow
      end

      for reason <- [:fire, :renotify, :escalate, nil] do
        assert {:suppress, :throttled, _detail} =
                 Suppression.evaluate(Map.put(base_throttled, :lifecycle_reason, reason))
      end
    end

    test "resolution close-outs remain subject to non-cadence suppressions" do
      base_resolve_throttled =
        base()
        |> trigger(:throttled)
        |> Map.put(:lifecycle_reason, :resolve)

      assert {:suppress, :silence, _detail} =
               base_resolve_throttled
               |> trigger(:silence)
               |> Suppression.evaluate()

      assert {:suppress, :channel_disabled, _detail} =
               base_resolve_throttled
               |> trigger(:channel_disabled)
               |> Suppression.evaluate()
    end
  end
end
