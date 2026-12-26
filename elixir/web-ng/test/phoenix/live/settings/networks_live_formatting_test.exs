defmodule ServiceRadarWebNGWeb.Settings.NetworksLiveFormattingTest do
  use ExUnit.Case, async: true

  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Changes.InvalidChanges
  alias ServiceRadar.NetworkDiscovery.MapperRun
  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.Formatting

  @moduletag :db_free

  describe "format_ports_for_modes/2" do
    test "hides ports for an icmp-only profile" do
      # ICMP has no ports. An icmp-only profile still carries whatever port list
      # it was created with, and showing it claims the sweep probes those ports.
      assert Formatting.format_ports_for_modes([22, 80, 445, 3389, 5985, 5986], ["icmp"]) == "n/a"
      assert Formatting.format_ports_for_modes([22], [:icmp]) == "n/a"
    end

    test "shows ports when any mode uses them" do
      assert Formatting.format_ports_for_modes([22, 80], ["tcp"]) == "22, 80"
      assert Formatting.format_ports_for_modes([80, 22, 8443], ["icmp", "tcp"]) == "80, 22, 8443"
      assert Formatting.format_ports_for_modes([22, 80, 445, 3389, 5985, 5986], ["tcp"]) == "6 ports"
    end

    test "falls through to showing ports when modes cannot be read" do
      # Suppressing a real port list because the modes were unreadable would be
      # a worse lie than the one this fixes.
      assert Formatting.format_ports_for_modes([22, 80], nil) == "22, 80"
      assert Formatting.format_ports_for_modes([22, 80], []) == "22, 80"
    end

    test "renders an empty port list as a dash regardless of mode" do
      assert Formatting.format_ports_for_modes([], ["tcp"]) == "—"
      assert Formatting.format_ports_for_modes(nil, ["tcp"]) == "—"
    end
  end

  test "mapper run validation messages are bounded" do
    unbounded_message = String.duplicate("mapper unavailable ", 30)

    error =
      [fields: [:agent_id], message: unbounded_message]
      |> InvalidChanges.exception()
      |> Ash.Error.to_error_class()

    message = Formatting.format_mapper_run_error(error)

    assert String.length(message) == 240
    assert String.ends_with?(message, "…")
  end

  test "a failed job save explains a rejected setting and never shows submitted values" do
    invalid = fn opts ->
      opts |> InvalidAttribute.exception() |> Ash.Error.to_error_class() |> Formatting.format_mapper_save_error()
    end

    assert invalid.(field: :interval, message: "Use hours.", value: "example-value") == "Use hours."
    assert Formatting.format_mapper_save_error("Narrow the query.") == "Narrow the query."

    for field <- [
          :discovery_mode,
          :snmp_credential_secret_id,
          :seed,
          :base_url,
          :insecure_skip_verify,
          :credential_secret_id
        ] do
      message = "Changing where a stored credential is used needs permission to manage credentials."
      assert invalid.(field: field, message: message, value: "example-value") == message
    end

    for reason <- [
          invalid.(field: :api_key, message: "example-secret is invalid", value: "example-secret"),
          invalid.(field: :password, message: "example-secret is invalid", value: "example-secret"),
          Formatting.format_mapper_save_error({:database_error, "example-secret"}),
          Formatting.format_mapper_save_error(%RuntimeError{message: "example-secret"})
        ] do
      assert reason == "Check the job settings and your permissions, then try again."
    end
  end

  test "expected mapper availability errors stay actionable" do
    assert Formatting.format_mapper_run_error(:agent_offline) =~
             "No online mapper-capable agent"

    assert Formatting.format_mapper_run_error({:agent_offline, "agent-1"}) =~
             "assigned mapper agent is offline"
  end

  test "mapper run validation preserves the registry outage recovery message" do
    error =
      [fields: [:agent_id], message: MapperRun.message(:registry_unavailable)]
      |> InvalidChanges.exception()
      |> Ash.Error.to_error_class()

    assert Formatting.format_mapper_run_error(error) ==
             "The agent registry is unavailable. Wait a moment, then try again."
  end
end
