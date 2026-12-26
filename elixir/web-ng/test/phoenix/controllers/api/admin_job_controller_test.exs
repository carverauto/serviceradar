defmodule ServiceRadarWebNGWeb.Api.AdminJobControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.ApiToken

  @moduletag :web_ng_shared_fixture_db

  defmodule JobCatalogStub do
    @moduledoc false
    @sample_job %{
      id: "manual:sample_maintenance",
      name: "Sample maintenance",
      description: "Synthetic maintenance job",
      source: :manual,
      cron: "manual",
      queue: :maintenance,
      enabled: true,
      worker: ServiceRadar.ObjectStore.RetentionWorker,
      resource: nil,
      action: nil,
      last_run_at: nil,
      next_run_at: nil,
      args_filter: %{"manual" => true},
      integration_source_id: nil
    }

    def list_jobs(_filters), do: {[@sample_job], 1}
    def get_job("manual:sample_maintenance"), do: {:ok, @sample_job}
    def get_job(_), do: {:error, :not_found}
    def get_recent_runs(_job, _opts), do: []

    def get_aggregated_stats(_job, _opts),
      do: %{total: 0, completed: 0, failed: 0, retried: 0, success_rate: 0, avg_duration_ms: nil}

    def trigger_job(@sample_job) do
      if pid = Application.get_env(:serviceradar_web_ng, :admin_job_api_test_pid) do
        send(pid, {:job_triggered, @sample_job.id})
      end

      {:ok, %{id: 42, queue: "maintenance", state: "available"}}
    end
  end

  setup do
    prev = Application.get_env(:serviceradar_web_ng, :job_catalog_module)
    Application.put_env(:serviceradar_web_ng, :job_catalog_module, JobCatalogStub)
    Application.put_env(:serviceradar_web_ng, :admin_job_api_test_pid, self())

    on_exit(fn ->
      restore_env(:job_catalog_module, prev)
      Application.delete_env(:serviceradar_web_ng, :admin_job_api_test_pid)
    end)

    :ok
  end

  test "unauthenticated, static API keys, read-only keys on trigger, and operators without settings.jobs.manage are rejected" do
    prev_api_auth = Application.get_env(:serviceradar_web_ng, :api_auth)
    Application.put_env(:serviceradar_web_ng, :api_auth, api_keys: ["static-job-key"])
    on_exit(fn -> restore_env(:api_auth, prev_api_auth) end)

    encoded = Base.url_encode64("manual:sample_maintenance", padding: false)

    assert json_response(get(build_conn(), ~p"/api/admin/jobs"), 401)

    assert build_conn()
           |> put_req_header("x-api-key", "static-job-key")
           |> post(~p"/api/admin/jobs/#{encoded}/trigger", %{})
           |> json_response(401)

    admin = admin_user_fixture()
    {_rec, read_key} = api_key(admin, "read")

    assert build_conn()
           |> put_req_header("x-api-key", read_key)
           |> get(~p"/api/admin/jobs")
           |> json_response(200)

    assert build_conn()
           |> put_req_header("x-api-key", read_key)
           |> post(~p"/api/admin/jobs/#{encoded}/trigger", %{})
           |> json_response(403)
           |> Map.get("error") == "insufficient_scope"

    operator = operator_user_fixture()

    assert build_conn()
           |> log_in_api_user(operator)
           |> get(~p"/api/admin/jobs")
           |> json_response(403)
  end

  test "admin lists jobs, inspects a job by encoded id, and triggers a run" do
    admin = admin_user_fixture()
    conn = log_in_api_user(build_conn(), admin)

    list = conn |> get(~p"/api/admin/jobs") |> json_response(200)
    assert [%{"id" => "manual:sample_maintenance", "encoded_id" => encoded}] = list["data"]

    invalid_sort = conn |> get(~p"/api/admin/jobs?sort_by=not_a_column") |> json_response(400)
    assert invalid_sort["error"] == "invalid_request"

    detail = conn |> get(~p"/api/admin/jobs/#{encoded}") |> json_response(200)
    assert detail["data"]["id"] == "manual:sample_maintenance"
    assert is_list(detail["data"]["recent_runs"])

    triggered = conn |> post(~p"/api/admin/jobs/#{encoded}/trigger", %{}) |> json_response(202)
    assert triggered["data"]["oban_job_id"] == 42
    assert triggered["data"]["job_id"] == "manual:sample_maintenance"
    assert_received {:job_triggered, "manual:sample_maintenance"}
  end

  defp api_key(user, scope) do
    token =
      "sr_job_#{System.unique_integer([:positive])}_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    record =
      ApiToken
      |> Ash.Changeset.for_create(:create, %{name: "Job Key", user_id: user.id, scope: scope, token: token},
        actor: SystemActor.system(:admin_job_api_test)
      )
      |> Ash.create!(actor: SystemActor.system(:admin_job_api_test))

    {record, token}
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)
end
