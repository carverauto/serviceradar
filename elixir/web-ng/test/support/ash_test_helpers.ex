defmodule ServiceRadarWebNG.AshTestHelpers do
  @moduledoc """
  Comprehensive test helpers for Ash resources.

  Provides fixtures, actors, and policy testing utilities for all
  ServiceRadar Ash domains: Identity, Inventory, Infrastructure,
  Monitoring, Observability, and Edge.

  ## Usage

      use ServiceRadarWebNG.AshTestHelpers

      test "creates a device" do
        device = device_fixture()
        assert device.id
      end

  ## Actors

  The module provides several actor types for testing authorization:

  - `system_actor/0` - Bypasses all authorization (system)
  - `admin_actor/0` - Admin role
  - `operator_actor/0` - Operator role
  - `viewer_actor/0` - Viewer role (read-only)
  """

  import Ash.Expr
  import ExUnit.Assertions, only: [assert: 1, flunk: 1]

  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Edge.OnboardingPackage
  alias ServiceRadar.Edge.RemoteAccessSession
  alias ServiceRadar.Identity.ApiToken
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Infrastructure.Checker
  alias ServiceRadar.Infrastructure.Gateway
  alias ServiceRadar.Infrastructure.Partition
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Monitoring.PollingSchedule
  alias ServiceRadar.Monitoring.ServiceCheck
  alias ServiceRadar.Observability.EventRule
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadarWebNG.DataCase

  require Ash.Query

  @doc """
  Import all Ash test helpers into the using module.
  """
  defmacro __using__(_opts) do
    quote do
      import ServiceRadarWebNG.AshTestHelpers
    end
  end

  # ============================================================================
  # System Actor
  # ============================================================================

  @doc """
  Returns a system actor that bypasses all authorization.
  Used for creating test fixtures without policy restrictions.

  In single-deployment mode, schema isolation is handled by
  PostgreSQL search_path (set via CNPG credentials), not by actor.
  """
  def system_actor do
    %{
      id: "00000000-0000-0000-0000-000000000000",
      email: "system@serviceradar.test",
      role: :system
    }
  end

  # ============================================================================
  # Role-Based Actors
  # ============================================================================

  @doc """
  Creates an admin actor.
  """
  def admin_actor do
    %{
      id: Ecto.UUID.generate(),
      email: "admin-#{System.unique_integer([:positive])}@test.local",
      role: :admin
    }
  end

  @doc """
  Creates an operator actor.
  """
  def operator_actor do
    %{
      id: Ecto.UUID.generate(),
      email: "operator-#{System.unique_integer([:positive])}@test.local",
      role: :operator
    }
  end

  @doc """
  Creates a viewer actor.
  """
  def viewer_actor do
    %{
      id: Ecto.UUID.generate(),
      email: "viewer-#{System.unique_integer([:positive])}@test.local",
      role: :viewer
    }
  end

  @doc """
  Creates an actor map from a User struct.
  """
  def actor_for_user(%User{} = user) do
    %{
      id: user.id,
      email: user.email,
      role: user.role || :viewer
    }
  end

  # ============================================================================
  # Identity Domain Fixtures
  # ============================================================================

  @doc """
  Creates a user fixture.
  """
  def user_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    defaults = %{
      email: "user-#{unique}@example.com",
      display_name: "Test User #{unique}",
      password: "test_password_123!",
      password_confirmation: "test_password_123!"
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    User
    |> Ash.Changeset.for_create(:register_with_password, attrs, actor: system_actor())
    |> Ash.create!()
    |> DataCase.delete_on_exit_if_unboxed()
  end

  @doc """
  Creates a user with admin role.
  """
  def admin_user_fixture(attrs \\ %{}) do
    user = user_fixture(attrs)

    user
    |> Ash.Changeset.for_update(:update_role, %{role: :admin}, actor: system_actor())
    |> Ash.update!()
  end

  def ensure_admin_user do
    admin =
      User
      |> Ash.Query.filter(expr(role == :admin))
      |> Ash.read_one(actor: system_actor())

    case admin do
      {:ok, %User{}} -> :ok
      {:ok, nil} -> _admin = admin_user_fixture()
      {:error, _} -> _admin = admin_user_fixture()
    end

    :ok
  end

  @doc """
  Creates a user with operator role.
  """
  def operator_user_fixture(attrs \\ %{}) do
    # Some flows bootstrap the first user as admin; ensure there's at least one
    # admin before demoting a user to operator to avoid "last active admin" errors.
    :ok = ensure_admin_user()

    user = user_fixture(attrs)

    user
    |> Ash.Changeset.for_update(:update_role, %{role: :operator}, actor: system_actor())
    |> Ash.update!()
  end

  @doc """
  Creates a user with viewer role.
  """
  def viewer_user_fixture(attrs \\ %{}) do
    :ok = ensure_admin_user()

    user = user_fixture(attrs)

    user
    |> Ash.Changeset.for_update(:update_role, %{role: :viewer}, actor: system_actor())
    |> Ash.update!()
  end

  @doc """
  Creates an API token for the given user.
  """
  def api_token_fixture(user, attrs \\ %{}) do
    {api_token, _raw_token} = api_token_with_raw_fixture(user, attrs)
    api_token
  end

  @doc """
  Creates an API token and returns both its resource and one-time raw token.
  """
  def api_token_with_raw_fixture(user, attrs \\ %{}) do
    unique = System.unique_integer([:positive])
    raw_token = "srk_" <> Base.encode64(:crypto.strong_rand_bytes(32))

    defaults = %{
      name: "Test Token #{unique}",
      scope: "admin",
      user_id: user.id,
      token: raw_token
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    api_token =
      ApiToken
      |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
      |> Ash.create!()

    {api_token, raw_token}
  end

  # ============================================================================
  # Edge Domain Fixtures
  # ============================================================================

  @doc """
  Creates a remote-access session of the given protocol, requested by the given user.
  """
  def remote_access_session_fixture(user, protocol, attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    defaults = %{
      attach_ticket_hash: :sha256 |> :crypto.hash("ticket-#{unique}") |> Base.encode16(case: :lower),
      attach_expires_at: DateTime.shift(DateTime.utc_now(), minute: 5),
      device_uid: "remote-access-device-#{unique}",
      target_kind: :inventory_device,
      target_host: "remote-access.example.com",
      target_port: if(protocol == :rdp, do: 3389, else: 22),
      protocol: protocol,
      adapter: protocol,
      agent_id: "agent-remote-access",
      gateway_id: "gateway-remote-access",
      credential_custody_mode: :user_present,
      requested_by: user.id
    }

    defaults
    |> Map.merge(Map.new(attrs))
    |> RemoteAccessSession.create_session!(actor: system_actor())
  end

  @doc """
  Gives the user a stored role profile with exactly the given permissions.
  """
  def put_test_permissions(user, permissions) do
    actor = system_actor()

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Remote access permissions #{System.unique_integer([:positive])}",
          description: "Protocol-specific permission fixture",
          permissions: permissions
        },
        actor: actor,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, updated} = User.update_role_profile(user, %{role_profile_id: profile.id}, actor: actor)

    # Requests resolve persisted authority; a cache entry alone can be replaced
    # by the authenticated scope's fresh permission lookup.
    RBAC.invalidate_user_cache(updated.id)
    updated
  end

  # ============================================================================
  # Inventory Domain Fixtures
  # ============================================================================

  @doc """
  Creates a device fixture.
  """
  def device_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    defaults = %{
      uid: "device-#{unique}",
      hostname: "host-#{unique}.local",
      type_id: 0,
      is_available: true,
      first_seen_time: DateTime.utc_now(),
      last_seen_time: DateTime.utc_now()
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    Device
    |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
    |> Ash.create!()
  end

  # ============================================================================
  # Infrastructure Domain Fixtures
  # ============================================================================

  @doc """
  Creates a partition fixture.
  """
  def partition_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    defaults = %{
      name: "Partition #{unique}",
      slug: "partition-#{unique}",
      description: "Test partition #{unique}",
      cidr_ranges: ["10.#{rem(unique, 256)}.0.0/16"]
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    Partition
    |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
    |> Ash.create!()
  end

  @doc """
  Creates a gateway fixture.
  """
  def gateway_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    defaults = %{
      id: "gateway-#{unique}",
      component_id: "component-#{unique}",
      registration_source: "manual"
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    Gateway
    |> Ash.Changeset.for_create(:register, attrs, actor: system_actor())
    |> Ash.create!()
  end

  @doc """
  Creates an agent belonging to the given gateway.
  """
  def agent_fixture(gateway, attrs \\ %{})

  def agent_fixture(%Gateway{} = gateway, attrs) do
    unique = System.unique_integer([:positive])

    defaults = %{
      uid: "agent-#{unique}",
      name: "Test Agent #{unique}",
      type_id: 0,
      gateway_id: gateway.id
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    Agent
    |> Ash.Changeset.for_create(:register, attrs, actor: system_actor())
    |> Ash.create!()
  end

  @doc """
  Creates a checker belonging to the given agent.
  """
  def checker_fixture(agent, attrs \\ %{})

  def checker_fixture(%Agent{} = agent, attrs) do
    unique = System.unique_integer([:positive])

    defaults = %{
      name: "Checker #{unique}",
      type: "grpc",
      config: %{},
      agent_uid: agent.uid
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    Checker
    |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
    |> Ash.create!()
  end

  # ============================================================================
  # Monitoring Domain Fixtures
  # ============================================================================

  @doc """
  Creates a service check fixture.
  """
  def service_check_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    defaults = %{
      name: "Service Check #{unique}",
      check_type: :http,
      target: "https://example.com/health",
      interval_seconds: 60
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    ServiceCheck
    |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
    |> Ash.create!()
  end

  @doc """
  Creates an alert fixture.
  """
  def alert_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    defaults = %{
      title: "Test Alert #{unique}",
      severity: :warning,
      source_type: :device,
      description: "This is a test alert #{unique}"
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    Alert
    |> Ash.Changeset.for_create(:trigger, attrs, actor: system_actor())
    |> Ash.create!()
  end

  @doc """
  Creates a polling schedule fixture.
  """
  def polling_schedule_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    defaults = %{
      name: "Polling Schedule #{unique}",
      schedule_type: :interval,
      interval_seconds: 60
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    PollingSchedule
    |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
    |> Ash.create!()
  end

  # ============================================================================
  # Observability Domain Fixtures
  # ============================================================================

  @doc """
  Creates a stateful alert rule fixture.
  """
  def stateful_alert_rule_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    defaults = %{
      name: "Stateful Alert Rule #{unique}",
      signal: :log,
      match: %{},
      group_by: ["serviceradar.sync.integration_source_id"]
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    StatefulAlertRule
    |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
    |> Ash.create!()
  end

  @doc """
  Creates an event rule fixture.
  """
  def event_rule_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    defaults = %{
      name: "Event Rule #{unique}",
      source_type: :log,
      match: %{},
      event: %{}
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    EventRule
    |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
    |> Ash.create!()
  end

  # ============================================================================
  # Edge Domain Fixtures
  # ============================================================================

  @doc """
  Creates an onboarding package fixture.
  """
  def onboarding_package_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    defaults = %{
      label: "Onboarding Package #{unique}",
      component_id: "component-#{unique}",
      component_type: :gateway,
      gateway_id: "gateway-#{unique}",
      site: "site-#{unique}",
      security_mode: :mtls
    }

    attrs = Map.merge(defaults, Map.new(attrs))

    OnboardingPackage
    |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
    |> Ash.create!()
  end

  # ============================================================================
  # Test Scenarios
  # ============================================================================

  @doc """
  Creates a complete test scenario with users and resources.

  Returns a map with all the created resources:

      %{
        admin: ...,
        operator: ...,
        viewer: ...,
        device: ...,
        gateway: ...,
        agent: ...
      }
  """
  def test_scenario do
    gateway = gateway_fixture()

    %{
      admin: admin_user_fixture(),
      operator: operator_user_fixture(),
      viewer: user_fixture(),
      device: device_fixture(),
      gateway: gateway,
      agent: agent_fixture(gateway)
    }
  end

  @doc """
  Creates a full infrastructure hierarchy for testing.

  Returns:
      %{
        partition: ...,
        gateway: ...,
        agents: [...],
        checkers: [...],
        devices: [...]
      }
  """
  def infrastructure_scenario(opts \\ []) do
    agent_count = Keyword.get(opts, :agents, 2)
    device_count = Keyword.get(opts, :devices, 3)

    partition = partition_fixture()
    gateway = gateway_fixture(%{partition_id: partition.id})

    agents =
      for _ <- 1..agent_count do
        agent_fixture(gateway)
      end

    checkers =
      Enum.flat_map(agents, fn agent ->
        [
          checker_fixture(agent, %{type: "grpc"}),
          checker_fixture(agent, %{type: "snmp"})
        ]
      end)

    devices =
      for _ <- 1..device_count do
        device_fixture()
      end

    %{
      partition: partition,
      gateway: gateway,
      agents: agents,
      checkers: checkers,
      devices: devices
    }
  end

  @doc """
  Registers a live authenticated control session for the agent and waits for
  the partition evidence to converge.

  Plugin assignment creation binds the partition from the live session, so
  fixtures for assignments need this first. The registration is removed on
  test exit; control sessions are VM-global, not sandbox-rolled-back.
  """
  def register_control_session!(agent_uid, partition_id) do
    # Horde does not run in test boots by default (web-ng config sets
    # join_process_registry: false); files that need control sessions start
    # the registry themselves. Started once per VM and deliberately unlinked:
    # a test-supervised registry would die with the first test that started
    # it, before later tests' on_exit unregister callbacks run.
    ensure_process_registry!()

    assert {:ok, _pid} =
             ProcessRegistry.register(
               {:agent_control, partition_id, agent_uid, node()},
               %{agent_id: agent_uid, partition_id: partition_id, gateway_node: node()}
             )

    ExUnit.Callbacks.on_exit(fn ->
      try do
        ProcessRegistry.unregister({:agent_control, partition_id, agent_uid, node()})
      catch
        :exit, _ -> :ok
      end
    end)

    assert_control_partition(agent_uid, partition_id, 40)
  end

  def ensure_process_registry! do
    if is_nil(Process.whereis(ProcessRegistry.registry_name())) do
      Application.put_env(:serviceradar_core, :join_process_registry, true)
      {:ok, _apps} = Application.ensure_all_started(:horde)

      Enum.each(ProcessRegistry.child_specs(), fn
        {mod, arg} ->
          case apply(mod, :start_link, [arg]) do
            {:ok, pid} ->
              Process.unlink(pid)
              :ok

            {:error, {:already_started, _pid}} ->
              :ok
          end

        mod when is_atom(mod) ->
          case apply(mod, :start_link, [[]]) do
            {:ok, pid} ->
              Process.unlink(pid)
              :ok

            {:error, {:already_started, _pid}} ->
              :ok
          end
      end)
    end
  end

  defp assert_control_partition(_agent_uid, _partition_id, 0), do: flunk("control-session partition did not converge")

  defp assert_control_partition(agent_uid, partition_id, attempts) do
    case AgentCommandBus.resolve_control_session_evidence(partition_id, agent_uid, nil) do
      {:ok, %{agent_id: ^agent_uid, partition_id: ^partition_id}} ->
        :ok

      _other ->
        Process.sleep(10)
        assert_control_partition(agent_uid, partition_id, attempts - 1)
    end
  end
end
