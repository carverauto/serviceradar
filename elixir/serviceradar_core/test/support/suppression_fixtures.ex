defmodule ServiceRadar.TestSupport.SuppressionFixtures do
  @moduledoc false

  # 2026-08-11 is a Tuesday. Several schedule assertions depend on that.
  @now ~U[2026-08-11 14:00:00.000000Z]
  @past ~U[2026-08-11 10:00:00.000000Z]
  @future ~U[2026-08-11 18:00:00.000000Z]

  @alert_id "alert-1"
  @route_id "route-1"
  @policy_id "policy-1"
  @channel_id "channel-1"

  @business_hours %{
    "days" => ["mon", "tue", "wed", "thu", "fri"],
    "start_time" => "09:00",
    "end_time" => "17:00"
  }

  def now, do: @now
  def past, do: @past
  def future, do: @future
  def alert_id, do: @alert_id
  def route_id, do: @route_id
  def policy_id, do: @policy_id
  def channel_id, do: @channel_id
  def business_hours, do: @business_hours

  def base(overrides \\ %{}) do
    Map.merge(
      %{
        now: @now,
        alert: %{id: @alert_id, status: :pending, device_uid: "dev-1"},
        route: %{id: @route_id},
        policy: %{id: @policy_id},
        step: %{step_number: 1, condition: :if_unacknowledged},
        channel: %{id: @channel_id, enabled: true, execution_route: :control_plane},
        provider: %{id: "provider-1", status: :active}
      },
      overrides
    )
  end

  def acknowledged_context do
    Map.put(base(), :alert, %{id: @alert_id, status: :acknowledged, acknowledged_at: @past})
  end

  def silence(overrides \\ %{}) do
    Map.merge(
      %{
        id: "silence-1",
        state: :active,
        starts_at: @past,
        ends_at: @future,
        matchers: %{}
      },
      overrides
    )
  end

  def schedule(overrides \\ %{}) do
    Map.merge(
      %{
        id: "schedule-1",
        enabled: true,
        timezone: "Etc/UTC",
        mode: :active_within,
        windows: [@business_hours]
      },
      overrides
    )
  end

  def evening_window do
    %{
      "days" => ["mon", "tue", "wed", "thu", "fri"],
      "start_time" => "18:00",
      "end_time" => "22:00"
    }
  end

  def attrs_next({:suppress, :throttled, detail}), do: detail.next_eligible_at

  # Each trigger makes exactly one reason true, and only that reason, so the
  # precedence matrix can compose any two of them.
  def trigger(context, :device_out_of_service) do
    Map.put(context, :device, %{device_uid: "dev-1", is_active: false})
  end

  def trigger(context, :silence), do: Map.put(context, :silences, [silence()])

  def trigger(context, :schedule) do
    Map.put(context, :schedule, schedule(%{windows: [%{@business_hours | "days" => ["sun"]}]}))
  end

  def trigger(context, :snoozed) do
    Map.put(context, :alert, %{
      id: @alert_id,
      status: :pending,
      device_uid: "dev-1",
      snooze_until: @future
    })
  end

  def trigger(context, :throttled) do
    Map.put(context, :throttle, %{
      throttle_seconds: 300,
      last_dispatch_at: DateTime.shift(@now, minute: -1)
    })
  end

  def trigger(context, :acknowledged) do
    Map.put(context, :alert, %{
      id: @alert_id,
      status: :acknowledged,
      device_uid: "dev-1",
      acknowledged_at: @past
    })
  end

  def trigger(context, :channel_disabled), do: put_in(context, [:channel, :enabled], false)
  def trigger(context, :no_matching_route), do: Map.put(context, :route, nil)
end
