defmodule ServiceRadar.Webhooks.GitHubTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Webhooks.Endpoint
  alias ServiceRadar.Webhooks.GitHub

  @moduletag :db_free

  @received ~U[2026-01-03 00:00:00Z]
  @repo %{"id" => 7, "full_name" => "Example/Widget"}

  defp endpoint(overrides \\ %{}) do
    Map.merge(
      %{
        id: "00000000-0000-4000-8000-000000000021",
        subscriptions: ~w(deployment_status workflow_run pull_request),
        organizations: ["example"],
        repositories: []
      },
      overrides
    )
  end

  @manage "settings.webhooks.manage"
  @keys "settings.credentials.manage"
  @plugins "settings.plugins.manage"

  defp actor(permissions),
    do: %{
      id: "user:#{Enum.join(permissions, "+")}",
      role: :viewer,
      permissions: MapSet.new(permissions)
    }

  defp can?(subject, permissions),
    do: Ash.can?(subject, actor(permissions), run_queries?: false, maybe_is: false)

  defp normalize(kind, payload, ep \\ endpoint()),
    do: GitHub.normalize(ep, "00000000-0000-4000-8000-000000000022", kind, payload, @received)

  # The same cases the agent receiver asserts in receiver_test.go, so both
  # placements give a delivery the spec's ping, filtered, invalid or forbidden
  # disposition.
  test "central dispositions follow the ping, filtering and scope contract" do
    assert :ping = normalize("ping", %{"hook_id" => 9, "repository" => @repo})
    assert :ping = normalize("ping", %{"hook_id" => 9, "organization" => %{"login" => "example"}})
    assert :invalid = normalize("ping", %{"repository" => @repo})
    assert :forbidden = normalize("ping", %{"hook_id" => 9, "organization" => %{"login" => ""}})

    assert :filtered =
             normalize("release", %{"repository" => @repo, "release" => %{"tag_name" => "v1"}})

    assert :filtered = normalize("issues", %{"repository" => @repo})

    assert :invalid =
             normalize("deployment_status", %{
               "repository" => %{"id" => 7, "full_name" => "example/widget/extra"}
             })

    assert :forbidden =
             normalize("deployment_status", %{"repository" => %{"full_name" => "example/widget"}})

    assert :forbidden =
             normalize("deployment_status", %{
               "repository" => %{"id" => 7, "full_name" => "other/widget"}
             })

    assert :invalid =
             normalize("deployment_status", %{
               "repository" => @repo,
               "deployment" => %{"environment" => "blue", "sha" => "def456"},
               "deployment_status" => %{"state" => ""}
             })

    assert :invalid =
             normalize("workflow_run", %{
               "repository" => @repo,
               "workflow_run" => %{
                 "workflow_id" => 5,
                 "head_branch" => "main",
                 "head_sha" => "abc123"
               }
             })

    assert :invalid =
             normalize("workflow_run", %{
               "repository" => @repo,
               "action" => "completed",
               "workflow_run" => %{"head_branch" => "main", "head_sha" => "abc123"}
             })
  end

  test "a terminal delivery without a provider time is kept but never current" do
    for created <- [nil, "not-a-time"] do
      payload = %{
        "repository" => @repo,
        "deployment" => %{"environment" => "blue", "sha" => "def456"},
        "deployment_status" => %{"state" => "failure", "created_at" => created}
      }

      assert {:ok, event} = normalize("deployment_status", payload)
      assert event.time == @received

      assert %{"current" => "false", "source_time" => "received", "outcome" => "failure"} =
               event.unmapped["log_attributes"]
    end

    payload = %{
      "repository" => @repo,
      "action" => "completed",
      "workflow_run" => %{
        "workflow_id" => 5,
        "head_branch" => "main",
        "head_sha" => "abc123",
        "conclusion" => "success",
        "updated_at" => "2026-01-02T03:04:05Z"
      }
    }

    assert {:ok, event} = normalize("workflow_run", payload)
    assert event.time == ~U[2026-01-02 03:04:05Z]
    assert %{"current" => "true", "source_time" => "provider"} = event.unmapped["log_attributes"]
  end

  # The approved design maps deployment failure/error and completed workflow
  # failure/timed_out to failure; GitHub states outside each set stay neutral.
  test "terminal outcomes follow each event's approved state set" do
    deployment = fn state ->
      {:ok, event} =
        normalize("deployment_status", %{
          "repository" => @repo,
          "deployment" => %{"environment" => "blue", "sha" => "def456"},
          "deployment_status" => %{"state" => state, "created_at" => "2026-01-02T03:04:05Z"}
        })

      event.unmapped["log_attributes"]["outcome"]
    end

    workflow = fn conclusion ->
      {:ok, event} =
        normalize("workflow_run", %{
          "repository" => @repo,
          "action" => "completed",
          "workflow_run" => %{
            "workflow_id" => 5,
            "head_branch" => "main",
            "head_sha" => "abc123",
            "conclusion" => conclusion,
            "updated_at" => "2026-01-02T03:04:05Z"
          }
        })

      event.unmapped["log_attributes"]["outcome"]
    end

    deployments = ~w(success failure error timed_out inactive pending)

    assert Map.new(deployments, &{&1, deployment.(&1)}) == %{
             "success" => "success",
             "failure" => "failure",
             "error" => "failure",
             "timed_out" => "neutral",
             "inactive" => "neutral",
             "pending" => "neutral"
           }

    workflows = ~w(success failure timed_out error cancelled skipped)

    assert Map.new(workflows, &{&1, workflow.(&1)}) == %{
             "success" => "success",
             "failure" => "failure",
             "timed_out" => "failure",
             "error" => "neutral",
             "cancelled" => "neutral",
             "skipped" => "neutral"
           }
  end

  test "a pull request event takes the provider time the agent relay preserves" do
    payload = %{
      "repository" => @repo,
      "action" => "opened",
      "pull_request" => %{"updated_at" => "2026-01-02T03:04:05Z", "head" => %{"sha" => "abc123"}}
    }

    assert {:ok, event} = normalize("pull_request", payload)
    assert event.time == ~U[2026-01-02 03:04:05Z]
  end

  describe "management permissions are independent" do
    test "each endpoint action requires its own permission set" do
      record = %Endpoint{id: "00000000-0000-4000-8000-000000000023"}

      refute can?({Endpoint, :create}, ["settings.webhooks.view"])
      refute can?({Endpoint, :create}, [@manage])
      refute can?({Endpoint, :create}, [@keys])
      assert can?({Endpoint, :create}, [@manage, @keys])

      refute can?({Endpoint, :create_edge}, [@manage, @keys])
      assert can?({Endpoint, :create_edge}, [@manage, @keys, @plugins])

      refute can?({record, :update}, ["settings.webhooks.view"])
      assert can?({record, :update}, [@manage])
      assert can?({record, :destroy}, [@manage])

      refute can?({record, :rotate}, [@manage])
      refute can?({record, :rotate}, [@keys])
      assert can?({record, :rotate}, [@manage, @keys])
      refute can?({record, :finish_rotation}, [@manage])
      assert can?({record, :finish_rotation}, [@manage, @keys])
    end
  end
end
