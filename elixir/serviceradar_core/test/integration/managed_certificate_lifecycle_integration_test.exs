defmodule ServiceRadar.Edge.ManagedCertificateLifecycleIntegrationTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.AgentCommand
  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.ComponentCertificateAuthority, as: Authority
  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadar.Edge.ManagedCertificateLifecycle, as: Lifecycle
  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Edge.ManagedComponentRegistration
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadar.TelemetryWriter.TrapLeafStream

  @moduletag :integration

  setup do
    opts = [actor: SystemActor.system(:managed_certificate_test)]
    host = "example-agent-#{Ecto.UUID.generate()}"

    Agent
    |> Ash.Changeset.for_create(:register_connected, %{uid: host, name: host}, opts)
    |> Ash.create!(opts)

    {:ok, component} =
      Authority.enroll_component(
        %{
          component_id: "example-collector-#{Ecto.UUID.generate()}",
          component_type: "trapd",
          partition_id: "example-partition",
          host_agent_id: host
        },
        opts
      )

    %{opts: opts, component: component}
  end

  test "a certificate-enrolled trap receiver keeps its queue when bundle provisioning failed",
       %{opts: opts} do
    host = "example-trap-#{Ecto.UUID.generate()}"
    partition = "example-partition"
    key = {:agent_control, partition, host, node()}

    Agent
    |> Ash.Changeset.for_create(:register_connected, %{uid: host, name: host}, opts)
    |> Ash.create!(opts)

    assert {:ok, _} =
             ProcessRegistry.register(key, %{
               agent_id: host,
               partition_id: partition,
               gateway_node: node(),
               capabilities: [],
               test_owner: self()
             })

    site =
      EdgeSite
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Example trap site", slug: "example-#{Ecto.UUID.generate()}"},
        opts
      )
      |> Ash.create!(opts)

    package =
      CollectorPackage
      |> Ash.Changeset.for_create(:create, %{collector_type: :trapd, edge_site_id: site.id}, opts)
      |> Ash.create!(opts)
      |> Ash.Changeset.for_update(:fail, %{error_message: "No account configured"}, opts)
      |> Ash.update!(opts)

    sites = [%{edge_site_id: site.id, status: :connected}]
    assert [%{trapd?: false}] = TrapLeafStream.tag_sites(sites, opts[:actor])

    params = %{"host_agent_id" => host, "service" => "trapd", "collector_id" => package.id}
    assert {:ok, component} = ManagedComponentRegistration.register(params, opts)
    assert [%{trapd?: true}] = tagged = TrapLeafStream.tag_sites(sites, opts[:actor])

    api = "$JS.edge_#{String.replace(site.id, "-", "")}.API.STREAM.INFO.SNMP_TRAPS"

    TrapLeafStream.ensure_queues(
      fn ^api, "" ->
        send(self(), :checked_trap_queue)
        {:ok, %{"config" => %{"name" => "SNMP_TRAPS"}}}
      end,
      tagged
    )

    assert_received :checked_trap_queue
    component |> Ash.Changeset.for_update(:block, %{}, opts) |> Ash.update!(opts)
    assert [%{trapd?: false}] = TrapLeafStream.tag_sites(sites, opts[:actor])
    assert :ok = ProcessRegistry.unregister(key)
  end

  test "first registration creates a host-bound leaf and repeating it preserves the binding",
       ctx do
    host = ctx.component.host_agent_id
    partition = "example-partition"
    key = {:agent_control, partition, host, node()}

    assert {:ok, _} =
             ProcessRegistry.register(key, %{
               agent_id: host,
               partition_id: partition,
               gateway_node: node(),
               capabilities: [],
               test_owner: self()
             })

    site =
      EdgeSite
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Example managed site", slug: "example-#{Ecto.UUID.generate()}"},
        ctx.opts
      )
      |> Ash.create!(ctx.opts)

    params = %{
      "host_agent_id" => host,
      "service" => "nats-leaf",
      "edge_site_id" => site.id,
      "advertise_url" => "tls://leaf.example.com:4222"
    }

    assert {:ok, first} = ManagedComponentRegistration.register(params, ctx.opts)
    assert first.component_id == "leaf-#{site.slug}"
    assert first.host_agent_id == host
    assert first.partition_id == partition
    assert first.generation == 1
    assert {:ok, stored} = Ash.get(ManagedComponent, first.component_id, ctx.opts)
    assert stored.edge_site_id == site.id

    assert {:ok, repeated} = ManagedComponentRegistration.register(params, ctx.opts)
    assert repeated.component_id == first.component_id
    assert repeated.generation == first.generation

    assert :ok = ProcessRegistry.unregister(key)
  end

  test "retries reuse the durable preparation request and revocation fences later work", ctx do
    viewer = %{id: "example-viewer", role: :viewer, permissions: MapSet.new()}
    assert {:error, _} = Lifecycle.rotate(ctx.component.component_id, actor: viewer)
    assert {:ok, operation} = Lifecycle.rotate(ctx.component.component_id, ctx.opts)
    assert {:ok, same} = Lifecycle.rotate(ctx.component.component_id, ctx.opts)
    assert same.id == operation.id

    assert {:ok, nil} =
             Ash.get(AgentCommand, operation.id, Keyword.put(ctx.opts, :not_found_error?, false))

    assert {:snooze, _} = Lifecycle.reconcile(operation.id)
    assert {:ok, command} = Ash.get(AgentCommand, operation.id, ctx.opts)
    assert command.command_type == "certificates.prepare"
    assert command.agent_id == ctx.component.host_agent_id
    assert command.payload["request_id"] == operation.id
    assert command.payload["generation"] == operation.generation

    assert {:snooze, _} = Lifecycle.reconcile(operation.id)
    assert {:ok, retried} = Ash.get(AgentCommand, operation.id, ctx.opts)
    assert retried.payload == command.payload

    assert {:ok, _} =
             Authority.revoke_component(ctx.component.component_id, "operator-request", ctx.opts)

    assert :ok = Lifecycle.reconcile(operation.id)
    assert {:ok, nil} = Lifecycle.current(ctx.component.component_id, ctx.opts)

    assert {:error, :component_unavailable} =
             Lifecycle.rotate(ctx.component.component_id, ctx.opts)

    assert {:ok, _} = Authority.reenroll_component(ctx.component.component_id, ctx.opts)
    assert {:ok, successor} = Lifecycle.rotate(ctx.component.component_id, ctx.opts)
    assert successor.generation == 2
    refute successor.id == operation.id
  end

  test "durable preparation receipt must match request, generation and the exact role set", ctx do
    for wrong <- [:request, :generation, :role] do
      assert {:ok, operation} = Lifecycle.rotate(ctx.component.component_id, ctx.opts)

      receipt = %{
        "request_id" => operation.id,
        "generation" => operation.generation,
        "csrs" => %{"client" => %{"csr_der" => Base.encode64("synthetic CSR bytes")}}
      }

      receipt =
        case wrong do
          :request -> Map.put(receipt, "request_id", Ecto.UUID.generate())
          :generation -> Map.put(receipt, "generation", operation.generation + 1)
          :role -> put_in(receipt, ["csrs", "local_server"], %{"csr_der" => "AA=="})
        end

      completed_command(operation, operation.id, "certificates.prepare", receipt, ctx.opts)
      assert {:ok, failed} = Lifecycle.reconcile(operation.id)
      assert failed.status == :failed
      assert failed.error == "invalid_prepare_receipt"
    end
  end

  test "installation binds issued fingerprints and does not claim receiver enforcement", ctx do
    assert {:ok, operation} = Lifecycle.rotate(ctx.component.component_id, ctx.opts)
    fingerprint = Base.encode16(:crypto.hash(:sha256, "invented certificate"), case: :lower)
    deadline = DateTime.shift(DateTime.utc_now(), hour: 1)

    operation =
      operation
      |> Ash.Changeset.for_update(
        :progress,
        %{status: :installing, fingerprints: %{"client" => fingerprint}, renew_after: deadline},
        ctx.opts
      )
      |> Ash.update!(ctx.opts)

    receipt = %{
      "request_id" => operation.id,
      "generation" => operation.generation,
      "installed" => true,
      "activated" => true,
      "rolled_back" => false,
      "fingerprints" => %{"client" => fingerprint},
      "renew_after" => DateTime.to_iso8601(DateTime.shift(deadline, hour: 1))
    }

    completed_command(
      operation,
      operation.install_command_id,
      "certificates.install",
      receipt,
      ctx.opts
    )

    assert {:ok, activated} = Lifecycle.reconcile(operation.id)
    assert activated.status == :activated
    assert activated.observed_roles == %{}
    assert DateTime.compare(activated.renew_after, deadline) == :eq
  end

  test "receiver proof retires predecessors only after activated successor is authorized", ctx do
    now = DateTime.utc_now()
    old = Base.encode16(:crypto.hash(:sha256, "invented predecessor"), case: :lower)
    new = Base.encode16(:crypto.hash(:sha256, "invented successor"), case: :lower)

    for fingerprint <- [old, new] do
      assert {:ok, _} =
               Authority.record_issuance(
                 ctx.component.component_id,
                 %{
                   fingerprint: fingerprint,
                   issuer_fingerprint: String.duplicate("c", 64),
                   serial_number: "29",
                   not_before: DateTime.shift(now, minute: -1),
                   not_after: DateTime.shift(now, hour: 2),
                   role: "client",
                   host_agent_id: ctx.component.host_agent_id,
                   expected_generation: 1
                 },
                 ctx.opts
               )
    end

    {:ok, operation} = Lifecycle.rotate(ctx.component.component_id, ctx.opts)

    operation =
      operation
      |> Ash.Changeset.for_update(
        :progress,
        %{
          status: :installing,
          fingerprints: %{"client" => new},
          renew_after: DateTime.shift(now, hour: 1)
        },
        ctx.opts
      )
      |> Ash.update!(ctx.opts)

    assert {:error, :activation_unconfirmed} =
             Lifecycle.confirm_use(new, "example-receiver", ctx.opts)

    operation
    |> Ash.Changeset.for_update(:progress, %{status: :activated}, ctx.opts)
    |> Ash.update!(ctx.opts)

    assert {:ok, observed} = Lifecycle.confirm_use(new, "example-receiver", ctx.opts)
    assert observed.observed_roles["client"]["receiver_id"] == "example-receiver"
    assert {:ok, policy} = Authority.snapshot()
    assert new in policy.allowed_fingerprints
    refute old in policy.allowed_fingerprints
    assert {:ok, _} = Lifecycle.confirm_use(new, "example-receiver", ctx.opts)
  end

  test "local receiver observation retires a collector and waits for every leaf role", ctx do
    host = ctx.component.host_agent_id
    old = Base.encode16(:crypto.hash(:sha256, "invented collector predecessor"), case: :lower)
    new = Base.encode16(:crypto.hash(:sha256, "invented collector successor"), case: :lower)
    issue_pair(ctx, old, new, "client")
    activate(ctx, %{"client" => new})

    assert {:ok, []} = Lifecycle.accept_local_receiver("other-host", [new])
    assert {:ok, untouched} = Lifecycle.current(ctx.component.component_id, ctx.opts)
    assert untouched.observed_roles == %{}

    assert {:ok, []} = Lifecycle.accept_local_receiver(host, [old])
    assert {:ok, still} = Lifecycle.current(ctx.component.component_id, ctx.opts)
    assert still.observed_roles == %{}

    assert {:ok, [^new]} = Lifecycle.accept_local_receiver(host, [new])
    assert {:ok, observed} = Lifecycle.current(ctx.component.component_id, ctx.opts)
    assert observed.observed_roles["client"]["receiver_id"] == "local-nats:" <> host
    assert {:ok, policy} = Authority.snapshot()
    assert new in policy.allowed_fingerprints
    refute old in policy.allowed_fingerprints

    {:ok, leaf} =
      Authority.enroll_component(
        %{
          component_id: "example-leaf-#{Ecto.UUID.generate()}",
          component_type: "nats-leaf",
          partition_id: "example-partition",
          host_agent_id: host
        },
        ctx.opts
      )

    leaf_ctx = %{ctx | component: leaf}
    server_old = Base.encode16(:crypto.hash(:sha256, "invented server predecessor"), case: :lower)
    server_new = Base.encode16(:crypto.hash(:sha256, "invented server successor"), case: :lower)

    upstream_old =
      Base.encode16(:crypto.hash(:sha256, "invented upstream predecessor"), case: :lower)

    upstream_new =
      Base.encode16(:crypto.hash(:sha256, "invented upstream successor"), case: :lower)

    issue_pair(leaf_ctx, server_old, server_new, "local_server")
    issue_pair(leaf_ctx, upstream_old, upstream_new, "upstream_client")
    {:ok, preparing} = Lifecycle.rotate(leaf.component_id, ctx.opts)

    installing =
      preparing
      |> Ash.Changeset.for_update(
        :progress,
        %{
          status: :installing,
          fingerprints: %{"local_server" => server_new, "upstream_client" => upstream_new},
          renew_after: DateTime.shift(DateTime.utc_now(), hour: 1)
        },
        ctx.opts
      )
      |> Ash.update!(ctx.opts)

    assert {:ok, []} = Lifecycle.accept_local_receiver(host, [server_new])
    assert {:ok, unconfirmed} = Lifecycle.current(leaf.component_id, ctx.opts)
    assert unconfirmed.observed_roles == %{}

    installing
    |> Ash.Changeset.for_update(:progress, %{status: :activated}, ctx.opts)
    |> Ash.update!(ctx.opts)

    assert {:ok, [^server_new]} = Lifecycle.accept_local_receiver(host, [server_new])
    assert {:ok, partial} = Lifecycle.current(leaf.component_id, ctx.opts)
    assert Map.keys(partial.observed_roles) == ["local_server"]
    assert {:ok, waiting} = Authority.snapshot()
    assert upstream_old in waiting.allowed_fingerprints
    assert server_old in waiting.allowed_fingerprints

    assert {:ok, _} =
             Lifecycle.confirm_use(upstream_new, "nats:hub-synthetic",
               actor: SystemActor.system(:managed_certificate_nats)
             )

    assert {:ok, retired} = Authority.snapshot()
    refute upstream_old in retired.allowed_fingerprints
    refute server_old in retired.allowed_fingerprints
    assert upstream_new in retired.allowed_fingerprints
    assert server_new in retired.allowed_fingerprints

    assert {:ok, _} =
             Authority.revoke_component_certificate(
               ctx.component.component_id,
               new,
               "operator-request",
               ctx.opts
             )

    assert {:ok, [^server_new]} = Lifecycle.accept_local_receiver(host, [new, server_new])

    assert {:ok, _} =
             Authority.revoke_component(ctx.component.component_id, "operator-request", ctx.opts)

    assert {:ok, [^server_new]} = Lifecycle.accept_local_receiver(host, [new, server_new])
    assert {:ok, revoked} = Authority.snapshot()
    refute new in revoked.allowed_fingerprints
    refute old in revoked.allowed_fingerprints
    assert server_new in revoked.allowed_fingerprints

    assert {:ok, %{blocked: false}} =
             Authority.reenroll_component(ctx.component.component_id, ctx.opts)

    assert {:ok, [^server_new]} = Lifecycle.accept_local_receiver(host, [new, server_new])
    assert {:ok, reenrolled} = Authority.snapshot()
    refute new in reenrolled.allowed_fingerprints
    assert server_new in reenrolled.allowed_fingerprints
  end

  defp issue_pair(ctx, old, new, role) do
    now = DateTime.utc_now()

    for fingerprint <- [old, new] do
      assert {:ok, _} =
               Authority.record_issuance(
                 ctx.component.component_id,
                 %{
                   fingerprint: fingerprint,
                   issuer_fingerprint: String.duplicate("c", 64),
                   serial_number: "29",
                   not_before: DateTime.shift(now, minute: -1),
                   not_after: DateTime.shift(now, hour: 2),
                   role: role,
                   host_agent_id: ctx.component.host_agent_id,
                   expected_generation: 1
                 },
                 ctx.opts
               )
    end
  end

  defp activate(ctx, fingerprints) do
    {:ok, operation} = Lifecycle.rotate(ctx.component.component_id, ctx.opts)

    operation
    |> Ash.Changeset.for_update(
      :progress,
      %{
        status: :installing,
        fingerprints: fingerprints,
        renew_after: DateTime.shift(DateTime.utc_now(), hour: 1)
      },
      ctx.opts
    )
    |> Ash.update!(ctx.opts)
    |> Ash.Changeset.for_update(:progress, %{status: :activated}, ctx.opts)
    |> Ash.update!(ctx.opts)
  end

  defp completed_command(operation, id, type, receipt, opts) do
    {:ok, command} =
      AgentCommand.create_command_with_id(
        %{
          command_id: id,
          command_type: type,
          agent_id: operation.host_agent_id,
          partition_id: operation.partition_id,
          payload: %{},
          requested_by: operation.requested_by
        },
        opts
      )

    {:ok, sent} = AgentCommand.mark_sent(command, %{}, opts)
    AgentCommand.complete(sent, %{result_payload: receipt}, opts)
  end
end
