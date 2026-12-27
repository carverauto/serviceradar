defmodule ServiceRadar.Automation.Ansible.WeeklyDelegationTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Automation.Ansible.WeeklyDelegation

  test "group confirmation survives the database UUID text round trip" do
    group = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    owner = Ecto.UUID.generate()
    resolution = %{playbook_id: Ecto.UUID.generate()}
    preview = WeeklyDelegation.reviewed_plan(resolution, owner, String.upcase(group), "Mon@03:00")
    assert preview.group_id == group
    assert WeeklyDelegation.reviewed_plan(resolution, owner, group, "Mon@03:00") == preview

    other = WeeklyDelegation.reviewed_plan(resolution, owner, Ecto.UUID.generate(), "Mon@03:00")
    refute other.confirmation == preview.confirmation
  end

  test "weekly slots are UTC, strictly in the future and roll across years" do
    assert {:ok, ~U[2027-01-04 03:00:00Z]} =
             WeeklyDelegation.next_slot("Mon@03:00", ~U[2026-12-28 03:00:00Z])

    assert {:ok, ~U[2026-12-28 03:00:00Z]} =
             WeeklyDelegation.next_slot("Mon@03:00", ~U[2026-12-28 02:59:59Z])

    for invalid <- [nil, "* * * * *", "Sat@24:00", "Sun@03:60", "Tue@1:00"] do
      assert {:error, :invalid_weekly_time} =
               WeeklyDelegation.next_slot(invalid, DateTime.utc_now())
    end
  end
end
