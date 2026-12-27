defmodule ServiceRadar.Automation.Ansible.SecureChildLauncher.AshAdapter do
  @moduledoc false
  @behaviour ServiceRadar.Automation.Ansible.SecureChildLauncher.Adapter

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.AwxTemplateBinding
  alias ServiceRadar.Automation.Ansible.Controller
  alias ServiceRadar.Automation.Ansible.HardenedRunLauncher
  alias ServiceRadar.Automation.Ansible.LaunchTargets
  alias ServiceRadar.Automation.Ansible.Playbook
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.User

  @actor SystemActor.system(:ansible_secure_child_launcher)

  @impl true
  def load_current_actor(actor_id) do
    actor_id
    |> User.get_by_id(actor: @actor)
    |> required(:actor_not_found)
  end

  @impl true
  def fresh_authorization(%User{} = actor) do
    case RBAC.effective_authority(actor, @actor) do
      {:ok, %{permissions: %MapSet{} = permissions, profile_versions: profile_versions}} ->
        {:ok, %{permissions: permissions, profile_versions: profile_versions}}

      {:error, reason} ->
        {:error, {:fresh_authorization_failed, reason}}
    end
  rescue
    error -> {:error, {:fresh_authorization_failed, error}}
  end

  def fresh_authorization(_actor), do: {:error, :fresh_authorization_required}

  @impl true
  def load_playbook(playbook_id) do
    playbook_id
    |> Playbook.get_by_id(actor: @actor)
    |> required(:playbook_not_found)
  end

  @impl true
  defdelegate load_memberships(membership_ids), to: LaunchTargets

  @impl true
  def load_binding(controller_id, job_template_id) do
    controller_id
    |> AwxTemplateBinding.get_current_for_template(job_template_id, actor: @actor)
    |> required(:binding_not_found)
  end

  @impl true
  def load_controller(controller_id) do
    controller_id
    |> Controller.get_by_id(actor: @actor)
    |> required(:controller_not_found)
  end

  @impl true
  def active_hold_device_uids(device_uids) do
    with {:ok, holds} <- LaunchTargets.active_holds(device_uids) do
      {:ok, holds |> Enum.map(& &1.canonical_device_uid) |> Enum.uniq() |> Enum.sort()}
    end
  end

  @impl true
  def launch(plan, controller), do: HardenedRunLauncher.launch(plan, controller)

  defp required({:ok, nil}, error), do: {:error, error}
  defp required({:ok, value}, _error), do: {:ok, value}
  defp required({:error, reason}, _error), do: {:error, reason}
end
