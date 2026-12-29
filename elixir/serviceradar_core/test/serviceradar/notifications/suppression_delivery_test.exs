defmodule ServiceRadar.Notifications.SuppressionDeliveryTest do
  use ExUnit.Case, async: true

  import ServiceRadar.TestSupport.SuppressionFixtures

  alias ServiceRadar.Notifications.Suppression

  @now now()
  @past past()
  @future future()
  @orderable Suppression.precedence() -- [:dependency]
  @alert_id alert_id()
  @route_id route_id()
  @policy_id policy_id()
  @channel_id channel_id()

  describe ":acknowledged" do
    test "an :if_unacknowledged step is withheld once the alert is acknowledged" do
      context = acknowledged_context()

      assert {:suppress, :acknowledged, detail} = Suppression.evaluate(context)
      assert detail.condition == :if_unacknowledged
      assert detail.step_number == 1
    end

    test "an :always step still fires for an acknowledged alert" do
      context = put_in(acknowledged_context(), [:step, :condition], :always)

      assert Suppression.evaluate(context) == :allow
    end

    test "a missing step defaults to :if_unacknowledged, the safe condition" do
      context = Map.delete(acknowledged_context(), :step)

      assert {:suppress, :acknowledged, detail} = Suppression.evaluate(context)
      assert detail.condition == :if_unacknowledged
    end

    test "acknowledgement keys on status, never on acknowledged_at" do
      # `update :reopen` does not clear acknowledged_at, and `transition
      # :escalate` moves an acknowledged alert to :escalated while leaving it
      # populated. Keying on the timestamp would silence a reopened or escalated
      # alert forever.
      for status <- [:pending, :escalated] do
        reopened = %{
          id: @alert_id,
          status: status,
          acknowledged_at: @past,
          acknowledged_by: "someone"
        }

        context = Map.put(base(), :alert, reopened)

        assert Suppression.evaluate(context) == :allow
        refute Suppression.acknowledged?(reopened)
      end
    end

    test "acknowledged?/1 is exposed so the escalation core cannot disagree" do
      assert Suppression.acknowledged?(%{status: :acknowledged})
      refute Suppression.acknowledged?(%{status: :pending})
      refute Suppression.acknowledged?(nil)
    end
  end

  describe ":channel_disabled" do
    test "a disabled channel is recorded, not skipped silently" do
      context = put_in(base(), [:channel, :enabled], false)

      assert {:suppress, :channel_disabled, detail} = Suppression.evaluate(context)
      assert detail.channel_id == @channel_id
      assert detail.channel_enabled == false
    end

    test "a provider outside :active disables its channels" do
      for status <- [:draft, :disabled] do
        context = Map.put(base(), :provider, %{id: "provider-1", status: status})

        assert {:suppress, :channel_disabled, detail} = Suppression.evaluate(context)
        assert detail.provider_status == status
      end
    end

    test "an active provider allows" do
      assert Suppression.evaluate(Map.put(base(), :provider, %{status: :active})) == :allow
    end

    test "the provider may be reached through the channel" do
      context =
        base()
        |> Map.delete(:provider)
        |> Map.put(:channel, %{
          id: @channel_id,
          enabled: true,
          provider: %{status: :disabled}
        })

      assert {:suppress, :channel_disabled, _} = Suppression.evaluate(context)
    end

    test "an unknown provider and an absent channel both fail open" do
      assert Suppression.evaluate(Map.delete(base(), :provider)) == :allow
      assert Suppression.evaluate(Map.put(base(), :channel, nil)) == :allow
    end

    test "channel health alone never suppresses" do
      unhealthy = put_in(base(), [:channel, :enabled], true)
      unhealthy = put_in(unhealthy, [:channel, :health], :failing)

      assert Suppression.evaluate(unhealthy) == :allow
    end
  end

  describe ":no_matching_route" do
    test "an alert that matched zero enabled routes is recorded, never discarded" do
      context = Map.put(base(), :route, nil)

      assert Suppression.evaluate(context) == {:suppress, :no_matching_route, %{}}
    end

    test "an absent :route key is the same decision as an explicit nil" do
      assert Suppression.evaluate(Map.delete(base(), :route)) ==
               {:suppress, :no_matching_route, %{}}
    end
  end

  describe ":dependency is reserved" do
    test "it never fires, whatever the context says" do
      contexts = [
        base(),
        Map.put(base(), :route, nil),
        Map.put(base(), :dependency, %{parent_device_uid: "switch-1", parent_down: true}),
        Map.put(base(), :parent_device, %{is_active: false})
      ]

      for context <- contexts do
        refute match?({:suppress, :dependency, _}, Suppression.evaluate(context))
      end
    end

    test "it still holds its documented place in the precedence order" do
      assert Enum.at(Suppression.precedence(), 7) == :dependency
    end
  end

  describe "precedence between simultaneously true reasons" do
    # The first matching reason is the single value recorded on the delivery
    # row, so the order is contract, not accident. Every ordered pair is
    # asserted, except the one pair that cannot both hold - see below.
    for {higher, higher_index} <- Enum.with_index(@orderable),
        {lower, lower_index} <- Enum.with_index(@orderable),
        higher_index < lower_index,
        {higher, lower} != {:snoozed, :acknowledged} do
      test "#{higher} outranks #{lower}" do
        context =
          base()
          |> trigger(unquote(higher))
          |> trigger(unquote(lower))

        assert {:suppress, unquote(higher), _detail} = Suppression.evaluate(context)
      end
    end

    test ":snoozed and :acknowledged cannot both hold" do
      # Acknowledging nils snooze_until and moves status to :acknowledged, and
      # "snoozed" is derived as `status in [:pending, :escalated] and
      # snooze_until > now`. The pair is excluded from the matrix above because
      # the alert resource makes it unreachable, not because the order is
      # undefined.
      alert = %{id: @alert_id, status: :acknowledged, snooze_until: @future}

      refute Suppression.snoozed?(alert, @now)
      assert {:suppress, :acknowledged, _} = Suppression.evaluate(Map.put(base(), :alert, alert))
    end

    test "an inactive device outranks a route nobody configured" do
      # Both are true for a decommissioned device with no route. Reporting the
      # device is what ends the investigation: writing the route would not have
      # produced a page either.
      context =
        base()
        |> Map.put(:route, nil)
        |> Map.put(:device, %{device_uid: "dev-1", is_active: false})

      assert {:suppress, :device_out_of_service, _} = Suppression.evaluate(context)
    end
  end

  describe "re-evaluation at every dispatch" do
    test "a decision allowed at routing time is suppressed at dispatch time" do
      # design D5 property 1: the device is marked out of service between
      # routing and escalation step 2 fifteen minutes later.
      routing_context = base()
      assert Suppression.evaluate(routing_context) == :allow

      dispatch_context =
        routing_context
        |> Map.put(:now, DateTime.shift(@now, minute: 15))
        |> Map.put(:device, %{device_uid: "dev-1", is_active: false})
        |> Map.put(:step, %{step_number: 2, condition: :if_unacknowledged})

      assert {:suppress, :device_out_of_service, _} = Suppression.evaluate(dispatch_context)
    end

    test "a silence created after routing suppresses the later retry" do
      assert Suppression.evaluate(base()) == :allow

      retry_context =
        base()
        |> Map.put(:now, DateTime.shift(@now, minute: 2))
        |> Map.put(:silences, [silence()])

      assert {:suppress, :silence, _} = Suppression.evaluate(retry_context)
    end

    test "an expiring silence stops suppressing on the next evaluation" do
      context = Map.put(base(), :silences, [silence(%{ends_at: DateTime.shift(@now, minute: 1)})])

      assert {:suppress, :silence, _} = Suppression.evaluate(context)
      assert Suppression.evaluate(%{context | now: DateTime.shift(@now, second: 61)}) == :allow
    end

    test "nothing is cached between calls" do
      allowed = base()
      suppressed = trigger(base(), :silence)

      assert Suppression.evaluate(allowed) == :allow
      assert {:suppress, :silence, _} = Suppression.evaluate(suppressed)
      assert Suppression.evaluate(allowed) == :allow
      assert {:suppress, :silence, _} = Suppression.evaluate(suppressed)
    end
  end

  describe "to_delivery_attributes/2" do
    test "an allowed dispatch has nothing to persist" do
      assert Suppression.to_delivery_attributes(:allow, base()) == :allow
    end

    test "a suppression carries the collapse identity tuple and the reason" do
      context = base() |> trigger(:silence) |> Map.put(:dedupe_key, "rule-1|device_id=abc")
      outcome = Suppression.evaluate(context)

      assert {:ok, attrs} = Suppression.to_delivery_attributes(outcome, context)

      assert attrs.alert_id == @alert_id
      assert attrs.policy_id == @policy_id
      assert attrs.step_number == 1
      assert attrs.channel_id == @channel_id
      assert attrs.dedupe_key == "rule-1|device_id=abc"
      assert attrs.suppression_reason == :silence
      assert attrs.route_id == @route_id
      assert attrs.execution_route == :control_plane
    end

    test "an unrouted decision carries null policy, step, and channel" do
      context =
        base()
        |> Map.put(:route, nil)
        |> Map.delete(:policy)
        |> Map.delete(:step)
        |> Map.delete(:channel)

      outcome = Suppression.evaluate(context)

      assert {:ok, attrs} = Suppression.to_delivery_attributes(outcome, context)
      assert attrs.suppression_reason == :no_matching_route
      assert attrs.route_id == nil
      assert attrs.policy_id == nil
      assert attrs.step_number == nil
      assert attrs.channel_id == nil
    end

    test "the alert snapshot is carried through and defaults to an empty map" do
      snapshot = %{"title" => "Device down", "severity" => "critical"}
      context = base() |> Map.put(:route, nil) |> Map.put(:alert_snapshot, snapshot)

      assert {:ok, attrs} =
               Suppression.to_delivery_attributes(Suppression.evaluate(context), context)

      assert attrs.alert_snapshot == snapshot

      bare = Map.put(base(), :route, nil)

      assert {:ok, %{alert_snapshot: %{}}} =
               Suppression.to_delivery_attributes(Suppression.evaluate(bare), bare)
    end

    test "result_summary is JSON encodable and carries only ids, times, and the reason" do
      context =
        base()
        |> Map.put(:route, %{id: @route_id, throttle_seconds: 300})
        |> Map.put(:last_dispatch_at, DateTime.shift(@now, minute: -1))

      outcome = Suppression.evaluate(context)
      assert {:ok, attrs} = Suppression.to_delivery_attributes(outcome, context)

      assert %{"suppression" => summary} = attrs.result_summary
      assert summary["reason"] == "throttled"
      assert summary["evaluated_at"] == DateTime.to_iso8601(@now)
      assert summary["detail"]["effective_seconds"] == 300
      assert summary["detail"]["next_eligible_at"] == DateTime.to_iso8601(attrs_next(outcome))

      assert is_binary(Jason.encode!(attrs.result_summary))
    end

    test "atoms in the detail are stringified rather than persisted as atoms" do
      context = trigger(base(), :schedule)
      outcome = Suppression.evaluate(context)

      assert {:ok, attrs} = Suppression.to_delivery_attributes(outcome, context)
      assert get_in(attrs.result_summary, ["suppression", "detail", "mode"]) == "active_within"
      assert is_binary(Jason.encode!(attrs.result_summary))
    end

    test "every emittable reason round-trips to a JSON encodable summary" do
      for reason <- Suppression.emittable_reasons() do
        context = trigger(base(), reason)
        outcome = Suppression.evaluate(context)

        assert {:suppress, ^reason, _} = outcome
        assert {:ok, attrs} = Suppression.to_delivery_attributes(outcome, context)
        assert attrs.suppression_reason == reason
        assert is_binary(Jason.encode!(attrs.result_summary))
      end
    end
  end
end
