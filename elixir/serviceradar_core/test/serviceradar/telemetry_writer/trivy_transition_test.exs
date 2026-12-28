defmodule ServiceRadar.TelemetryWriter.TrivyTransitionTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner

  test "scans below High leave unpromoted state quiet" do
    for severity <- 0..3 do
      input = %{
        report_key: Ecto.UUID.generate(),
        observation_id: Ecto.UUID.generate(),
        severity_id: severity,
        finding_count: 1
      }

      opts = [
        upsert_report_fn: fn ^input, nil -> {:ok, %{previous_promoted_digest: nil}} end,
        publish_transition_fn: fn _, _ -> flunk("routine scans must not publish") end,
        create_alert_fn: fn _, _ -> flunk("routine scans must not alert") end,
        advance_digest_fn: fn _, _ -> flunk("unchanged state must not advance") end
      ]

      assert {:ok, %{transition: :none, alert_created?: false, digest_advanced?: false}} =
               TrivyOwner.apply(input, opts)
    end
  end

  test "promotes High and above with the writer's severity and count" do
    for severity <- 4..6 do
      digest = "s#{severity}:n11"
      assert TrivyOwner.promoted_digest(severity, 11) == digest
      assert TrivyOwner.transition_kind(nil, digest) == :new
      assert TrivyOwner.transition_kind(digest, digest) == :none
      assert TrivyOwner.transition_kind(digest, nil) == :resolved
    end
  end
end
