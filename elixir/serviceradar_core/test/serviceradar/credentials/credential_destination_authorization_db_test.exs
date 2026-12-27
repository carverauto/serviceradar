defmodule ServiceRadar.Credentials.CredentialDestinationAuthorizationDbTest do
  @moduledoc """
  Changing where a stored credential is used requires the credential permission,
  whichever resource holds the reference.
  """

  use ServiceRadar.DataCase, async: false

  alias Ash.Error.Invalid
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.Controller
  alias ServiceRadar.Automation.Ansible.PlaybookRepository
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceSNMPCredential
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperMikrotikController
  alias ServiceRadar.NetworkDiscovery.MapperSeed
  alias ServiceRadar.NetworkDiscovery.MapperUnifiController
  alias ServiceRadar.Repo
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  @moduletag :integration

  @system SystemActor.system(:credential_destination_test)
  @admin %{id: "00000000-0000-4000-8000-000000000001", role: :admin}
  @operator %{id: "00000000-0000-4000-8000-000000000002", role: :operator}

  @ansible_permissions ["ansible.controllers.manage", "ansible.repositories.manage"]
  @ansible_manager %{
    id: "00000000-0000-4000-8000-000000000003",
    role: :operator,
    permissions: MapSet.new(@ansible_permissions)
  }
  @credential_manager %{
    id: "00000000-0000-4000-8000-000000000004",
    role: :operator,
    permissions: MapSet.new(["settings.credentials.manage" | @ansible_permissions])
  }

  @awx_references [
    :sync_credential_secret_id,
    :execution_credential_secret_id,
    :callback_credential_secret_id,
    :credential_secret_id
  ]

  setup do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  describe "mapper controllers" do
    test "an operator cannot move a controller that uses a stored credential" do
      secret = secret!("mikrotik", :username_password)

      for login <- [%{credential_secret_id: secret.id}, %{password: "example-password"}] do
        controller = controller!(MapperMikrotikController, login)

        for {field, value} <- [
              {:base_url, "https://198.51.100.9/rest"},
              {:insecure_skip_verify, true}
            ] do
          assert_refused(update(controller, %{field => value}, @operator), field)
          assert Map.fetch!(reload(controller), field) == Map.fetch!(controller, field)

          assert {:ok, moved} = update(controller, %{field => value}, @admin)
          assert Map.fetch!(moved, field) == value
        end
      end
    end

    test "an operator can still edit the other settings of that controller" do
      secret = secret!("unifi", :api_token)
      controller = controller!(MapperUnifiController, %{credential_secret_id: secret.id})

      unchanged = Map.take(controller, [:base_url, :insecure_skip_verify, :credential_secret_id])
      edit = Map.put(unchanged, :name, "Renamed")

      assert {:ok, %{name: "Renamed"}} = update(controller, edit, @operator)
      assert Map.take(reload(controller), Map.keys(unchanged)) == unchanged
    end

    test "an operator can move a controller by entering its new secret" do
      controller = controller!(MapperMikrotikController, %{password: "example-password"})
      moved = %{base_url: "https://198.51.100.9/rest", password: "example-new-password"}

      assert {:ok, _} = update(controller, moved, @operator)
      assert %{base_url: "https://198.51.100.9/rest"} = stored = reload(controller)
      assert stored.password == "example-new-password"
    end

    test "a new secret does not lift the rule while the stored credential stays bound" do
      secret = secret!("mikrotik", :username_password)
      controller = controller!(MapperMikrotikController, %{credential_secret_id: secret.id})
      moved = %{base_url: "https://198.51.100.9/rest", password: "example-new-password"}

      assert_refused(update(controller, moved, @operator), :base_url)
      assert reload(controller).base_url == controller.base_url
    end

    test "clearing the stored credential does not lift the rule while a secret is stored" do
      controller = controller!(MapperMikrotikController, %{password: "example-password"})
      bind!(controller, secret!("mikrotik", :username_password))
      bound = reload(controller)

      moved = %{credential_secret_id: nil, base_url: "https://198.51.100.9/rest"}
      assert_refused(update(bound, moved, @operator), :base_url)

      stored = [:base_url, :credential_secret_id, :password]
      assert Map.take(reload(bound), stored) == Map.take(bound, stored)
    end

    test "only an administrator can choose a stored credential" do
      for {resource, provider, kind} <- [
            {MapperUnifiController, "unifi", :api_token},
            {MapperMikrotikController, "mikrotik", :username_password}
          ] do
        secret = secret!(provider, kind)
        choice = %{credential_secret_id: secret.id}
        controller = controller!(resource, %{})

        assert_refused(update(controller, choice, @operator), :credential_secret_id)
        assert reload(controller).credential_secret_id == nil

        attrs = Map.merge(controller_attrs(resource), choice)
        assert_refused(create(resource, attrs, @operator), :credential_secret_id)

        assert {:ok, %{credential_secret_id: id}} = update(controller, choice, @admin)
        assert id == secret.id
      end
    end

    test "a controller refuses a credential made for something else, and keeps one it already has" do
      for {resource, provider} <- [
            {MapperUnifiController, "mikrotik"},
            {MapperMikrotikController, "unifi"}
          ] do
        other = secret!(provider, :opaque)
        controller = controller!(resource, %{})

        rejected = update(controller, %{credential_secret_id: other.id}, @admin)
        assert message(rejected, :credential_secret_id) =~ "Choose an available"

        bind!(controller, other)
        bound = reload(controller)

        assert {:ok, renamed} =
                 update(bound, %{name: "Renamed", credential_secret_id: other.id}, @admin)

        assert renamed.credential_secret_id == other.id
      end
    end
  end

  describe "discovery jobs" do
    test "only an administrator can choose the job's stored credential" do
      secret = secret!("snmp", :snmp)
      choice = %{snmp_credential_secret_id: secret.id}
      job = job!(%{})

      assert_refused(update(job, choice, @operator), :snmp_credential_secret_id)

      assert_refused(
        create(MapperJob, Map.put(choice, :name, unique_name()), @operator),
        :snmp_credential_secret_id
      )

      assert reload(job).snmp_credential_secret_id == nil
      assert {:ok, %{snmp_credential_secret_id: id}} = update(job, choice, @admin)
      assert id == secret.id
    end

    test "an operator cannot change what a job with a credential targets" do
      job = job!(%{discovery_mode: :api, snmp_credential_secret_id: secret!("snmp", :snmp).id})
      query = ~s(in:devices hostname:"unused-#{job.id}.example.com")

      for {field, value} <- [
            {:discovery_mode, :snmp},
            {:options, %{"seed_query" => query}}
          ] do
        assert_refused(update(job, %{field => value}, @operator), field)
        assert Map.fetch!(reload(job), field) == Map.fetch!(job, field)
      end

      assert_refused(add_seed(job, @operator), :seed)
      assert reload(job, [:seeds]).seeds == []

      assert {:ok, seed} = add_seed(job, @admin)
      assert_refused(update(seed, %{seed: "198.51.100.10"}, @operator), :seed)
      assert reload(seed).seed == seed.seed

      assert {:ok, moved} = update(job, %{discovery_mode: :snmp}, @admin)
      assert {:ok, moved} = update(moved, %{options: %{"seed_query" => query}}, @admin)
      assert moved.options["seed_query"] == query
    end

    test "an operator keeps every other edit, and full control of a job without a credential" do
      bound = job!(%{snmp_credential_secret_id: secret!("snmp", :snmp).id})

      edit = %{
        description: "Example",
        discovery_mode: bound.discovery_mode,
        options: Map.put(bound.options, "recursive", "false"),
        snmp_credential_secret_id: bound.snmp_credential_secret_id
      }

      assert {:ok, %{description: "Example"}} = update(bound, edit, @operator)

      unbound = job!(%{discovery_mode: :api})
      assert {:ok, _} = update(unbound, %{discovery_mode: :snmp}, @operator)
      assert {:ok, seed} = add_seed(unbound, @operator)
      assert {:ok, %{seed: "198.51.100.10"}} = update(seed, %{seed: "198.51.100.10"}, @operator)
    end
  end

  describe "device SNMP credentials" do
    test "only an administrator can choose a stored credential for a device" do
      device = device!()
      secret = secret!("snmp", :snmp)
      choice = %{device_id: device.uid, credential_secret_id: secret.id}

      for action <- [:create, :upsert] do
        result = Ash.create(DeviceSNMPCredential, choice, action: action, actor: @operator)
        assert_refused(result, :credential_secret_id)
      end

      inline = %{device_id: device.uid, community: "example-community"}

      assert {:ok, credential} =
               Ash.create(DeviceSNMPCredential, inline, action: :upsert, actor: @operator)

      assert_refused(
        update(credential, %{credential_secret_id: secret.id}, @operator),
        :credential_secret_id
      )

      assert reload(credential).credential_secret_id == nil

      assert {:ok, %{credential_secret_id: id}} =
               Ash.create(DeviceSNMPCredential, choice, action: :upsert, actor: @admin)

      assert id == secret.id
    end

    test "a device refuses a credential that is not an SNMP credential" do
      choice = %{device_id: device!().uid, credential_secret_id: secret!("awx", :api_token).id}

      for action <- [:create, :upsert] do
        result = Ash.create(DeviceSNMPCredential, choice, action: action, actor: @admin)
        assert message(result, :credential_secret_id) == "is not an SNMP credential"
      end
    end
  end

  describe "SNMP profiles and targets" do
    test "both refuse a credential of another kind, and keep one they already have" do
      other = secret!("awx", :api_token)
      choice = %{credential_secret_id: other.id}

      for resource <- [SNMPProfile, SNMPTarget] do
        attrs = snmp_attrs(resource)

        rejected = create(resource, Map.merge(attrs, choice), @admin)
        assert message(rejected, :credential_secret_id) == "is not an SNMP credential"

        assert {:ok, record} = create(resource, attrs, @admin)
        rejected = update(record, choice, @admin)
        assert message(rejected, :credential_secret_id) == "is not an SNMP credential"
        assert reload(record).credential_secret_id == nil

        bind!(record, other)
        name = unique_name()
        assert {:ok, %{name: ^name}} = update(reload(record), %{name: name}, @admin)
        assert reload(record).credential_secret_id == other.id
      end
    end
  end

  describe "Ansible controllers" do
    test "only a credential manager can create one, move it, or choose its tokens" do
      attrs = awx_attrs(@awx_references)
      assert_refused(create(Controller, attrs, @ansible_manager), :sync_credential_secret_id)

      tokens = Enum.map(@awx_references, &{&1, secret!("awx", :api_token).id})

      changes = [
        {:base_url, "https://awx2.example.com"},
        {:agent_id, "agent-b"},
        {:metadata, %{"insecure_skip_verify" => true}} | tokens
      ]

      # The second controller has no execution or callback token yet.
      for references <- [@awx_references, [:sync_credential_secret_id]] do
        assert {:ok, controller} =
                 create(Controller, awx_attrs(references), @credential_manager)

        controller = reload(controller)

        for {field, value} <- changes do
          assert_refused(update(controller, %{field => value}, @ansible_manager), field)
        end

        fields = Keyword.keys(changes)
        assert Map.take(reload(controller), fields) == Map.take(controller, fields)

        for {field, value} <- changes do
          assert {:ok, changed} = update(controller, %{field => value}, @credential_manager)
          assert Map.fetch!(changed, field) == value
        end
      end
    end

    test "clearing one token does not lift the rule while another stays bound" do
      controller = awx_controller!()
      moved = %{sync_credential_secret_id: nil, base_url: "https://awx2.example.com"}

      assert_refused(update(controller, moved, @ansible_manager), :base_url)
      assert reload(controller).base_url == controller.base_url
    end

    test "an optional token can be cleared without the credential permission" do
      {:ok, controller} = create(Controller, awx_attrs(@awx_references), @credential_manager)
      controller = reload(controller)

      for reference <- [:execution_credential_secret_id, :callback_credential_secret_id] do
        assert {:ok, _} = update(controller, %{reference => nil}, @ansible_manager)
        assert Map.fetch!(reload(controller), reference) == nil
      end
    end

    test "every other setting stays editable without the credential permission" do
      controller = awx_controller!()
      kept = Map.take(controller, [:base_url, :agent_id, :metadata | @awx_references])

      for edit <- [
            Map.put(kept, :description, "Example"),
            %{name: unique_name()},
            %{catalog_sync_interval_seconds: 900},
            %{metadata: %{"note" => "Example"}}
          ] do
        assert {:ok, edited} = update(controller, edit, @ansible_manager)
        assert Map.take(edited, Map.keys(edit)) == edit
      end
    end

    test "a token must be an AWX credential, and one already bound is kept" do
      controller = awx_controller!()

      for other <- [secret!("unifi", :api_token), secret!("awx", :username_password)],
          reference <- @awx_references do
        choice = %{reference => other.id}

        assert_refused(update(controller, choice, @ansible_manager), reference)

        rejected = update(controller, choice, @credential_manager)
        assert message(rejected, reference) == "is not an AWX credential"

        attrs = Map.merge(awx_attrs([:sync_credential_secret_id]), choice)
        rejected = create(Controller, attrs, @credential_manager)
        assert message(rejected, reference) == "is not an AWX credential"
      end

      other = secret!("unifi", :api_token)
      bind!(controller, other)
      edit = %{name: unique_name(), credential_secret_id: other.id}
      assert {:ok, _} = update(reload(controller), edit, @ansible_manager)
    end

    test "an update that writes one sync token column gives both the same token" do
      for {column, resubmitted} <- [
            {:sync_credential_secret_id, []},
            {:credential_secret_id, []},
            {:credential_secret_id, [:sync_credential_secret_id]}
          ] do
        controller = awx_controller!()
        token = secret!("awx", :api_token).id
        attrs = controller |> Map.take(resubmitted) |> Map.put(column, token)

        assert {:ok, _} = update_through_changeset(controller, attrs, @credential_manager)

        assert sync_columns(controller) == {token, token}
      end
    end

    test "resubmitting the stored sync token brings a differing deprecated copy in line" do
      sync = secret!("awx", :api_token).id
      deprecated = secret!("awx", :api_token).id

      for actor <- [@credential_manager, @ansible_manager] do
        controller = store_sync_columns!(awx_controller!(), sync, deprecated)
        edit = %{name: unique_name(), sync_credential_secret_id: sync}

        assert {:ok, _} = update_through_changeset(controller, edit, actor)
        assert sync_columns(controller) == {sync, sync}
      end

      controller = store_sync_columns!(awx_controller!(), sync, deprecated)
      renamed = %{name: unique_name()}
      assert {:ok, _} = update_through_changeset(controller, renamed, @ansible_manager)
      assert sync_columns(controller) == {sync, deprecated}

      chosen = secret!("awx", :api_token).id
      edit = %{sync_credential_secret_id: sync, credential_secret_id: chosen}
      assert {:ok, _} = update_through_changeset(controller, edit, @credential_manager)
      assert sync_columns(controller) == {chosen, chosen}
    end

    test "clearing the sync token needs the permission when that puts another token into use" do
      token = secret!("awx", :api_token).id
      other = secret!("awx", :api_token).id
      cleared = %{sync_credential_secret_id: nil}

      differing = store_sync_columns!(awx_controller!(), token, other)
      assert_refused(update(differing, cleared, @ansible_manager), :sync_credential_secret_id)
      assert sync_columns(differing) == {token, other}

      assert {:ok, _} = update(differing, cleared, @credential_manager)
      assert sync_columns(differing) == {nil, other}

      equal = store_sync_columns!(awx_controller!(), token, token)
      assert {:ok, _} = update(equal, cleared, @ansible_manager)
      assert sync_columns(equal) == {nil, token}
    end

    test "the token in use for sync is not checked again when a save fills the other column" do
      in_use = secret!("unifi", :api_token).id
      token = secret!("awx", :api_token).id
      other = secret!("unifi", :api_token).id

      for {sync, deprecated, filled} <- [
            {nil, in_use, :sync_credential_secret_id},
            {in_use, token, :credential_secret_id}
          ] do
        controller = store_sync_columns!(awx_controller!(), sync, deprecated)
        name = unique_name()
        edit = %{name: name, sync_credential_secret_id: in_use, credential_secret_id: in_use}

        for column <- [:sync_credential_secret_id, :credential_secret_id] do
          rejected = update(controller, %{edit | column => other}, @credential_manager)
          assert message(rejected, column) == "is not an AWX credential"
        end

        # Using it for another purpose is a new choice.
        for column <- [:execution_credential_secret_id, :callback_credential_secret_id] do
          rejected = update(controller, %{column => in_use}, @credential_manager)
          assert message(rejected, column) == "is not an AWX credential"
        end

        assert_refused(update(controller, edit, @ansible_manager), filled)
        assert sync_columns(controller) == {sync, deprecated}

        assert {:ok, %{name: ^name}} = update(controller, edit, @credential_manager)
        assert sync_columns(controller) == {in_use, in_use}
      end
    end
  end

  describe "Ansible playbook repositories" do
    test "only a credential manager can choose the token or move a repository that has one" do
      choice = %{credential_secret_id: secret!("git", :api_token).id}
      moved = %{git_url: "https://git.example.com/#{Ash.UUID.generate()}.git"}
      attrs = repository_attrs()

      assert_refused(
        create(PlaybookRepository, Map.merge(attrs, choice), @ansible_manager),
        :credential_secret_id
      )

      assert {:ok, repository} = create(PlaybookRepository, attrs, @ansible_manager)
      assert_refused(update(repository, choice, @ansible_manager), :credential_secret_id)

      assert {:ok, bound} = update(repository, choice, @credential_manager)
      assert_refused(update(bound, moved, @ansible_manager), :git_url)
      assert reload(bound).git_url == attrs.git_url

      edit = Map.merge(choice, %{git_url: attrs.git_url, git_ref: "release"})
      assert {:ok, %{git_ref: "release"}} = update(bound, edit, @ansible_manager)
      assert {:ok, _} = update(bound, moved, @credential_manager)
    end
  end

  defp assert_refused(result, field), do: assert(message(result, field) =~ "needs permission")

  defp message(result, field) do
    assert {:error, %Invalid{errors: errors}} = result
    assert %{message: message} = Enum.find(errors, &match?(%{field: ^field}, &1))
    message
  end

  defp create(resource, attrs, actor),
    do: Ash.create(resource, attrs, action: :create, actor: actor)

  defp update(record, attrs, actor), do: Ash.update(record, attrs, action: :update, actor: actor)

  # The call the provisioning API makes.
  defp update_through_changeset(record, attrs, actor) do
    record
    |> Ash.Changeset.for_update(:update, attrs, actor: actor)
    |> Ash.update(actor: actor)
  end

  defp reload(%resource{id: id}, load \\ []),
    do: Ash.get!(resource, id, actor: @system, load: load)

  defp add_seed(job, actor),
    do: create(MapperSeed, %{mapper_job_id: job.id, seed: "192.0.2.10"}, actor)

  defp job!(attrs) do
    {:ok, job} = create(MapperJob, Map.put(attrs, :name, unique_name()), @system)
    job
  end

  defp controller!(resource, attrs) do
    {:ok, controller} = create(resource, Map.merge(controller_attrs(resource), attrs), @system)
    reload(controller)
  end

  defp controller_attrs(MapperUnifiController),
    do: %{mapper_job_id: job!(%{}).id, base_url: "https://192.0.2.20"}

  defp controller_attrs(MapperMikrotikController),
    do: %{mapper_job_id: job!(%{}).id, base_url: "https://192.0.2.20", username: "example"}

  defp snmp_attrs(SNMPProfile), do: %{name: unique_name(), enabled: false}

  defp snmp_attrs(SNMPTarget) do
    {:ok, profile} = create(SNMPProfile, snmp_attrs(SNMPProfile), @system)
    %{snmp_profile_id: profile.id, name: unique_name(), host: "192.0.2.30"}
  end

  defp awx_controller! do
    {:ok, controller} = create(Controller, awx_attrs([:sync_credential_secret_id]), @system)
    reload(controller)
  end

  # A controller whose two sync token columns were stored by an older release.
  defp store_sync_columns!(controller, sync_id, deprecated_id) do
    Repo.query!(
      """
      UPDATE platform.ansible_controllers
      SET sync_credential_secret_id = $1, credential_secret_id = $2
      WHERE id = $3
      """,
      [
        sync_id && Ecto.UUID.dump!(sync_id),
        Ecto.UUID.dump!(deprecated_id),
        Ecto.UUID.dump!(controller.id)
      ]
    )

    reload(controller)
  end

  defp sync_columns(controller) do
    stored = reload(controller)
    {stored.sync_credential_secret_id, stored.credential_secret_id}
  end

  # Disabled, so saving it starts no jobs.
  defp awx_attrs(references) do
    Enum.into(references, awx_settings(), &{&1, secret!("awx", :api_token).id})
  end

  defp awx_settings do
    %{
      name: unique_name(),
      base_url: "https://awx.example.com",
      agent_id: "agent-a",
      enabled: false,
      metadata: %{"insecure_skip_verify" => false}
    }
  end

  defp repository_attrs do
    %{name: unique_name(), git_url: "https://git.example.com/#{Ash.UUID.generate()}.git"}
  end

  # A binding from before the reference was checked.
  defp bind!(%resource{id: id}, secret) do
    table = AshPostgres.DataLayer.Info.table(resource)

    Repo.query!("UPDATE platform.#{table} SET credential_secret_id = $1 WHERE id = $2", [
      Ecto.UUID.dump!(secret.id),
      Ecto.UUID.dump!(id)
    ])
  end

  defp device! do
    now = DateTime.utc_now()

    attrs = %{
      uid: "sr:" <> Ash.UUID.generate(),
      type_id: 10,
      created_time: now,
      modified_time: now
    }

    {:ok, device} = create(Device, attrs, @system)
    device
  end

  defp secret!(provider, kind) do
    attrs = %{
      name: unique_name(),
      provider: provider,
      credential_kind: kind,
      secret_payload: "example-payload"
    }

    {:ok, secret} = create(NetworkCredentialSecret, attrs, @system)
    secret
  end

  defp unique_name, do: "Example #{Ash.UUID.generate()}"
end
