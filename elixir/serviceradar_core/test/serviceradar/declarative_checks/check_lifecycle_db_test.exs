defmodule ServiceRadar.DeclarativeChecks.CheckLifecycleDbTest do
  @moduledoc """
  `DeclarativeChecks.create_check/2` and `update_check/3`, the functions behind the
  `/api/v2/declarative-checks` endpoints and the settings UI.

  Both run inside their own `Repo.transaction`, where Ash holds back resource
  notifications. A created check got no `StatefulAlertRule` (#7521), and every update
  was refused because `confirm_detach` was set after the changeset was validated (#7522).
  """

  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.DeclarativeChecks
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, actor: SystemActor.system(:declarative_check_lifecycle_db_test)}
  end

  test "creating an enabled check creates its alert rule", %{actor: actor} do
    slug = unique_slug()

    assert {:ok, check} = DeclarativeChecks.create_check(check_doc(slug, 1), actor: actor)
    assert check.state == :enabled

    rule = alert_rule!(slug, actor)
    assert rule.enabled
    assert rule.threshold == 1
    assert rule.match["attribute_equals"]["check_slug"] == slug
    assert rule.match["attribute_equals"]["to_status"] == ["down", "unknown"]
  end

  test "updating a check succeeds and carries its alert policy to the rule", %{actor: actor} do
    slug = unique_slug()
    {:ok, _check} = DeclarativeChecks.create_check(check_doc(slug, 1), actor: actor)

    update = slug |> check_doc(3) |> Map.delete("slug")
    assert {:ok, updated} = DeclarativeChecks.update_check(slug, update, actor: actor)
    assert updated.alert_policy["threshold"] == 3

    assert alert_rule!(slug, actor).threshold == 3
  end

  defp alert_rule!(slug, actor) do
    StatefulAlertRule
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(name == ^"declarative_check:#{slug}")
    |> Ash.read_one!(actor: actor, domain: ServiceRadar.Observability)
    |> tap(&assert(&1, "no StatefulAlertRule for declarative_check:#{slug}"))
  end

  defp unique_slug, do: "lifecycle-check-#{System.unique_integer([:positive])}"

  # The shape the API controller passes on: string keys, as decoded from JSON.
  defp check_doc(slug, threshold) do
    %{
      "schema_version" => 1,
      "slug" => slug,
      "name" => "Lifecycle check #{slug}",
      "state" => "enabled",
      "schedule" => %{"interval_seconds" => 300, "timeout_seconds" => 20, "jitter_seconds" => 0},
      "target_binding" => %{"mode" => "singleton"},
      "inputs" => [],
      "credential_slots" => [],
      "nodes" => [
        %{
          "id" => "probe",
          "kind" => "http_request",
          "config" => %{
            "url" => "https://example.test/health",
            "method" => "GET",
            "expected_statuses" => [200]
          }
        },
        %{
          "id" => "assert",
          "kind" => "threshold_assert",
          "config" => %{"field" => "latency_ms", "crit" => %{"op" => ">=", "value" => 2_000}}
        },
        %{"id" => "out", "kind" => "alert_output", "config" => %{}}
      ],
      "edges" => [
        %{
          "id" => "e1",
          "source" => "probe",
          "source_handle" => "signal",
          "target" => "assert",
          "target_handle" => "in"
        },
        %{
          "id" => "e2",
          "source" => "assert",
          "source_handle" => "verdict",
          "target" => "out",
          "target_handle" => "in"
        }
      ],
      "alert_policy" => %{
        "open_on_statuses" => ["down", "unknown"],
        "threshold" => threshold,
        "window_seconds" => 300
      }
    }
  end
end
