defmodule ServiceRadar.Notifications.SuppressionTest do
  use ExUnit.Case, async: true

  import ServiceRadar.TestSupport.SuppressionFixtures

  alias ServiceRadar.Notifications.Suppression

  @now now()
  @past past()
  @future future()
  @alert_id alert_id()

  describe "the reason vocabulary" do
    test "is closed and enumerated in precedence order" do
      assert Suppression.reasons() == [
               :device_out_of_service,
               :silence,
               :schedule,
               :snoozed,
               :throttled,
               :acknowledged,
               :channel_disabled,
               :dependency,
               :no_matching_route
             ]
    end

    test "precedence is the reason list, so docs and behaviour cannot drift" do
      assert Suppression.precedence() == Suppression.reasons()
    end

    test "the reserved :dependency reason is excluded from what this change emits" do
      refute :dependency in Suppression.emittable_reasons()
      assert Suppression.emittable_reasons() == Suppression.reasons() -- [:dependency]
    end
  end

  describe "evaluate/1 contract" do
    test "a clean candidate dispatch is allowed" do
      assert Suppression.evaluate(base()) == :allow
    end

    test "the evaluation instant is an input, not a clock read" do
      assert_raise ArgumentError, ~r/requires `:now`/, fn ->
        Suppression.evaluate(%{alert: %{id: @alert_id}})
      end

      assert_raise ArgumentError, ~r/requires `:now`/, fn ->
        Suppression.evaluate(%{now: "2026-08-11T14:00:00Z"})
      end
    end

    test "the same context always yields the same outcome" do
      context = trigger(base(), :silence)

      assert Suppression.evaluate(context) == Suppression.evaluate(context)
      assert Suppression.evaluate(context) == Suppression.evaluate(context)
    end

    test "moving `now` forward changes the answer without changing anything else" do
      context = trigger(base(), :snoozed)

      assert {:suppress, :snoozed, _} = Suppression.evaluate(context)
      assert Suppression.evaluate(%{context | now: @future}) == :allow
    end
  end

  describe ":device_out_of_service" do
    test "an inactive subject device withholds the dispatch" do
      context = Map.put(base(), :device, %{id: "d1", device_uid: "dev-1", is_active: false})

      assert {:suppress, :device_out_of_service, detail} = Suppression.evaluate(context)
      assert detail.device_uid == "dev-1"
    end

    test "an active device does not suppress" do
      context = Map.put(base(), :device, %{device_uid: "dev-1", is_active: true})

      assert Suppression.evaluate(context) == :allow
    end

    test "a missing device fails open, because a false suppression is an unheard outage" do
      assert Suppression.evaluate(Map.put(base(), :device, nil)) == :allow
      assert Suppression.evaluate(base()) == :allow
    end

    test "the check is defence in depth for alerts created off the stateful engine" do
      # A device can leave service between alert creation and routing.
      trivy_alert = %{id: @alert_id, status: :pending, device_uid: "dev-1"}

      context =
        base()
        |> Map.put(:alert, trivy_alert)
        |> Map.put(:device, %{is_active: false})

      assert {:suppress, :device_out_of_service, detail} = Suppression.evaluate(context)
      assert detail.device_uid == "dev-1"
    end

    test "device_out_of_service?/1 is exposed for callers" do
      assert Suppression.device_out_of_service?(%{is_active: false})
      refute Suppression.device_out_of_service?(%{is_active: true})
      refute Suppression.device_out_of_service?(nil)
    end
  end

  describe ":silence" do
    test "an active, in-window silence withholds the dispatch" do
      context = Map.put(base(), :silences, [silence()])

      assert {:suppress, :silence, detail} = Suppression.evaluate(context)
      assert detail.silence_id == "silence-1"
      assert detail.ends_at == @future
    end

    test "only the :active state suppresses" do
      for state <- [:scheduled, :expired, :cancelled] do
        context = Map.put(base(), :silences, [silence(%{state: state})])

        assert Suppression.evaluate(context) == :allow, "state #{state} must not suppress"
      end
    end

    test "a cancelled silence stops suppressing immediately, without waiting for ends_at" do
      context = Map.put(base(), :silences, [silence(%{state: :cancelled, ends_at: @future})])

      assert Suppression.evaluate(context) == :allow
    end

    test "the window is re-checked, so a lagging sweeper cannot extend a silence" do
      elapsed = silence(%{state: :active, ends_at: @past})

      assert Suppression.evaluate(Map.put(base(), :silences, [elapsed])) == :allow
    end

    test "the window start is inclusive and the window end is exclusive" do
      starting = silence(%{starts_at: @now, ends_at: @future})
      ending = silence(%{starts_at: @past, ends_at: @now})

      assert {:suppress, :silence, _} =
               Suppression.evaluate(Map.put(base(), :silences, [starting]))

      assert Suppression.evaluate(Map.put(base(), :silences, [ending])) == :allow
    end

    test "a silence that has not started yet does not suppress" do
      pending = silence(%{starts_at: @future, ends_at: ~U[2026-08-12 00:00:00.000000Z]})

      assert Suppression.evaluate(Map.put(base(), :silences, [pending])) == :allow
    end

    test "matchers are evaluated through the one shared grammar evaluator" do
      # `Router` asks the same question of the same document; a second matcher
      # implementation here is exactly what MatchExpression was unified to
      # prevent.
      matchers = %{"field" => "alert.severity", "equals" => "critical"}

      context =
        base()
        |> Map.put(:alert, %{id: @alert_id, status: :pending, severity: :critical})
        |> Map.put(:silences, [silence(%{matchers: matchers})])

      assert {:suppress, :silence, _} = Suppression.evaluate(context)

      non_matching = put_in(context, [:alert, :severity], :warning)
      assert Suppression.evaluate(non_matching) == :allow
    end

    test "an empty matcher document mutes everything, which is the documented capability" do
      context = Map.put(base(), :silences, [silence(%{matchers: %{}})])

      assert {:suppress, :silence, _} = Suppression.evaluate(context)
    end

    test "a matcher document that cannot be evaluated stops muting rather than muting all" do
      unevaluable = [
        %{"field" => "alert.severity"},
        %{"all" => "not a list"},
        %{"field" => "alert.severity", "matches" => "["}
      ]

      for matchers <- unevaluable do
        context = Map.put(base(), :silences, [silence(%{matchers: matchers})])

        assert Suppression.evaluate(context) == :allow,
               "#{inspect(matchers)} must not suppress"
      end
    end

    test "a caller that pre-narrowed its silence list may supply its own matcher" do
      context =
        base()
        |> Map.put(:silences, [
          silence(%{matchers: %{"field" => "alert.severity", "equals" => "critical"}})
        ])
        |> Map.put(:silence_matcher, fn _document, _subject -> true end)

      assert {:suppress, :silence, _} = Suppression.evaluate(context)

      never = Map.put(context, :silence_matcher, fn _document, _subject -> false end)
      assert Suppression.evaluate(never) == :allow
    end

    test "a richer match subject may be supplied by the caller" do
      matchers = %{"field" => "device.hostname", "equals" => "core-sw-1"}

      context =
        base()
        |> Map.put(:silences, [silence(%{matchers: matchers})])
        |> Map.put(:match_subject, %{
          "alert" => %{id: @alert_id},
          "device" => %{hostname: "core-sw-1"}
        })

      assert {:suppress, :silence, _} = Suppression.evaluate(context)
    end

    test "the first suppressing silence in caller order is the one recorded" do
      silences = [
        silence(%{id: "expired", state: :expired}),
        silence(%{id: "first-active"}),
        silence(%{id: "second-active"})
      ]

      assert {:suppress, :silence, detail} =
               Suppression.evaluate(Map.put(base(), :silences, silences))

      assert detail.silence_id == "first-active"
    end

    test "an empty or absent silence list allows" do
      assert Suppression.evaluate(Map.put(base(), :silences, [])) == :allow
      assert Suppression.evaluate(Map.put(base(), :silences, nil)) == :allow
    end
  end
end
