defmodule ServiceRadar.Automation.Ansible.MaintenanceApprovalTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Automation.Ansible.AwxBindingReview
  alias ServiceRadar.Automation.Ansible.MaintenanceApproval

  test "only the reviewed immutable release and restricted dispatcher survey qualify" do
    commit = "c64f621d9d264a7feb93460c572809c3d76b7416"
    digest = "sha256:d6fca88c8c26e143b1fc71cc60db3b0ee06c43cc46fd395e902dcec3dbc5af9b"

    marker = fn key, size ->
      %{"variable" => key, "type" => "text", "required" => true, "min" => size, "max" => size}
    end

    fields = [
      marker.("serviceradar_dispatch_id", "36"),
      marker.("serviceradar_snapshot_digest", "64")
    ]

    snapshot = %{
      "template" => %{
        "playbook" => "upgrade-linux-packages.yml",
        "survey_enabled" => true,
        "allow_simultaneous" => false,
        "diff_mode" => false,
        "job_tags" => "",
        "skip_tags" => "",
        "scm_branch" => "",
        "job_slice_count" => "1"
      },
      "survey" => %{"spec" => fields},
      "project" => %{
        "scm_type" => "git",
        "scm_clean" => true,
        "scm_url" => "https://github.com/carverauto/serviceradar-ansible.git",
        "scm_revision" => commit,
        "scm_branch" => commit
      },
      "execution_environment" => %{
        "image_reference" => "quay.io/ansible/awx-ee@" <> digest,
        "image_digest" => digest
      },
      "credentials" => [%{"type" => %{"kind" => "ssh"}}]
    }

    assert MaintenanceApproval.release?(snapshot)

    for {path, value} <- [
          {~w(template playbook), "other.yml"},
          {~w(project scm_branch), "main"},
          {~w(execution_environment image_reference), "latest"},
          {~w(credentials), []},
          {~w(survey spec), fields ++ [%{}]}
        ] do
      refute MaintenanceApproval.release?(put_in(snapshot, path, value))
    end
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
  end
end
