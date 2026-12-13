defmodule ServiceRadar.DeclarativeChecks.AssignmentCompilerDbTest do
  @moduledoc """
  Database-backed regression tests for `DeclarativeChecks.AssignmentCompiler`
  target loading over keyset-paginated `Device` reads and
  `DependencyResolvers.declarative_check_binding_agents/1`.
  """

  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.DependencyResolvers
  alias ServiceRadar.DeclarativeChecks.AssignmentCompiler
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheck
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "compiles srql_devices-bound edge HTTP checks against real paginated Device records" do
    actor = SystemActor.system(:declarative_check_compiler_db_test)
    unique = System.unique_integer([:positive])
    device_uid = "sr:decl-http-target-#{unique}"
    device_ip = TestSupport.unique_device_ip()
    agent_id = "agent-decl-http-#{unique}"
    now = DateTime.utc_now()

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: device_uid,
          hostname: "http-target-#{unique}.example.test",
          ip: device_ip,
          type_id: 6,
          is_available: true,
          first_seen_time: now,
          last_seen_time: now
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, check} =
      DeclarativeCheck
      |> Ash.Changeset.for_create(
        :create,
        %{
          schema_version: 1,
          slug: "decl-http-device-#{unique}",
          name: "Synthetic Device HTTP Check #{unique}",
          state: :enabled,
          managed: false,
          parameter_overrides: %{},
          schedule: %{"interval_seconds" => 30, "timeout_seconds" => 10, "jitter_seconds" => 0},
          target_binding: %{
            "mode" => "srql_devices",
            "scope_query" => "in:devices uid:\"#{device_uid}\""
          },
          inputs: [],
          credential_slots: [],
          nodes: [
            %{
              "id" => "probe_1",
              "kind" => "http_request",
              "label" => "HTTP GET /health",
              "config" => %{
                "url" => "http://{{target.ip}}:18080/health",
                "method" => "GET",
                "expected_statuses" => [200],
                "timeout_ms" => 5_000,
                "agent_id" => agent_id
              }
            },
            %{
              "id" => "assert_1",
              "kind" => "threshold_assert",
              "label" => "Latency Threshold",
              "config" => %{
                "field" => "latency_ms",
                "warn" => %{"op" => ">=", "value" => 500},
                "crit" => %{"op" => ">=", "value" => 2_000},
                "fail_closed_field" => "probe_failed"
              }
            },
            %{
              "id" => "out_1",
              "kind" => "alert_output",
              "label" => "Verdict",
              "config" => %{}
            }
          ],
          edges: [
            %{
              "id" => "e1",
              "source" => "probe_1",
              "source_handle" => "signal",
              "target" => "assert_1",
              "target_handle" => "in"
            },
            %{
              "id" => "e2",
              "source" => "assert_1",
              "source_handle" => "verdict",
              "target" => "out_1",
              "target_handle" => "in"
            }
          ],
          alert_policy: %{"emit_ocsf_transition" => true, "open_on_statuses" => ["down"]},
          ui_layout: %{"nodes" => %{}}
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    assert {:ok, [spec]} = AssignmentCompiler.compile_check(check, actor: actor)
    assert spec.agent_id == agent_id

    assert [target] = spec.params["targets"]
    assert target["target_key"] == "device:#{device_uid}"
    assert target["device_uid"] == device_uid
    assert target["ip"] == device_ip
    assert "#{device_ip}/32" in spec.permissions.allowed_networks
    assert 18_080 in spec.permissions.allowed_ports

    assert DependencyResolvers.declarative_check_binding_agents(%{check_id: check.id}) == [
             agent_id
           ]
  end
end
