defmodule ServiceRadar.Webhooks.IngressDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Catalog.BuiltinPacks
  alias ServiceRadar.Catalog.PackManifest
  alias ServiceRadar.Catalog.Reconciler
  alias ServiceRadar.Edge.AgentGatewaySync
  alias ServiceRadar.EventWriter.Processors.WebhookRecords
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.Plugins.AddonPackage
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport.CredentialIntegrationFixtures
  alias ServiceRadar.Webhooks.Edge
  alias ServiceRadar.Webhooks.Endpoint
  alias ServiceRadar.Webhooks.GitHub
  alias ServiceRadar.Webhooks.Ingress
  alias ServiceRadar.Webhooks.Receipt

  require Ash.Query

  @moduletag :integration

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, system: SystemActor.system(:webhook_ingress_db_test)}
  end

  defp secret(key) do
    CredentialIntegrationFixtures.secret!(
      provider: "github-webhook",
      credential_kind: :opaque,
      secret_payload: key
    )
  end

  defp endpoint(system, credential, action \\ :create, attrs \\ %{}) do
    Ash.create!(
      Endpoint,
      Map.merge(
        %{
          name: "synthetic-#{System.unique_integer([:positive])}",
          enabled: true,
          credential_id: credential.id,
          subscriptions: ["deployment_status"],
          organizations: ["example"]
        },
        attrs
      ),
      action: action,
      actor: system
    )
  end

  defp signature(body, key),
    do: "sha256=" <> Base.encode16(:crypto.mac(:hmac, :sha256, key, body), case: :lower)

  defp ping(org \\ "example"),
    do: ~s({"hook_id": 9, "repository": {"id": 4242, "full_name": "#{org}/widget"}})

  defp deliver(ep, delivery, kind, body, key) do
    {:ok, ep} = Ingress.lookup(ep.id)
    Ingress.receive_github(ep, delivery, kind, signature(body, key), body)
  end

  defp results(ep, delivery) do
    %{rows: rows} =
      Repo.query!(
        "SELECT result FROM platform.webhook_receipts WHERE endpoint_id=$1 AND delivery_id=$2",
        [Ecto.UUID.dump!(ep.id), Ecto.UUID.dump!(delivery)]
      )

    List.flatten(rows)
  end

  defp put_receipt(ep, delivery, result, age_days) do
    Repo.query!(
      """
      INSERT INTO platform.webhook_receipts(endpoint_id,delivery_id,event_type,result,received_at)
      VALUES ($1,$2,'ping',$3,now() - make_interval(days => $4))
      """,
      [Ecto.UUID.dump!(ep.id), Ecto.UUID.dump!(delivery), result, age_days]
    )
  end

  test "GitHub Alerts upgrade deletes only the selected orphan and preserves webhook history", %{
    system: system
  } do
    ep = endpoint(system, secret("synthetic-pack-key"))
    now = DateTime.utc_now()

    payload = %{
      "repository" => %{"id" => 42, "full_name" => "example/widget"},
      "deployment" => %{"environment" => "blue", "sha" => "abc123"},
      "deployment_status" => %{"state" => "failure", "created_at" => DateTime.to_iso8601(now)}
    }

    {:ok, event} = GitHub.normalize(ep, Ecto.UUID.generate(), "deployment_status", payload, now)

    Repo.query!(
      """
      INSERT INTO platform.ocsf_events (id, time, class_uid, category_uid, type_uid, activity_id, severity_id, message, log_name)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
      """,
      [
        Ecto.UUID.dump!(event.id),
        event.time,
        event.class_uid,
        event.category_uid,
        event.type_uid,
        event.activity_id,
        event.severity_id,
        event.message,
        event.log_name
      ]
    )

    opts = [actor: system]
    assert {:ok, pack} = BuiltinPacks.get_pack("github-alerts")
    assert {:ok, %{mode: :install}} = Reconciler.reconcile(pack, %{}, opts)

    deployment = "github_deployment_status_failure"
    workflow = "github_workflow_run_failure"

    rules = fn ->
      Repo.query!(
        "SELECT name, id, enabled FROM platform.stateful_alert_rules WHERE name IN ($1, $2) ORDER BY name",
        [deployment, workflow]
      ).rows
    end

    assert [[^deployment, _, false], [^workflow, workflow_id, false]] = rules.()

    manifest = Map.put(pack.manifest, "version", "0.2.0")

    manifest =
      update_in(manifest["resources"]["rules"], fn entries ->
        Enum.reject(entries, &(&1["name"] == deployment))
      end)

    files = Map.delete(pack.files, "rules/#{deployment}.json")
    {:ok, _, tree} = PackManifest.refresh_manifest_digests(manifest, files)
    params = %{decisions: %{"rule:stateful_alert_rule:#{deployment}" => :delete}}

    assert {:ok, %{orphans: [%{name: ^deployment, action: :delete_orphan}]}} =
             Reconciler.preview(tree, params, opts)

    assert {:ok, %{mode: :upgrade}} = Reconciler.reconcile(tree, params, opts)
    assert [[^workflow, ^workflow_id, false]] = rules.()
    assert {:ok, %{enabled: true}} = Ingress.lookup(ep.id)

    assert %{rows: [["github.deployment_status"]]} =
             Repo.query!("SELECT log_name FROM platform.ocsf_events WHERE id = $1", [
               Ecto.UUID.dump!(event.id)
             ])
  end

  test "central ingress verifies the exact signed bytes before scope, filters and identity", %{
    system: system
  } do
    key = "synthetic-signing-key-#{System.unique_integer([:positive])}"
    ep = endpoint(system, secret(key))
    delivery = Ecto.UUID.generate()

    assert :unsigned =
             Ingress.receive_github(ep, delivery, "ping", signature(ping(), key), ping() <> " ")

    assert :unsigned = deliver(ep, delivery, "ping", ping(), key <> "-other")
    assert results(ep, delivery) == []

    assert :ping = deliver(ep, delivery, "ping", ping(), key)
    assert :ping = deliver(ep, delivery, "ping", ping(), key)
    assert results(ep, delivery) == ["ping"]
    assert %DateTime{} = Ash.get!(Endpoint, ep.id, actor: system).pinged_at

    other = Ecto.UUID.generate()
    assert :forbidden = deliver(ep, other, "ping", ping("other"), key)
    assert results(ep, other) == ["forbidden"]

    release =
      ~s({"repository": {"id": 4242, "full_name": "example/widget"}, "release": {"tag_name": "v1"}})

    assert :filtered = deliver(ep, Ecto.UUID.generate(), "release", release, key)

    accepted = Ecto.UUID.generate()
    put_receipt(ep, accepted, "accepted", 0)
    assert :duplicate = deliver(ep, accepted, "ping", ping(), key)

    expired = Ecto.UUID.generate()
    put_receipt(ep, expired, "accepted", 9)
    assert :ping = deliver(ep, expired, "ping", ping(), key)
    assert results(ep, expired) == ["ping"]

    # An unresolved identity may already be stored behind a lost PubAck, so
    # cleanup keeps it past the resolved retention and never drops it under its
    # own retry, which must reuse the first attempt's time.
    unresolved = Ecto.UUID.generate()
    put_receipt(ep, unresolved, "unavailable", 9)
    resolved = Ecto.UUID.generate()
    put_receipt(ep, resolved, "filtered", 9)
    abandoned = Ecto.UUID.generate()
    put_receipt(ep, abandoned, "unavailable", 31)
    retried = Ecto.UUID.generate()
    put_receipt(ep, retried, "unavailable", 31)

    assert :ping = deliver(ep, retried, "ping", ping(), key)
    assert results(ep, unresolved) == ["unavailable"]
    assert results(ep, resolved) == []
    assert results(ep, abandoned) == []
    assert results(ep, retried) == ["ping"]

    %{rows: [[first_seen]]} =
      Repo.query!(
        "SELECT received_at FROM platform.webhook_receipts WHERE endpoint_id=$1 AND delivery_id=$2",
        [Ecto.UUID.dump!(ep.id), Ecto.UUID.dump!(retried)]
      )

    assert NaiveDateTime.diff(NaiveDateTime.utc_now(), first_seen, :day) >= 30

    # A request whose response budget is spent gets the retryable disposition
    # and leaves no receipt behind.
    late = Ecto.UUID.generate()
    {:ok, ep} = Ingress.lookup(ep.id)
    spent = System.monotonic_time(:millisecond) - 1

    assert :unavailable =
             Ingress.receive_github(ep, late, "ping", signature(ping(), key), ping(), spent)

    assert results(ep, late) == []
  end

  test "rotation accepts both keys until the previous key is released", %{system: system} do
    old_key = "synthetic-old-#{System.unique_integer([:positive])}"
    new_key = "synthetic-new-#{System.unique_integer([:positive])}"
    ep = endpoint(system, secret(old_key))
    replacement = secret(new_key)

    ep = Ash.update!(ep, %{credential_id: replacement.id}, action: :rotate, actor: system)
    assert :ping = deliver(ep, Ecto.UUID.generate(), "ping", ping(), new_key)
    assert :ping = deliver(ep, Ecto.UUID.generate(), "ping", ping(), old_key)

    ep = Ash.update!(ep, %{}, action: :finish_rotation, actor: system)
    assert :unsigned = deliver(ep, Ecto.UUID.generate(), "ping", ping(), old_key)
    assert :ping = deliver(ep, Ecto.UUID.generate(), "ping", ping(), new_key)

    Ash.update!(ep, %{enabled: false}, action: :update, actor: system)
    assert :not_found = Ingress.lookup(ep.id)
  end

  test "configuration and delivery history are read with independent permissions", %{
    system: system
  } do
    key = "synthetic-signing-key-#{System.unique_integer([:positive])}"
    ep = endpoint(system, secret(key))
    delivery = Ecto.UUID.generate()
    assert :ping = deliver(ep, delivery, "ping", ping(), key)

    actor = fn permissions ->
      %{
        id: "user:#{System.unique_integer([:positive])}",
        role: :viewer,
        permissions: MapSet.new(permissions)
      }
    end

    endpoints = fn permissions ->
      Endpoint |> Ash.Query.filter(id == ^ep.id) |> Ash.read(actor: actor.(permissions))
    end

    receipts = fn permissions ->
      Receipt |> Ash.Query.filter(endpoint_id == ^ep.id) |> Ash.read(actor: actor.(permissions))
    end

    assert {:ok, [%{id: id}]} = endpoints.(["settings.webhooks.view"])
    assert id == ep.id
    assert {:ok, [_]} = endpoints.(["settings.webhooks.manage"])
    refute match?({:ok, [_ | _]}, endpoints.(["settings.webhooks.deliveries.view"]))

    refute match?(
             {:ok, [_ | _]},
             receipts.([
               "settings.webhooks.view",
               "settings.webhooks.manage",
               "settings.credentials.manage"
             ])
           )

    assert {:ok, [%{delivery_id: ^delivery, result: "ping"}]} =
             receipts.(["settings.webhooks.deliveries.view"])
  end

  test "agent relay renews scoped leases and stops publishing after revocation", %{system: system} do
    unique = System.unique_integer([:positive])
    agent_uid = "webhook-agent-#{unique}"
    key = "  synthetic-signing-key-#{unique}\n"

    {:ok, package} =
      AddonPackage
      |> Ash.Changeset.for_create(
        :create,
        %{
          addon_id: "webhook",
          version: "0.0.#{unique}",
          name: "Synthetic webhook receiver",
          source_type: :first_party,
          source_oci_ref: "registry.example/webhook:0.0.#{unique}",
          source_oci_digest: "sha256:#{unique}",
          verification_status: "verified",
          artifacts: %{
            "linux/amd64" => %{
              "object_key" => "addons/webhook/#{unique}",
              "sha256" => "artifact-#{unique}"
            }
          },
          requires: %{"platforms" => ["linux"]},
          capabilities: ["record-relay:v1"],
          config_schema: %{"type" => "object"}
        },
        actor: system
      )
      |> Ash.create(actor: system)

    {:ok, package} =
      package
      |> Ash.Changeset.for_update(
        :approve,
        %{approved_capabilities: ["record-relay:v1"], approved_by: "system:webhook_test"},
        actor: system
      )
      |> Ash.update(actor: system)

    {:ok, _agent} =
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_uid,
          name: "Synthetic webhook agent",
          version: "1.4.23",
          capabilities: [],
          host: "127.0.0.1",
          port: 50_051,
          metadata: %{"os" => "linux", "arch" => "amd64"}
        },
        actor: system
      )
      |> Ash.create(actor: system)

    {:ok, assignment} =
      AddonAssignment
      |> Ash.Changeset.for_create(:create, %{agent_uid: agent_uid, addon_package_id: package.id},
        actor: system
      )
      |> Ash.create(actor: system)

    ep =
      endpoint(system, secret(key), :create_edge, %{
        assignment_id: assignment.id,
        external_base: "https://hooks.example.com"
      })

    assigned = %{
      addon_id: "webhook",
      assignment_id: assignment.id,
      capabilities: ["record-relay:v1"]
    }

    assert Edge.relay_approved?(package)
    config = Edge.configure(assigned, agent_uid, %{})
    assert [%{id: id, grant: grant}] = config["endpoints"]
    assert id == ep.id
    assert config["revision"] =~ ~r/\A[0-9a-f]{64}\z/
    renewed = Edge.configure(assigned, agent_uid, %{})
    assert [%{grant: ^grant}] = renewed["endpoints"]

    # The agent verifies with the exact stored key bytes, as central ingress does.
    assert {:ok, %{value: ^key}} =
             AgentGatewaySync.resolve_credential_broker_grant(%{
               grant_id: grant,
               agent_id: agent_uid
             })

    moved = Edge.configure(assigned, agent_uid, %{"port" => 9900})
    assert moved["revision"] != config["revision"]

    # Without effective record-relay approval the supervisor never starts the
    # relay, so no routes or signing grants are issued.
    unapproved = Edge.configure(%{assigned | capabilities: []}, agent_uid, %{"port" => 9847})
    assert unapproved == %{"port" => 9847}

    relay = fn agent, record, instance ->
      WebhookRecords.process_batch([
        %{
          metadata: %{
            headers: %{"sr-agent-id" => agent, "sr-addon-instance" => instance},
            subject: "addons.records.webhook.v1"
          },
          data: Jason.encode!(record)
        }
      ])
    end

    delivered = fn delivery ->
      %{
        "schema" => "github.v1",
        "endpoint" => ep.id,
        "assignment" => assignment.id,
        "delivery" => delivery,
        "kind" => "ping",
        "received_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "payload" => %{
          "hook_id" => 9,
          "repository" => %{"id" => 4242, "full_name" => "example/widget"}
        }
      }
    end

    applied = %{
      "schema" => "applied.v1",
      "assignment" => assignment.id,
      "revision" => config["revision"],
      "received_at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    assert {:ok, 1} = relay.(agent_uid, applied, assignment.id)
    assert Ash.get!(Endpoint, ep.id, actor: system).applied_revision == config["revision"]

    # A redelivery keeps the first attempt's time, whatever the relay stamps:
    # the first verified ping for this endpoint reports that time.
    retried = Ecto.UUID.generate()
    put_receipt(ep, retried, "unavailable", 3)
    assert {:ok, 1} = relay.(agent_uid, delivered.(retried), assignment.id)

    assert %{rows: [[first_seen, pinged_at]]} =
             Repo.query!(
               """
               SELECT r.received_at, e.pinged_at FROM platform.webhook_receipts r
               JOIN platform.webhook_endpoints e ON e.id = r.endpoint_id
               WHERE r.endpoint_id=$1 AND r.delivery_id=$2
               """,
               [Ecto.UUID.dump!(ep.id), Ecto.UUID.dump!(retried)]
             )

    assert NaiveDateTime.diff(NaiveDateTime.utc_now(), first_seen, :hour) >= 71
    assert NaiveDateTime.compare(pinged_at, first_seen) == :eq

    first = Ecto.UUID.generate()
    assert {:ok, 1} = relay.(agent_uid, delivered.(first), assignment.id)
    assert results(ep, first) == ["ping"]

    spoofed = Ecto.UUID.generate()
    assert {:ok, 0} = relay.("another-agent-#{unique}", delivered.(spoofed), assignment.id)
    assert {:ok, 0} = relay.(agent_uid, delivered.(spoofed), Ecto.UUID.generate())
    assert results(ep, spoofed) == []

    disabled = Ecto.UUID.generate()

    assignment
    |> Ash.Changeset.for_update(:update, %{enabled: false}, actor: system)
    |> Ash.update!(actor: system)

    assert {:ok, 0} = relay.(agent_uid, delivered.(disabled), assignment.id)
    assert results(ep, disabled) == []

    assignment
    |> Ash.Changeset.for_update(:update, %{enabled: true}, actor: system)
    |> Ash.update!(actor: system)

    # Revoking the package stops queued records even while the assignment stays enabled.
    package
    |> Ash.Changeset.for_update(:revoke, %{denied_reason: "synthetic revocation"}, actor: system)
    |> Ash.update!(actor: system)

    revoked = Ecto.UUID.generate()
    assert {:ok, 0} = relay.(agent_uid, delivered.(revoked), assignment.id)
    stale = %{applied | "revision" => String.duplicate("a", 64)}
    assert {:ok, 0} = relay.(agent_uid, stale, assignment.id)
    assert results(ep, revoked) == []
    assert Ash.get!(Endpoint, ep.id, actor: system).applied_revision == config["revision"]
  end

  test "demote_superseded advances webhook_group_times and demotes out-of-order terminal events directly",
       %{system: system} do
    ep = endpoint(system, secret("synthetic-supersede-key"))
    now = DateTime.truncate(DateTime.utc_now(), :second)

    build = fn endpoint_record, state, seconds_ago ->
      payload = %{
        "repository" => %{"id" => 4242, "full_name" => "example/widget"},
        "deployment" => %{"environment" => "blue", "sha" => "abc123"},
        "deployment_status" => %{
          "state" => state,
          "created_at" => now |> DateTime.shift(second: -seconds_ago) |> DateTime.to_iso8601()
        }
      }

      {:ok, event} =
        GitHub.normalize(endpoint_record, Ecto.UUID.generate(), "deployment_status", payload, now)

      event
    end

    failure = build.(ep, "failure", 120)
    success = build.(ep, "success", 60)

    [checked_success, checked_failure] = Ingress.demote_superseded([success, failure])
    assert checked_success.unmapped["log_attributes"]["current"] == "true"
    assert checked_failure.unmapped["log_attributes"]["current"] == "false"

    %{rows: [[stored]]} =
      Repo.query!(
        "SELECT occurred_at FROM platform.webhook_group_times WHERE endpoint_id=$1 AND group_id=$2",
        Ingress.group_key(success.unmapped["log_attributes"])
      )

    assert NaiveDateTime.compare(stored, DateTime.to_naive(success.time)) == :eq

    # Re-evaluating the winning event is idempotent.
    [rechecked] = Ingress.demote_superseded([checked_success])
    assert rechecked.unmapped["log_attributes"]["current"] == "true"

    # Unknown endpoints are left untouched without inserting watermark state.
    unknown_ep = %{ep | id: Ecto.UUID.generate()}
    unknown_event = build.(unknown_ep, "failure", 30)
    assert [^unknown_event] = Ingress.demote_superseded([unknown_event])

    assert %{rows: []} =
             Repo.query!(
               "SELECT occurred_at FROM platform.webhook_group_times WHERE endpoint_id=$1 AND group_id=$2",
               Ingress.group_key(unknown_event.unmapped["log_attributes"])
             )
  end
end
