defmodule ServiceRadar.Notifications.DispatcherDeliveryTest do
  @moduledoc """
  `deliver/2` against a stub transport.

  The point of the `:transport` seam is that the whole dispatch path - suppression
  re-evaluation, the rate-limit reservation, secret resolution, template
  resolution, rendering, and the mapping of a transport result onto the delivery
  state machine - is exercisable with no network. What is asserted here is the
  half that is easy to get subtly wrong and impossible to notice in production
  until an incident:

    * a retryable failure keeps the row `:pending` and NEVER visits `:failed`,
      because `read :retry_due` selects `:pending` and a row that passed through
      `:failed` is terminal and gone;
    * a rate-limited attempt burns no attempt at all;
    * suppression is re-evaluated at dispatch, not trusted from routing time;
    * failover takes exactly one hop and back-references its origin.
  """

  use ServiceRadar.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.CredentialBrokerGrant
  alias ServiceRadar.Credentials.CredentialSecretProvider
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Notifications.Dispatcher
  alias ServiceRadar.Notifications.NotificationChannel
  alias ServiceRadar.Notifications.NotificationDelivery
  alias ServiceRadar.Notifications.NotificationEscalationPolicy
  alias ServiceRadar.Notifications.NotificationEscalationStep
  alias ServiceRadar.Notifications.NotificationEscalationStepChannel
  alias ServiceRadar.Notifications.NotificationProvider
  alias ServiceRadar.Notifications.NotificationRoute
  alias ServiceRadar.Notifications.NotificationTemplate
  alias ServiceRadar.Notifications.RateLimiter
  alias ServiceRadar.Notifications.SeedFingerprint
  alias ServiceRadar.Notifications.TemplateSeeder
  alias ServiceRadar.Notifications.Transport.Result
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadar.Plugins.SecretRefs
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  defmodule StubTransport do
    @moduledoc """
    A `Transport` that answers from the calling process's dictionary.

    The dispatcher invokes the transport inline, so the stub shares a process
    with the test and needs no supervision, no mock library, and no message
    passing.
    """

    @behaviour ServiceRadar.Notifications.Transport

    @impl true
    def capabilities, do: [:send, :test]

    @impl true
    def validate_config(_config), do: :ok

    @impl true
    def deliver(request, _opts) do
      if before_deliver = Process.get(:stub_before_deliver), do: before_deliver.(request)
      Process.put(:stub_requests, [request | Process.get(:stub_requests, [])])
      Process.get(:stub_result) || Result.delivered(external_correlation_id: "ts-1")
    end

    @impl true
    def test(request, opts), do: deliver(request, opts)

    def requests, do: Enum.reverse(Process.get(:stub_requests, []))
    def answer_with(result), do: Process.put(:stub_result, result)
  end

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    Process.delete(:stub_requests)
    Process.delete(:stub_result)
    Process.delete(:stub_before_deliver)

    {:ok, actor: SystemActor.system(:notification_delivery_test)}
  end

  describe "a delivered result" do
    test "records :sent with the provider handle", %{actor: actor} do
      %{id: id, now: now} = planned!(actor)

      assert {:ok, :sent} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      delivery = reload!(id, actor)
      assert delivery.state == :sent
      assert delivery.attempt_count == 1
      assert delivery.external_correlation_id == "ts-1"
      assert is_nil(delivery.next_attempt_at)
      assert delivery.payload_format == :json
      assert delivery.rendered_payload_digest
      assert delivery.finished_at
    end

    test "hands the transport a rendered payload and no unresolved secrets", %{actor: actor} do
      %{id: id, now: now} = planned!(actor)

      assert {:ok, :sent} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert [request] = StubTransport.requests()
      assert request.delivery_id == id
      assert request.payload_format == :json
      assert request.attempt == 1
      assert is_map(request.payload)
      # Transports read ALREADY-RESOLVED secrets; resolution is the dispatcher's
      # job, which is what keeps every transport test async and DB-free.
      assert request.secrets == %{}
    end

    test "claims the delivery before the transport can make an external side effect", %{
      actor: actor
    } do
      %{id: id, now: now} = planned!(actor)

      Process.put(:stub_before_deliver, fn request ->
        claimed = reload!(request.delivery_id, actor)
        assert claimed.state == :dispatching
        assert claimed.started_at
      end)

      assert {:ok, :sent} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)
    end

    test "a second call does not send again", %{actor: actor} do
      %{id: id, now: now} = planned!(actor)

      assert {:ok, :sent} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert {:ok, :sent} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      # The Oban Iron Law: a worker must be safe to re-run against the same row.
      assert length(StubTransport.requests()) == 1
      assert reload!(id, actor).attempt_count == 1
    end

    test "a late close-out enqueue failure never rolls back an externally successful send", %{
      actor: actor
    } do
      %{id: id, now: now, alert: alert} = planned!(actor)

      alert
      |> Ash.Changeset.for_update(:resolve, %{}, actor: actor)
      |> Ash.update!(actor: actor)

      failing_opts = [
        actor: actor,
        now: now,
        transport: StubTransport,
        enqueue_routing: fn _alert_id, :resolve -> {:error, :queue_down} end,
        route_resolution: fn _alert_id, :resolve, _opts -> {:error, :database_down} end
      ]

      assert {:error,
              {:sent_but_resolution_unrouted,
               {:resolution_enqueue_failed, :queue_down,
                {:synchronous_resolution_failed, :database_down}}}} =
               Dispatcher.deliver(id, failing_opts)

      assert reload!(id, actor).state == :sent
      assert length(StubTransport.requests()) == 1

      # A duplicate job retries only the close-out repair. It never contacts
      # the destination again after the provider already accepted the page.
      assert {:error, {:sent_but_resolution_unrouted, _reason}} =
               Dispatcher.deliver(id, failing_opts)

      assert length(StubTransport.requests()) == 1
      assert reload!(id, actor).attempt_count == 1
    end
  end

  describe "not-before scheduling" do
    test "a pending delivery is not contacted before next_attempt_at", %{actor: actor} do
      %{id: id, now: now} = planned!(actor)
      future = DateTime.shift(now, second: 30)
      delivery = reload!(id, actor)

      delivery
      |> Ash.Changeset.for_update(
        :record_group_member,
        %{alert_snapshot: delivery.alert_snapshot, next_attempt_at: future},
        actor: actor
      )
      |> Ash.update!(actor: actor)

      assert {:retry, retry_at} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert DateTime.compare(retry_at, future) == :eq
      assert StubTransport.requests() == []
      assert reload!(id, actor).attempt_count == 0
    end
  end

  describe "a retryable result" do
    test "keeps the delivery :pending and schedules the next attempt", %{actor: actor} do
      %{id: id, now: now} = planned!(actor)
      StubTransport.answer_with(Result.retryable_failure("http_503"))

      assert {:retry, at} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      delivery = reload!(id, actor)
      # C7: a retry-eligible delivery does NOT pass through :failed and come
      # back. `:failed` is terminal, and `read :retry_due` selects `:pending`.
      assert delivery.state == :pending
      assert delivery.attempt_count == 1
      assert delivery.error_class == "http_503"
      assert DateTime.after?(delivery.next_attempt_at, now)
      assert DateTime.after?(at, now)
    end

    test "honours a provider retry hint as a floor", %{actor: actor} do
      %{id: id, now: now} = planned!(actor)
      StubTransport.answer_with(Result.retryable_failure("http_429", retry_after_ms: 600_000))

      assert {:retry, at} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert DateTime.diff(at, now, :second) >= 600
    end

    test "exhausting the attempt budget is terminal", %{actor: actor} do
      %{id: id, now: now} = planned!(actor, max_attempts: 1)
      StubTransport.answer_with(Result.retryable_failure("http_503"))

      assert {:error, {:delivery_failed, "http_503"}} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      delivery = reload!(id, actor)
      assert delivery.state == :failed
      assert is_nil(delivery.next_attempt_at)
    end

    test "a permanent failure is terminal on the first attempt", %{actor: actor} do
      %{id: id, now: now} = planned!(actor)
      StubTransport.answer_with(Result.permanent_failure("http_400"))

      assert {:error, {:delivery_failed, "http_400"}} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      # A 400 will never be accepted; spending five attempts on it is how a
      # channel's whole budget disappears against one malformed payload.
      assert reload!(id, actor).state == :failed
    end
  end

  describe "suppression re-evaluated at dispatch" do
    test "a channel disabled after routing withholds the delivery", %{actor: actor} do
      %{id: id, now: now, channel: channel} = planned!(actor)

      channel
      |> Ash.Changeset.for_update(:disable, %{}, actor: actor)
      |> Ash.update!(actor: actor)

      assert {:ok, :suppressed} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      delivery = reload!(id, actor)
      assert delivery.state == :suppressed
      assert delivery.suppression_reason == :channel_disabled
      # Design D5 prohibits silent drops: the withheld dispatch is recorded, and
      # the transport is never reached.
      assert StubTransport.requests() == []
    end

    test "an already-suppressed delivery answers from its own state", %{actor: actor} do
      %{id: id, now: now, channel: channel} = planned!(actor)

      channel
      |> Ash.Changeset.for_update(:disable, %{}, actor: actor)
      |> Ash.update!(actor: actor)

      assert {:ok, :suppressed} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert {:ok, :suppressed} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)
    end

    test "a :resolve close-out is delivered even within the route throttle window", %{
      actor: actor
    } do
      channel = create_channel!(actor, [])
      policy = create_policy!(actor, %{resolve_notifies: true})
      step = create_step!(actor, policy)
      attach!(actor, step, channel)
      create_route!(actor, policy, %{throttle_seconds: 300})

      alert = create_alert!(actor)
      fired_at = DateTime.shift(alert.triggered_at, second: 1)
      resolved_at = DateTime.shift(fired_at, second: 30)

      assert {:ok, %{planned: [fire_id]}} =
               Dispatcher.route(alert.id, :fire, actor: actor, now: fired_at)

      assert {:ok, :sent} =
               Dispatcher.deliver(fire_id, actor: actor, now: fired_at, transport: StubTransport)

      alert
      |> Ash.Changeset.for_update(:resolve, %{resolved_by: "auto-recovery"}, actor: actor)
      |> Ash.update!(actor: actor)

      assert {:ok, %{planned: [resolve_id]}} =
               Dispatcher.route(alert.id, :resolve, actor: actor, now: resolved_at)

      assert {:ok, :sent} =
               Dispatcher.deliver(resolve_id,
                 actor: actor,
                 now: resolved_at,
                 transport: StubTransport
               )

      resolved_delivery = reload!(resolve_id, actor)
      assert resolved_delivery.state == :sent
      assert resolved_delivery.lifecycle_reason == :resolve
      assert is_nil(resolved_delivery.suppression_reason)
      assert length(StubTransport.requests()) == 2
    end

    test "a sent :resolve close-out does not throttle a subsequent incident :fire", %{
      actor: actor
    } do
      channel = create_channel!(actor, [])
      policy = create_policy!(actor, %{resolve_notifies: true})
      step = create_step!(actor, policy)
      attach!(actor, step, channel)
      create_route!(actor, policy, %{throttle_seconds: 300})

      dedupe_key = "rule:http-check:target-#{System.unique_integer([:positive])}"
      first_alert = create_alert!(actor)
      now = DateTime.shift(first_alert.triggered_at, second: 1)

      assert {:ok, %{planned: [first_fire_id]}} =
               Dispatcher.route(first_alert.id, :fire,
                 actor: actor,
                 now: now,
                 dedupe_key: dedupe_key
               )

      assert {:ok, :sent} =
               Dispatcher.deliver(first_fire_id,
                 actor: actor,
                 now: now,
                 transport: StubTransport
               )

      # `:mark_sent` stamps `finished_at` with `DateTime.utc_now/0`. Shift the
      # original `:fire` outside the 300s throttle window while leaving the
      # `:resolve` close-out inside it so a regression that treats `:resolve`
      # as `last_dispatch_at` withholds the next incident page.
      prior_fire_finished_at = DateTime.shift(now, minute: -10)

      {1, nil} =
        Repo.update_all(
          from(d in NotificationDelivery, where: d.id == ^first_fire_id),
          set: [finished_at: prior_fire_finished_at]
        )

      first_alert
      |> Ash.Changeset.for_update(:resolve, %{resolved_by: "auto-recovery"}, actor: actor)
      |> Ash.update!(actor: actor)

      assert {:ok, %{planned: [resolve_id]}} =
               Dispatcher.route(first_alert.id, :resolve, actor: actor, now: now)

      assert {:ok, :sent} =
               Dispatcher.deliver(resolve_id,
                 actor: actor,
                 now: now,
                 transport: StubTransport
               )

      second_alert = create_alert!(actor)
      second_fired_at = DateTime.shift(now, second: 30)

      assert {:ok, %{planned: [second_fire_id]}} =
               Dispatcher.route(second_alert.id, :fire,
                 actor: actor,
                 now: second_fired_at,
                 dedupe_key: dedupe_key
               )

      assert {:ok, :sent} =
               Dispatcher.deliver(second_fire_id,
                 actor: actor,
                 now: second_fired_at,
                 transport: StubTransport
               )

      assert reload!(second_fire_id, actor).state == :sent
      assert length(StubTransport.requests()) == 3
    end
  end

  describe "the rate limiter" do
    test "an over-budget dispatch reschedules without burning an attempt", %{actor: actor} do
      %{id: id, now: now, channel: channel} = planned!(actor, rate_limit_per_minute: 1)
      on_exit(fn -> RateLimiter.reset(channel.id) end)

      assert RateLimiter.check_and_consume(channel.id, 1, now) == :ok

      assert {:retry, at} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert DateTime.after?(at, now)

      delivery = reload!(id, actor)
      # A rate limit is not a failed attempt. Burning `max_attempts` on a busy
      # channel would fail deliveries the destination never even saw.
      assert delivery.state == :pending
      assert delivery.attempt_count == 0
      assert StubTransport.requests() == []
    end

    test "the row stays visible to the retry scan while rate limited", %{actor: actor} do
      %{id: id, now: now, channel: channel} = planned!(actor, rate_limit_per_minute: 1)
      on_exit(fn -> RateLimiter.reset(channel.id) end)

      assert RateLimiter.check_and_consume(channel.id, 1, now) == :ok

      assert {:retry, _at} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      # No write happened, so durability rests entirely on the `next_attempt_at`
      # routing stamped. If the Oban job is lost here, the scan still has it.
      assert %{retry: retry_ids} = Dispatcher.due(now, actor: actor, limit: 50)
      assert id in retry_ids
    end
  end

  describe "failover" do
    test "a terminal failure hops once to the fallback channel", %{actor: actor} do
      fallback = create_channel!(actor, [])
      %{id: id, now: now, alert: alert} = planned!(actor, fallback_channel_id: fallback.id)

      StubTransport.answer_with(Result.permanent_failure("http_400"))

      assert {:error, {:delivery_failed, _class}} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert [successor] =
               NotificationDelivery
               |> Ash.Query.filter(originating_delivery_id == ^id)
               |> Ash.read!(actor: actor)

      assert successor.channel_id == fallback.id
      assert successor.state == :pending
      assert successor.alert_id == alert.id
      assert successor.alert_snapshot["id"] == alert.id
    end

    test "the successor never fails over again", %{actor: actor} do
      fallback = create_channel!(actor, fallback_channel_id: nil)
      %{id: id, now: now} = planned!(actor, fallback_channel_id: fallback.id)

      StubTransport.answer_with(Result.permanent_failure("http_400"))

      assert {:error, _reason} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert [successor] =
               NotificationDelivery
               |> Ash.Query.filter(originating_delivery_id == ^id)
               |> Ash.read!(actor: actor)

      assert {:error, _reason} =
               Dispatcher.deliver(successor.id, actor: actor, now: now, transport: StubTransport)

      # Exactly one hop (design D4). Without the bound, a fallback chain that
      # loops back would page forever.
      assert NotificationDelivery
             |> Ash.Query.filter(originating_delivery_id == ^successor.id)
             |> Ash.read!(actor: actor) == []
    end

    test "a fail_closed channel never fails over", %{actor: actor} do
      fallback = create_channel!(actor, [])

      %{id: id, now: now} =
        planned!(actor, fallback_channel_id: fallback.id, fail_closed: true)

      StubTransport.answer_with(Result.permanent_failure("http_400"))

      assert {:error, _reason} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert NotificationDelivery
             |> Ash.Query.filter(originating_delivery_id == ^id)
             |> Ash.read!(actor: actor) == []
    end

    test "the failed origin and successor are one atomic write", %{actor: actor} do
      fallback = create_channel!(actor, [])
      %{id: id, now: now} = planned!(actor, fallback_channel_id: fallback.id)

      StubTransport.answer_with(Result.permanent_failure("http_400"))

      fail_create = fn :record_dispatch, _attrs, _actor -> {:error, :write_failed} end

      assert {:error, {:failover_persistence_failed, :write_failed}} =
               Dispatcher.deliver(id,
                 actor: actor,
                 now: now,
                 transport: StubTransport,
                 create_failover_delivery: fail_create
               )

      # The pre-fix order committed :failed and then discarded the successor
      # write error, making the notification permanently unreachable. Rolling
      # both writes back leaves this transport attempt recoverable by the
      # dispatching-stall scan.
      dispatching = reload!(id, actor)
      assert dispatching.state == :dispatching
      assert %DateTime{} = dispatching.started_at

      assert %{settled: settled_ids} =
               Dispatcher.reconcile(DateTime.shift(dispatching.started_at, second: 301),
                 actor: actor,
                 limit: 50,
                 stall_seconds: 300
               )

      assert id in settled_ids
      assert reload!(id, actor).state == :pending

      assert NotificationDelivery
             |> Ash.Query.filter(originating_delivery_id == ^id)
             |> Ash.read!(actor: actor) == []
    end
  end

  describe "unprocessable deliveries" do
    test "an unknown delivery id is an error", %{actor: actor} do
      assert {:error, :delivery_not_found} =
               Dispatcher.deliver(Ash.UUIDv7.generate(), actor: actor)
    end

    test "a deleted channel terminalizes its pending delivery", %{actor: actor} do
      %{id: id, now: now, channel: channel} = planned!(actor)

      Ash.destroy!(channel, actor: actor)

      assert {:error, {:delivery_failed, "channel_not_found"}} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      delivery = reload!(id, actor)
      assert delivery.state == :failed
      assert delivery.error_class == "channel_not_found"
      assert StubTransport.requests() == []

      assert %{retry: retry_ids} =
               Dispatcher.due(DateTime.shift(now, day: 1), actor: actor, limit: 50)

      refute id in retry_ids
    end
  end

  describe "channel credentials" do
    test "an externally held credential resolves through a grant bound to the channel", %{
      actor: actor
    } do
      secret = external_secret!(actor, "external-token-sentinel")

      %{id: id, now: now, channel: channel} =
        planned!(actor,
          provider_config_schema: %{
            "properties" => %{"token_secret_ref" => %{"type" => "string", "secretRef" => true}}
          },
          secret_refs: %{"token_secret_ref" => SecretRefs.network_credential_ref(secret.id)}
        )

      assert {:ok, :sent} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert [request] = StubTransport.requests()
      assert request.secrets["token"] == "external-token-sentinel"

      assert {:ok, [grant]} =
               CredentialBrokerGrant.list_for_consumer(:northbound_action, channel.id,
                 actor: actor
               )

      assert grant.secret_id == secret.id
      assert grant.purpose == "notification_delivery"
      assert grant.resolution_location == :control_plane
      assert grant.target_kind == "notification_channel"
      assert grant.target_id == channel.id
    end
  end

  describe "rendered device and rule context" do
    test "discord embed renders device name and alert rule name from the loaded device and rule",
         %{actor: actor} do
      device =
        create_device!(actor,
          name: "switch-alpha",
          hostname: "switch-alpha.example.test",
          ip: "192.0.2.10"
        )

      rule_name = "packet-loss-alert-#{System.unique_integer([:positive])}"
      rule = create_rule!(actor, rule_name)

      %{id: id, now: now} =
        planned_for_discord!(actor,
          device_uid: device.uid,
          metadata: %{"alert_class" => "device_down", "incident_rule_id" => rule.id}
        )

      assert {:ok, :sent} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert [request] = StubTransport.requests()
      assert [%{"description" => description}] = request.payload["embeds"]
      assert description =~ "**Device:** switch-alpha (192.0.2.10)"
      assert description =~ "**Rule:** #{rule_name}"
      assert request.metadata["template_context"]["device"]["name"] == "switch-alpha"
      assert request.metadata["template_context"]["alert"]["rule_name"] == rule_name
    end

    test "falls back to device hostname and fills rule name from live rule for pre-existing snapshots",
         %{actor: actor} do
      device =
        create_device!(actor,
          name: "",
          hostname: "router-beta.example.test",
          ip: "192.0.2.20"
        )

      rule_name = "cpu-saturation-alert-#{System.unique_integer([:positive])}"
      rule = create_rule!(actor, rule_name)

      %{id: id, now: now} =
        planned_for_discord!(actor,
          device_uid: device.uid,
          metadata: %{"alert_class" => "device_down", "incident_rule_id" => rule.id}
        )

      # Simulate a delivery row queued before `alert_snapshot` stored `rule_name`.
      delivery = reload!(id, actor)
      legacy_snapshot = Map.delete(delivery.alert_snapshot, "rule_name")

      {1, nil} =
        Repo.update_all(
          from(d in NotificationDelivery, where: d.id == ^id),
          set: [alert_snapshot: legacy_snapshot]
        )

      assert {:ok, :sent} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert [request] = StubTransport.requests()
      assert [%{"description" => description}] = request.payload["embeds"]
      assert description =~ "**Device:** router-beta.example.test (192.0.2.20)"
      assert description =~ "**Rule:** #{rule_name}"
      assert request.metadata["template_context"]["device"]["name"] == "router-beta.example.test"
      assert request.metadata["template_context"]["alert"]["rule_name"] == rule_name
      assert request.alert_snapshot["rule_name"] == rule_name
    end

    test "fills rule name from snapshot metadata when a pre-existing delivery's alert is gone",
         %{actor: actor} do
      %{id: id, now: now} =
        planned_for_discord!(actor,
          metadata: %{
            "alert_class" => "device_down",
            "incident_diagnostics" => %{"rule_name" => "link-errors-alert"}
          }
        )

      delivery = reload!(id, actor)
      legacy_snapshot = Map.delete(delivery.alert_snapshot, "rule_name")

      {1, nil} =
        Repo.update_all(
          from(d in NotificationDelivery, where: d.id == ^id),
          set: [alert_snapshot: legacy_snapshot]
        )

      assert {:ok, :sent} =
               Dispatcher.deliver(id,
                 actor: actor,
                 now: now,
                 transport: StubTransport,
                 load_delivery_alert: fn _delivery, _actor -> {:ok, nil} end
               )

      assert [request] = StubTransport.requests()
      assert [%{"description" => description}] = request.payload["embeds"]
      assert description =~ "**Rule:** link-errors-alert"
      assert request.alert_snapshot["rule_name"] == "link-errors-alert"
    end

    test "keeps device name unset when both name and hostname are blank", %{actor: actor} do
      device = create_device!(actor, name: "   ", hostname: nil, ip: "192.0.2.30")

      %{id: id, now: now} = planned_for_discord!(actor, device_uid: device.uid)

      assert {:ok, :sent} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert [request] = StubTransport.requests()
      assert [%{"description" => description}] = request.payload["embeds"]
      assert description =~ "**Device:** unknown (192.0.2.30)"
      assert is_nil(request.metadata["template_context"]["device"]["name"])
    end
  end

  # --- fixtures -------------------------------------------------------------

  defp planned!(actor, channel_opts \\ []) do
    channel = create_channel!(actor, channel_opts)
    policy = create_policy!(actor)
    step = create_step!(actor, policy)
    attach!(actor, step, channel)
    create_route!(actor, policy)

    alert = create_alert!(actor)
    now = DateTime.shift(alert.triggered_at, second: 1)

    assert {:ok, %{planned: [id]}} = Dispatcher.route(alert.id, :fire, actor: actor, now: now)

    %{id: id, alert: alert, channel: channel, now: now}
  end

  defp reload!(id, actor) do
    NotificationDelivery
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one!(actor: actor)
  end

  defp planned_for_discord!(actor, alert_attrs) do
    provider =
      NotificationProvider
      |> Ash.Changeset.for_create(
        :create,
        %{
          provider_key: "discord-#{System.unique_integer([:positive])}",
          provider_type: :native,
          display_name: "Test Discord",
          capabilities: [:send, :test],
          supported_routes: [:control_plane],
          payload_formats: [:discord_embed],
          config_schema: %{},
          implementation_module: "ServiceRadar.Notifications.Transports.Discord"
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)
      |> Ash.Changeset.for_update(:activate, %{}, actor: actor)
      |> Ash.update!(actor: actor)

    seed_discord_template!(actor, provider.provider_key)

    channel =
      NotificationChannel
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "discord-channel-#{System.unique_integer([:positive])}",
          provider_id: provider.id,
          config: %{}
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    policy = create_policy!(actor)
    step = create_step!(actor, policy)
    attach!(actor, step, channel)
    create_route!(actor, policy)

    alert = create_alert!(actor, alert_attrs)
    now = DateTime.shift(alert.triggered_at, second: 1)

    assert {:ok, %{planned: [id]}} = Dispatcher.route(alert.id, :fire, actor: actor, now: now)

    %{id: id, alert: alert, channel: channel, now: now}
  end

  defp seed_discord_template!(actor, provider_key) do
    template =
      Enum.find(TemplateSeeder.default_templates(), &(&1.payload_format == :discord_embed))

    attrs =
      template
      |> Map.put(
        :template_fingerprint,
        SeedFingerprint.fingerprint(template, TemplateSeeder.managed_fields())
      )
      |> Map.put(:provider_key, provider_key)

    NotificationTemplate
    |> Ash.Changeset.for_create(:create_managed, attrs, actor: actor)
    |> Ash.create!(actor: actor)
  end

  defp create_device!(actor, attrs) do
    unique = System.unique_integer([:positive])

    Device
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{uid: "sr:test-device-#{unique}", partition: "test-partition-#{unique}"},
        Map.new(attrs)
      ),
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp create_rule!(actor, name) do
    StatefulAlertRule
    |> Ash.Changeset.for_create(:create, %{name: name}, actor: actor)
    |> Ash.create!(actor: actor)
  end

  defp create_alert!(actor, extra \\ []) do
    Alert
    |> Ash.Changeset.for_create(
      :trigger,
      Map.merge(
        %{
          title: "Device unreachable #{System.unique_integer([:positive])}",
          description: "ICMP failed three times",
          severity: :critical,
          source_type: :device
        },
        Map.new(extra)
      ),
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  # Providers are born `:draft`, and `Suppression` withholds a dispatch to a
  # channel whose provider is not `:active` with `:channel_disabled`. Activating
  # is therefore part of a usable fixture, not boilerplate: without it every
  # test here would assert against suppression rather than against delivery.
  defp create_provider!(actor, config_schema \\ %{}) do
    NotificationProvider
    |> Ash.Changeset.for_create(
      :create,
      %{
        provider_key: "webhook-#{System.unique_integer([:positive])}",
        provider_type: :native,
        display_name: "Test webhook",
        capabilities: [:send, :test],
        supported_routes: [:control_plane],
        payload_formats: [:json],
        config_schema: config_schema,
        implementation_module: "ServiceRadar.Notifications.Transports.GenericWebhook"
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
    |> Ash.Changeset.for_update(:activate, %{}, actor: actor)
    |> Ash.update!(actor: actor)
  end

  defp create_channel!(actor, opts) do
    {config_schema, opts} = Keyword.pop(opts, :provider_config_schema, %{})
    provider = create_provider!(actor, config_schema)

    attrs =
      opts
      |> Map.new()
      |> Map.merge(%{
        name: "channel-#{System.unique_integer([:positive])}",
        provider_id: provider.id,
        config: %{}
      })

    NotificationChannel
    |> Ash.Changeset.for_create(:create, attrs, actor: actor)
    |> Ash.create!(actor: actor)
  end

  defp external_secret!(actor, value) do
    unique = System.unique_integer([:positive])

    provider =
      %{
        name: "notification-external-#{unique}",
        provider_type: :stub,
        resolution_locations: [:control_plane]
      }
      |> CredentialSecretProvider.create_provider!(actor: actor)
      |> Ash.Changeset.for_update(:enable, %{}, actor: actor)
      |> Ash.update!(actor: actor)

    NetworkCredentialSecret.create_secret!(
      %{
        name: "notification-external-secret-#{unique}",
        provider: "stub",
        credential_kind: :api_token,
        source_type: :external_reference,
        secret_provider_id: provider.id,
        external_secret_ref: "secret/data/notifications/#{unique}",
        metadata: %{"stub_secret_value" => value}
      },
      actor: actor
    )
  end

  defp create_policy!(actor, extra \\ %{}) do
    attrs = Map.merge(%{name: "policy-#{System.unique_integer([:positive])}"}, extra)

    NotificationEscalationPolicy
    |> Ash.Changeset.for_create(:create, attrs, actor: actor)
    |> Ash.create!(actor: actor)
  end

  defp create_step!(actor, policy) do
    NotificationEscalationStep
    |> Ash.Changeset.for_create(
      :create,
      %{policy_id: policy.id, step_number: 1, delay_seconds: 0, condition: :always},
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp attach!(actor, step, channel) do
    NotificationEscalationStepChannel
    |> Ash.Changeset.for_create(:attach, %{step_id: step.id, channel_id: channel.id},
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp create_route!(actor, policy, extra \\ %{}) do
    attrs =
      Map.merge(
        %{
          name: "route-#{System.unique_integer([:positive])}",
          escalation_policy_id: policy.id,
          match_expression: %{}
        },
        extra
      )

    NotificationRoute
    |> Ash.Changeset.for_create(:create, attrs, actor: actor)
    |> Ash.create!(actor: actor)
  end

  describe "HTML alert inline chart and syslog context enrichment" do
    test "fetches the latest 60 observations for the exact indexed metric series without interleaving other interfaces",
         %{actor: actor} do
      device_uid = "rtr-chart-#{System.unique_integer([:positive])}.example.net"
      anchor = ~U[2026-11-01 12:00:00Z]

      # Insert 75 samples for ifindex:7 (values 1..75) and an interleaved series for ifindex:8 (9999)
      for idx <- 1..75 do
        ts = DateTime.shift(anchor, second: -((75 - idx) * 30))

        Repo.query!(
          """
          INSERT INTO platform.timeseries_metrics
            (timestamp, gateway_id, agent_id, metric_name, metric_type, device_id, value, unit, series_key, metadata)
          VALUES
            ($1, 'gw-1', 'agent-1', 'ifHCInOctets::ifindex:7', 'snmp', $2, $3, 'octets', 'sk-if7', '{}'::jsonb),
            ($1, 'gw-1', 'agent-1', 'ifHCInOctets::ifindex:8', 'snmp', $2, 9999.0, 'octets', 'sk-if8', '{}'::jsonb)
          """,
          [ts, device_uid, idx * 1.0]
        )
      end

      %{id: id, now: now} =
        planned_for_html!(
          actor,
          %{},
          %{
            title: "Interface breach",
            source_type: :device,
            device_uid: device_uid,
            metric_name: "ifHCInOctets::ifindex:7",
            threshold_value: 70.0,
            triggered_at: anchor
          }
        )

      assert {:ok, :sent} =
               Dispatcher.deliver(id, actor: actor, now: now, transport: StubTransport)

      assert [request] = StubTransport.requests()
      html = request.payload["html"]

      assert html =~ "serviceradar-metric-chart"
      assert html =~ "latest: 75.00"
      assert html =~ "threshold 70.00"
      refute html =~ "9999.00"
      refute html =~ "serviceradar-syslog-context"
    end

    test "discloses syslog context only for opt-in channels on log/syslog alerts with at least one matching log line",
         %{actor: actor} do
      device_uid = "rtr-syslog-#{System.unique_integer([:positive])}.example.net"
      anchor = ~U[2026-11-01 12:30:00Z]

      Repo.query!(
        """
        INSERT INTO platform.logs (timestamp, body, attributes, resource_attributes)
        VALUES
          ($1, 'Secret internal auth token debug line', $3, '{}'::jsonb),
          ($2, 'BGP reset on peer 198.51.100.1', $3, '{}'::jsonb)
        """,
        [
          DateTime.shift(anchor, second: -20),
          DateTime.shift(anchor, second: -5),
          %{"device_uid" => device_uid}
        ]
      )

      # 1. Default HTML channel on metric alert -> ZERO logs disclosed
      %{id: id_default, now: now1} =
        planned_for_html!(
          actor,
          %{},
          %{
            title: "BGP reset",
            source_type: :device,
            device_uid: device_uid,
            triggered_at: anchor
          }
        )

      assert {:ok, :sent} =
               Dispatcher.deliver(id_default, actor: actor, now: now1, transport: StubTransport)

      [req1] = StubTransport.requests()
      refute req1.payload["html"] =~ "serviceradar-syslog-context"
      refute req1.payload["html"] =~ "Secret internal auth"

      # 2. Opt-in channel on device/metric alert -> STILL zero logs disclosed
      Process.delete(:stub_requests)

      %{id: id_metric_optin, now: now2} =
        planned_for_html!(
          actor,
          %{"include_syslog_context" => true},
          %{
            title: "BGP reset",
            source_type: :device,
            device_uid: device_uid,
            triggered_at: anchor
          }
        )

      assert {:ok, :sent} =
               Dispatcher.deliver(id_metric_optin,
                 actor: actor,
                 now: now2,
                 transport: StubTransport
               )

      [req2] = StubTransport.requests()
      refute req2.payload["html"] =~ "serviceradar-syslog-context"

      # 3. Opt-in channel on syslog/event alert with NO matching line -> ZERO unrelated logs disclosed
      Process.delete(:stub_requests)

      %{id: id_unmatched, now: now3} =
        planned_for_html!(
          actor,
          %{"include_syslog_context" => true},
          %{
            title: "Unmatched OSPF flap",
            source_type: :event,
            device_uid: device_uid,
            metadata: %{"alert_class" => "syslog"},
            triggered_at: anchor
          }
        )

      assert {:ok, :sent} =
               Dispatcher.deliver(id_unmatched, actor: actor, now: now3, transport: StubTransport)

      [req3] = StubTransport.requests()
      refute req3.payload["html"] =~ "serviceradar-syslog-context"
      refute req3.payload["html"] =~ "Secret internal auth"

      # 4. Opt-in channel on syslog/event alert WITH matching line -> highlighted match context rendered
      Process.delete(:stub_requests)

      %{id: id_matched, now: now4} =
        planned_for_html!(
          actor,
          %{"include_syslog_context" => true},
          %{
            title: "BGP reset",
            source_type: :event,
            device_uid: device_uid,
            metadata: %{"alert_class" => "syslog"},
            triggered_at: anchor
          }
        )

      assert {:ok, :sent} =
               Dispatcher.deliver(id_matched, actor: actor, now: now4, transport: StubTransport)

      [req4] = StubTransport.requests()
      assert req4.payload["html"] =~ "serviceradar-syslog-context"
      assert req4.payload["html"] =~ "BGP reset on peer 198.51.100.1"
    end
  end

  defp planned_for_html!(actor, channel_config, alert_attrs) do
    provider =
      NotificationProvider
      |> Ash.Changeset.for_create(
        :create,
        %{
          provider_key: "email-html-#{System.unique_integer([:positive])}",
          provider_type: :native,
          display_name: "Test HTML Email",
          capabilities: [:send, :test],
          supported_routes: [:control_plane],
          payload_formats: [:html],
          config_schema: %{},
          implementation_module: "ServiceRadar.Notifications.Transports.Email"
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)
      |> Ash.Changeset.for_update(:activate, %{}, actor: actor)
      |> Ash.update!(actor: actor)

    template =
      Enum.find(TemplateSeeder.default_templates(), &(&1.payload_format == :html))

    attrs =
      template
      |> Map.put(
        :template_fingerprint,
        SeedFingerprint.fingerprint(template, TemplateSeeder.managed_fields())
      )
      |> Map.put(:provider_key, provider.provider_key)

    NotificationTemplate
    |> Ash.Changeset.for_create(:create_managed, attrs, actor: actor)
    |> Ash.create!(actor: actor)

    channel =
      NotificationChannel
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "html-channel-#{System.unique_integer([:positive])}",
          provider_id: provider.id,
          config: channel_config
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    policy = create_policy!(actor)
    step = create_step!(actor, policy)
    attach!(actor, step, channel)
    create_route!(actor, policy)

    alert = create_alert!(actor, alert_attrs)
    now = DateTime.shift(alert.triggered_at, second: 1)

    assert {:ok, %{planned: [id]}} = Dispatcher.route(alert.id, :fire, actor: actor, now: now)

    %{id: id, alert: alert, channel: channel, now: now}
  end
end
