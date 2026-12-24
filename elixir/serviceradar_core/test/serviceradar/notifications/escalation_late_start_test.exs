defmodule ServiceRadar.Notifications.EscalationLateStartTest do
  @moduledoc """
  A ladder whose first notification was missed and is made up hours later must
  still page one rung at a time.
  """

  use ExUnit.Case, async: true

  alias ServiceRadar.Notifications.Escalation

  @fire_time ~U[2026-08-11 12:00:00.000000Z]
  @late 18_000
  @policy %{repeat_count: 3, repeat_interval_seconds: 900}

  test "only the first step pages, however many steps and repeats are overdue" do
    plan = plan(now: at(@late), late_start_at: at(@late))

    assert plan.dispatches == [{1, "chat", at(@late)}, {1, "mail", at(@late)}]
    assert plan.next_due_at == at(@late + 300)
  end

  test "a late start a fraction of a second after now still pages the first step" do
    plan = plan(now: at(@late), late_start_at: DateTime.add(at(@late), 500, :millisecond))

    assert plan.dispatches == [{1, "chat", at(@late)}, {1, "mail", at(@late)}]
    assert plan.next_due_at == at(@late + 300)
  end

  test "later requests keep the late start without being told again" do
    started = [{1, "chat", at(@late)}, {1, "mail", at(@late)}]

    assert plan(now: at(@late + 299), dispatched: started).dispatches == []

    assert plan(now: at(@late + 300), dispatched: started).dispatches ==
             [{2, "pager", at(@late + 300)}]

    # The first repeat starts one interval after the last step.
    paged = [{2, "pager", at(@late + 300)} | started]

    assert plan(now: at(@late + 1200), dispatched: paged).dispatches ==
             [{1, "chat", at(@late + 1200)}, {1, "mail", at(@late + 1200)}]
  end

  test "a ladder that already started on time does not start again" do
    on_time = [{1, "chat", at(0)}, {1, "mail", at(0)}]
    plan = plan(now: at(200), late_start_at: at(150), dispatched: on_time)

    assert plan.origin == @fire_time
    assert plan.dispatches == []
  end

  test "a delay on the first step is not waited for a second time" do
    steps = [step(1, 300, ["chat"]), step(2, 600, ["pager"])]
    plan = plan(steps: steps, now: at(@late), late_start_at: at(@late))

    assert plan.dispatches == [{1, "chat", at(@late)}]
    assert plan.next_due_at == at(@late + 300)
  end

  test "a first step that is not due yet stays due at its own time" do
    steps = [step(1, 300, ["chat"])]
    plan = plan(steps: steps, now: at(150), late_start_at: at(150))

    assert plan.dispatches == []
    assert plan.next_due_at == at(300)
  end

  defp plan(overrides) do
    overrides
    |> Enum.into(%{
      fire_time: @fire_time,
      alert: %{status: :pending},
      policy: @policy,
      steps: [step(1, 0, ["chat", "mail"]), step(2, 300, ["pager"])]
    })
    |> Escalation.plan()
  end

  defp step(number, delay_seconds, channel_ids) do
    %{
      step_number: number,
      delay_seconds: delay_seconds,
      condition: :if_unacknowledged,
      channel_ids: channel_ids
    }
  end

  defp at(offset_seconds), do: DateTime.shift(@fire_time, second: offset_seconds)
end
