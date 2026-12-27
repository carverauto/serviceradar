defmodule ServiceRadar.Automation.Ansible.SecureLaunchResolver.AshAdapter do
  @moduledoc false
  @behaviour ServiceRadar.Automation.Ansible.SecureLaunchResolver.Adapter

  alias ServiceRadar.Automation.Ansible.AwxHostMembership
  alias ServiceRadar.Automation.Ansible.AwxTemplateBinding
  alias ServiceRadar.Automation.Ansible.LaunchTargets
  alias ServiceRadar.Automation.Ansible.Playbook

  @impl true
  def load_playbook(playbook_id, actor) do
    playbook_id
    |> Playbook.get_launch_candidate_by_id(actor: actor)
    |> required(:playbook_not_found)
  end

  @impl true
  def list_current_memberships(device_uids, actor) do
    with {:ok, memberships} <-
           AwxHostMembership.list_current_for_devices(device_uids, actor: actor),
         :ok <- LaunchTargets.ensure_live(Enum.map(memberships, & &1.canonical_device_uid)) do
      {:ok, memberships}
    end
  end

  @impl true
  def load_current_approved_binding(controller_id, job_template_id, actor) do
    controller_id
    |> AwxTemplateBinding.get_current_approved_for_template(job_template_id, actor: actor)
    |> required(:binding_not_approved)
  end

  defp required({:ok, nil}, error), do: {:error, error}
  defp required({:ok, value}, _error), do: {:ok, value}
  defp required({:error, reason}, _error), do: {:error, reason}
end
