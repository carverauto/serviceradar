defmodule ServiceRadar.Automation.Ansible.MaintenanceApproval do
  @moduledoc """
  Standing approval for the reviewed Linux package playbook. Catalog hints
  locate the AWX objects. Only the agent-observed contract identifies the
  release. Every launch still needs a fresh, short-lived preflight.
  """
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.AwxHostMembership
  alias ServiceRadar.Automation.Ansible.AwxLaunchContract
  alias ServiceRadar.Automation.Ansible.Controller
  alias ServiceRadar.Automation.Ansible.ControllerProvenance
  alias ServiceRadar.Automation.Ansible.ControllerSecuritySnapshot
  alias ServiceRadar.Automation.CallbackGrants.CanonicalJSON
  alias ServiceRadar.Identity.CurrentUserAuthority
  alias ServiceRadar.Inventory.Device

  require Ash.Query

  @actor SystemActor.system(:awx_binding_review)
  @permissions ~w(ansible.controllers.manage ansible.catalog.view ansible.runs.view devices.view)
  @prefix "linux-maintenance-v1:"
  @path "upgrade-linux-packages.yml"
  # Reviewed release carverauto/serviceradar-ansible#16. Add releases only
  # with the digest of the exact Git blob at the reviewed commit.
  @revision "c64f621d9d264a7feb93460c572809c3d76b7416"
  @content "b222af51000c732006d691472d53d92f8d695cf96547441ca112b311f876e1d9"
  @repo "https://github.com/carverauto/serviceradar-ansible.git"
  @image_digest "sha256:d6fca88c8c26e143b1fc71cc60db3b0ee06c43cc46fd395e902dcec3dbc5af9b"
  @image "quay.io/ansible/awx-ee@" <> @image_digest
  @denied {:error, :maintenance_review_required}

  # Compatibility representation for the non-null timestamp on approved
  # versions. This only applies to a newly approved immutable maintenance
  # policy. Each execution still uses the ordinary short-lived grants.
  def until_revoked, do: ~U[9999-12-31 23:59:59.000000Z]
  def enabled?, do: System.get_env("SERVICERADAR_ANSIBLE_MAINTENANCE") == "true"
  def permissions, do: @permissions
  def path, do: @path
  def content, do: @content

  @doc """
  True only for a validated launch contract of the reviewed release: the
  dispatcher markers are the whole survey, the template has no default
  variables and the single machine credential names a verified account.
  """
  def release?(snapshot) do
    match?(
      {:ok,
       %{
         "project" => %{
           "scm_type" => "git",
           "scm_clean" => true,
           "scm_url" => @repo,
           "scm_revision" => @revision,
           "scm_branch" => @revision
         },
         "template" => %{
           "playbook" => @path,
           "survey_enabled" => true,
           "allow_simultaneous" => false,
           "diff_mode" => false,
           "job_tags" => "",
           "skip_tags" => "",
           "scm_branch" => "",
           "job_slice_count" => "1",
           "extra_vars_empty" => true
         },
         "survey" => %{"spec" => [_, _]},
         "credentials" => [%{"type" => %{"kind" => "ssh"}, "username" => _}],
         "execution_environment" => %{
           "image_reference" => @image,
           "image_digest" => @image_digest
         }
       }},
      AwxLaunchContract.validate(snapshot)
    )
  end

  @doc "The verified SSH account of a reviewed release snapshot."
  def account(%{"credentials" => [%{"username" => username}]}), do: username
  def account(_), do: nil

  def scope(controller_id, inventory_id) do
    with {:ok, controller} when not is_nil(controller) <-
           Controller.get_by_id(controller_id, actor: @actor),
         {:ok, %{"insecure_skip_verify" => false} = boundary} <-
           ControllerSecuritySnapshot.capture(controller),
         {:ok, digest} <- ControllerSecuritySnapshot.digest(boundary),
         {:ok, rows} <-
           AwxHostMembership.list_current_for_inventory(controller_id, inventory_id,
             actor: @actor
           ),
         candidates = Enum.filter(rows, &eligible?/1),
         {:ok, hosts} <- active_hosts(candidates),
         true <- length(hosts) in 1..100,
         true <- Enum.uniq_by(hosts, & &1.canonical_device_uid) == hosts,
         {:ok, policy} <- fingerprint(digest, hosts) do
      {:ok, %{policy: policy, hosts: hosts, controller: controller.name}}
    else
      _ -> @denied
    end
  end

  defp eligible?(row) do
    row.current and row.enabled and row.link_disposition == :approved and
      is_binary(row.canonical_device_uid) and is_binary(row.ansible_host) and
      match?({:ok, _}, :inet.parse_strict_address(String.to_charlist(row.ansible_host)))
  end

  defp active_hosts([]), do: @denied

  defp active_hosts(rows) do
    uids = Enum.map(rows, & &1.canonical_device_uid)

    query =
      Device
      |> Ash.Query.for_read(:read, %{}, actor: @actor)
      |> Ash.Query.filter(uid in ^uids and is_nil(deleted_at) and is_nil(source_retired_at))
      |> Ash.Query.select([:uid])

    case Ash.read(query, actor: @actor, page: [limit: 101]) do
      {:ok, %{results: devices, more?: false}} ->
        active = MapSet.new(devices, & &1.uid)
        {:ok, Enum.filter(rows, &MapSet.member?(active, &1.canonical_device_uid))}

      _ ->
        @denied
    end
  end

  @doc false
  def fingerprint(boundary_digest, hosts) do
    identities = hosts |> Enum.map(&identity/1) |> Enum.sort_by(& &1.id)

    with {:ok, digest} <-
           CanonicalJSON.digest(%{"controller" => boundary_digest, "hosts" => identities}) do
      {:ok, @prefix <> digest}
    end
  end

  defp identity(row) do
    Map.take(row, [
      :id,
      :controller_id,
      :inventory_id,
      :awx_host_id,
      :canonical_device_uid,
      :host_name,
      :ansible_host,
      :source_fingerprint
    ])
  end

  def verify(binding, selected) when is_map(binding) do
    case Map.get(binding, :review_metadata) do
      %{"policy_version" => @prefix <> _ = policy} ->
        verify_scope(binding, selected, policy)

      %{policy_version: @prefix <> _ = policy} ->
        verify_scope(binding, selected, policy)

      _ ->
        if Map.get(binding, :approval_expires_at) == until_revoked(), do: @denied, else: :ok
    end
  end

  def verify(_, _), do: @denied

  @doc """
  Rereads the inventory's AWX groups before a standing approval is used to
  send a host limit. Any change from the reviewed group set fails closed.
  """
  def verify_groups(binding, controller, provenance_opts) when is_map(binding) do
    if maintenance?(binding) do
      with [inventory] <- binding.allowed_inventory_ids,
           {:ok, groups} <-
             ControllerProvenance.list_inventory_groups(controller, inventory, provenance_opts),
           reviewed when is_list(reviewed) <- binding.inventory_group_names,
           true <- Enum.sort(groups) == Enum.sort(reviewed) do
        :ok
      else
        _ -> @denied
      end
    else
      :ok
    end
  end

  def verify_groups(_, _, _), do: @denied

  defp maintenance?(binding) do
    case Map.get(binding, :review_metadata) do
      %{"policy_version" => @prefix <> _} -> true
      %{policy_version: @prefix <> _} -> true
      _ -> false
    end
  end

  defp verify_scope(binding, selected, policy) do
    with true <- enabled?(),
         [inventory] <- binding.allowed_inventory_ids,
         true <- release?(binding.reviewed_launch_snapshot),
         true <- binding.content_sha256 == @content,
         {:ok, _} <-
           CurrentUserAuthority.authorize(%{id: binding.reviewed_by_principal_id}, @permissions),
         {:ok, %{policy: ^policy, hosts: hosts}} <- scope(binding.controller_id, inventory),
         allowed = MapSet.new(hosts, &identity/1),
         true <- selected != [] and Enum.all?(selected, &MapSet.member?(allowed, identity(&1))) do
      :ok
    else
      _ -> @denied
    end
  end
end
