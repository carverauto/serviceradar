defmodule ServiceRadar.Automation.Ansible.MaintenanceApprovalTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Automation.Ansible.AwxBindingReview
  alias ServiceRadar.Automation.Ansible.AwxLaunchContract
  alias ServiceRadar.Automation.Ansible.AwxLaunchPreflightFixtures, as: Fixtures
  alias ServiceRadar.Automation.Ansible.MaintenanceApproval
  alias ServiceRadar.Automation.CallbackGrants.CanonicalJSON

  # The constants below are the independently reviewed release (pinned commit
  # and execution image digest), not values read from MaintenanceApproval.
  @commit "c64f621d9d264a7feb93460c572809c3d76b7416"
  @image_digest "sha256:d6fca88c8c26e143b1fc71cc60db3b0ee06c43cc46fd395e902dcec3dbc5af9b"

  defp release_snapshot do
    base = Fixtures.reviewed_snapshot()
    survey = %{"spec" => Enum.reject(base["survey"]["spec"], &(&1["variable"] == "version"))}
    {:ok, survey_digest} = CanonicalJSON.digest(survey)
    [machine | _] = base["credentials"]

    base
    |> Map.merge(%{
      "survey" => survey,
      "survey_digest" => survey_digest,
      "credentials" => [Map.put(machine, "username", "maint-user")]
    })
    |> Map.update!("template", fn template ->
      Map.merge(template, %{
        "playbook" => "upgrade-linux-packages.yml",
        "scm_branch" => "",
        "credential_ids" => [machine["id"]],
        "extra_vars_empty" => true
      })
    end)
    |> Map.update!("project", fn project ->
      Map.merge(project, %{
        "scm_url" => "https://github.com/carverauto/serviceradar-ansible.git",
        "scm_revision" => @commit,
        "scm_branch" => @commit
      })
    end)
    |> Map.update!("execution_environment", fn environment ->
      Map.merge(environment, %{
        "image_reference" => "quay.io/ansible/awx-ee@" <> @image_digest,
        "image_digest" => @image_digest
      })
    end)
  end

  test "only the reviewed release with no extra inputs and a verified account qualifies" do
    snapshot = release_snapshot()
    assert {:ok, _} = AwxLaunchContract.validate(snapshot)
    assert MaintenanceApproval.release?(snapshot)
    assert MaintenanceApproval.account(snapshot) == "maint-user"

    {_, without_account} = pop_in(snapshot, ["credentials", Access.at(0), "username"])
    {_, older_agent} = pop_in(snapshot, ["template", "extra_vars_empty"])

    for changed <- [
          put_in(snapshot, ~w(template extra_vars_empty), false),
          older_agent,
          without_account,
          put_in(snapshot, ~w(template playbook), "other.yml"),
          put_in(snapshot, ~w(project scm_branch), "main"),
          put_in(
            snapshot,
            ~w(execution_environment image_reference),
            "quay.io/ansible/awx-ee:latest"
          ),
          Fixtures.reviewed_snapshot()
        ] do
      refute MaintenanceApproval.release?(changed)
    end

    extra_input = Fixtures.reviewed_snapshot()["survey"]

    refute MaintenanceApproval.release?(%{
             snapshot
             | "survey" => extra_input,
               "survey_digest" => Fixtures.reviewed_snapshot()["survey_digest"]
           })
  end

  test "the launch contract accepts maintenance evidence only in its reviewed shape" do
    snapshot = release_snapshot()

    for changed <- [
          put_in(snapshot, ~w(template extra_vars_empty), "true"),
          put_in(snapshot, ~w(template extra_vars), "{}"),
          put_in(snapshot, ["credentials", Access.at(0), "username"], ""),
          put_in(snapshot, ["credentials", Access.at(0), "inputs"], %{})
        ] do
      assert {:error, _} = AwxLaunchContract.validate(changed)
    end

    assert {:ok, _} = AwxLaunchContract.validate(Fixtures.reviewed_snapshot())
  end

  test "approval covers exact identities independent of order" do
    one = %{id: "a", ansible_host: "192.0.2.1", canonical_device_uid: "one"}
    two = %{id: "b", ansible_host: "192.0.2.2", canonical_device_uid: "two"}
    fingerprint = MaintenanceApproval.fingerprint("controller", [one, two])
    assert {:ok, "linux-maintenance-v1:" <> _} = fingerprint
    assert fingerprint == MaintenanceApproval.fingerprint("controller", [two, one])
    refute fingerprint == MaintenanceApproval.fingerprint("other", [one, two])

    for changed <- [
          [one],
          [one, %{two | ansible_host: "192.0.2.3"}],
          [one, %{two | canonical_device_uid: "new"}]
        ] do
      refute fingerprint == MaintenanceApproval.fingerprint("controller", changed)
    end
  end

  test "legacy approvals stay bounded and missing policy fails closed" do
    assert :ok = MaintenanceApproval.verify(%{approval_expires_at: DateTime.utc_now()}, [])

    assert {:error, _} =
             MaintenanceApproval.verify(
               %{approval_expires_at: MaintenanceApproval.until_revoked()},
               []
             )

    assert {:error, _} = AwxBindingReview.prepare_maintenance(nil, [])
    assert {:error, _} = AwxBindingReview.prepare_maintenance(nil, ["unknown"])
    assert {:error, _} = AwxBindingReview.approve_maintenance(%{}, ["unknown"], nil)
  end

  test "a standing approval rereads AWX groups while time-limited approvals do not" do
    assert :ok = MaintenanceApproval.verify_groups(Fixtures.reviewed_binding(), nil, [])
    assert {:error, _} = MaintenanceApproval.verify_groups(nil, nil, [])
  end
end
