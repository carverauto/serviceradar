defmodule ServiceRadar.Inventory.MergeAuditCacheInvalidationTest do
  use ExUnit.Case, async: false

  alias Ash.Notifier.Notification
  alias ServiceRadar.EventWriter.DeviceCorrelationCache
  alias ServiceRadar.Identity.IdentityCache
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Inventory.MergeAudit
  alias ServiceRadar.Inventory.MergeAuditNotifier

  @from_id "sr:merge-src-001"
  @to_id "sr:merge-dst-002"
  @other_id "sr:unrelated-003"
  @from_ip "192.0.2.10"
  @alias_ip "192.0.2.11"
  @other_ip "192.0.2.99"

  test "MergeAudit declares MergeAuditNotifier and degrades safely without PubSub" do
    assert MergeAuditNotifier in Ash.Resource.Info.notifiers(MergeAudit)

    if is_nil(Process.whereis(ServiceRadar.PubSub)) do
      assert :ok = MergeAuditNotifier.notify(create_notification(%{from_device_ip: @from_ip}))

      if is_nil(Process.whereis(IdentityCache)), do: start_supervised!(IdentityCache)

      if is_nil(Process.whereis(DeviceCorrelationCache)),
        do: start_supervised!(DeviceCorrelationCache)

      assert Process.alive?(Process.whereis(IdentityCache))
      assert Process.alive?(Process.whereis(DeviceCorrelationCache))
    end
  end

  test "MergeAuditNotifier broadcasts identity transitions for create notifications only" do
    start_pubsub_if_needed()
    :ok = Phoenix.PubSub.subscribe(ServiceRadar.PubSub, DevicePubSub.identity_transition_topic())

    event_id = Ecto.UUID.generate()

    assert :ok =
             MergeAuditNotifier.notify(
               create_notification(%{"from_device_ip" => "  #{@from_ip}  "}, event_id: event_id)
             )

    assert_receive {:identity_transition,
                    %{
                      from_device_id: @from_id,
                      to_device_id: @to_id,
                      from_device_ip: @from_ip,
                      reason: "duplicate_mac",
                      event_id: ^event_id
                    }}

    read_notification = %Notification{
      resource: MergeAudit,
      action: %{type: :read},
      data: %MergeAudit{from_device_id: @from_id, to_device_id: @to_id}
    }

    other_resource_notification = %Notification{
      resource: __MODULE__,
      action: %{type: :create},
      data: %{from_device_id: @from_id, to_device_id: @to_id}
    }

    assert :ok = MergeAuditNotifier.notify(read_notification)
    assert :ok = MergeAuditNotifier.notify(other_resource_notification)
    refute_receive {:identity_transition, _}, 50
  end

  test "identity transition published on a remote node evicts pre-merge mappings from both caches while keeping unrelated devices" do
    start_pubsub_if_needed()
    start_caches_if_needed()
    attach_telemetry([[:serviceradar, :identity, :cache, :invalidation]])
    remote = start_remote_publisher!()

    seed_caches()

    publish_from_remote_until(remote, create_notification(%{from_device_ip: @from_ip}), fn ->
      DeviceCorrelationCache.lookup(mqtt_ip_key(@from_ip)) == :miss and
        IdentityCache.get(@from_ip) == nil
    end)

    assert IdentityCache.get(@from_ip) == nil
    assert IdentityCache.get(@alias_ip) == nil
    assert IdentityCache.get(@from_id) == nil
    assert IdentityCache.get(@other_ip).canonical_device_id == @other_id

    assert DeviceCorrelationCache.lookup(ip_key(@from_ip)) == :miss
    assert DeviceCorrelationCache.lookup(hostname_key("merged.example.com")) == :miss
    assert DeviceCorrelationCache.lookup(plugin_key("ext-1")) == :miss
    assert DeviceCorrelationCache.lookup(uid_key(@from_id)) == :miss
    assert DeviceCorrelationCache.lookup(mqtt_ip_key(@from_ip)) == :miss
    assert DeviceCorrelationCache.lookup(ip_key(@other_ip)) == {:hit, @other_id}
    assert DeviceCorrelationCache.lookup(mqtt_ip_key(@other_ip)) == :negative

    assert_receive {:telemetry, [:serviceradar, :identity, :cache, :invalidation], %{count: 3},
                    %{reason: :identity_transition}}
  end

  test "remote identity transition without from_device_ip still evicts entries referencing from_device_id" do
    start_pubsub_if_needed()
    start_caches_if_needed()
    remote = start_remote_publisher!()

    IdentityCache.put(@alias_ip, identity_record(@from_id))
    IdentityCache.put(@other_ip, identity_record(@other_id))

    DeviceCorrelationCache.put(ip_key(@alias_ip), @from_id)
    DeviceCorrelationCache.put(uid_key(@from_id), nil)
    DeviceCorrelationCache.put(ip_key(@other_ip), @other_id)
    DeviceCorrelationCache.put(mqtt_ip_key(@other_ip), nil)

    publish_from_remote_until(remote, create_notification(%{}), fn ->
      DeviceCorrelationCache.lookup(uid_key(@from_id)) == :miss and
        IdentityCache.get(@alias_ip) == nil
    end)

    assert IdentityCache.get(@alias_ip) == nil
    assert IdentityCache.get(@other_ip).canonical_device_id == @other_id

    assert DeviceCorrelationCache.lookup(ip_key(@alias_ip)) == :miss
    assert DeviceCorrelationCache.lookup(uid_key(@from_id)) == :miss
    assert DeviceCorrelationCache.lookup(ip_key(@other_ip)) == {:hit, @other_id}
    assert DeviceCorrelationCache.lookup(mqtt_ip_key(@other_ip)) == :negative
  end

  test "identity transition evicts survivor-keyed negative SNMP entries while keeping hits and non-SNMP misses" do
    start_pubsub_if_needed()
    start_caches_if_needed()
    remote = start_remote_publisher!()

    survivor_snmp_key =
      DeviceCorrelationCache.cache_key(%{
        device_uid: @to_id,
        partition: "default",
        metric_name: "ifHCOutOctets",
        if_index: 20
      })

    survivor_snmp_target_key =
      DeviceCorrelationCache.cache_key(%{
        device_uid: @to_id,
        target_device_ip: @other_ip,
        partition: "default",
        metric_name: "ifHCOutOctets",
        if_index: 20
      })

    survivor_snmp_hit_key =
      DeviceCorrelationCache.cache_key(%{
        device_uid: @to_id,
        partition: "default",
        metric_name: "ifHCInOctets",
        if_index: 10
      })

    survivor_uid_miss_key = uid_key(@to_id)

    unrelated_snmp_miss_key =
      DeviceCorrelationCache.cache_key(%{
        device_uid: @other_id,
        partition: "default",
        metric_name: "ifHCOutOctets",
        if_index: 20
      })

    DeviceCorrelationCache.put(survivor_snmp_key, nil)
    DeviceCorrelationCache.put(survivor_snmp_target_key, nil)
    DeviceCorrelationCache.put(survivor_snmp_hit_key, @to_id)
    DeviceCorrelationCache.put(survivor_uid_miss_key, nil)
    DeviceCorrelationCache.put(unrelated_snmp_miss_key, nil)

    publish_from_remote_until(remote, create_notification(%{}), fn ->
      DeviceCorrelationCache.lookup(survivor_snmp_key) == :miss
    end)

    assert DeviceCorrelationCache.lookup(survivor_snmp_key) == :miss
    assert DeviceCorrelationCache.lookup(survivor_snmp_target_key) == :miss
    assert DeviceCorrelationCache.lookup(survivor_snmp_hit_key) == {:hit, @to_id}
    assert DeviceCorrelationCache.lookup(survivor_uid_miss_key) == :negative
    assert DeviceCorrelationCache.lookup(unrelated_snmp_miss_key) == :negative
  end

  defp seed_caches do
    IdentityCache.put(@from_ip, identity_record(@from_id))
    IdentityCache.put(@alias_ip, identity_record(@from_id))
    IdentityCache.put(@from_id, identity_record(@from_id))
    IdentityCache.put(@other_ip, identity_record(@other_id))

    DeviceCorrelationCache.put(ip_key(@from_ip), @from_id)
    DeviceCorrelationCache.put(hostname_key("merged.example.com"), @from_id)
    DeviceCorrelationCache.put(plugin_key("ext-1"), @from_id)
    DeviceCorrelationCache.put(uid_key(@from_id), nil)
    DeviceCorrelationCache.put(ip_key(@other_ip), @other_id)
    DeviceCorrelationCache.put(mqtt_ip_key(@from_ip), nil)
    DeviceCorrelationCache.put(mqtt_ip_key(@other_ip), nil)

    # Confirm pre-merge entries are served before the transition event arrives.
    assert IdentityCache.get(@from_ip).canonical_device_id == @from_id
    assert IdentityCache.get(@alias_ip).canonical_device_id == @from_id
    assert DeviceCorrelationCache.lookup(ip_key(@from_ip)) == {:hit, @from_id}
    assert DeviceCorrelationCache.lookup(mqtt_ip_key(@from_ip)) == :negative
  end

  defp start_pubsub_if_needed do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    if is_nil(Process.whereis(ServiceRadar.PubSub)) do
      start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    end
  end

  defp start_caches_if_needed do
    if is_nil(Process.whereis(IdentityCache)), do: start_supervised!(IdentityCache)

    if is_nil(Process.whereis(DeviceCorrelationCache)),
      do: start_supervised!(DeviceCorrelationCache)

    IdentityCache.clear()
    DeviceCorrelationCache.clear()

    on_exit(fn ->
      IdentityCache.clear()
      DeviceCorrelationCache.clear()
    end)
  end

  defp start_remote_publisher! do
    ensure_distribution!()
    name = String.to_atom("merge_audit_peer_#{System.unique_integer([:positive])}")

    {:ok, peer, node} =
      :peer.start_link(%{
        name: name,
        args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
      })

    on_exit(fn -> stop_peer(peer) end)
    assert :ok = :erpc.call(node, :code, :add_paths, [:code.get_path()])
    assert {:ok, _apps} = :erpc.call(node, Application, :ensure_all_started, [:phoenix_pubsub])

    assert {:ok, _pid} =
             :erpc.call(node, :supervisor, :start_child, [
               :kernel_safe_sup,
               Phoenix.PubSub.child_spec(name: ServiceRadar.PubSub)
             ])

    assert node in Node.list()
    node
  end

  defp publish_from_remote_until(node, notification, delivered?, attempts \\ 50)

  defp publish_from_remote_until(_node, _notification, _delivered?, 0),
    do: flunk("identity transition published on the remote node never reached the local caches")

  defp publish_from_remote_until(node, notification, delivered?, attempts) do
    assert :ok = :erpc.call(node, MergeAuditNotifier, :notify, [notification])
    Process.sleep(20)
    sync_caches()

    if !delivered?.(),
      do: publish_from_remote_until(node, notification, delivered?, attempts - 1)
  end

  defp ensure_distribution! do
    if !Node.alive?() do
      case System.cmd("epmd", ["-daemon"]) do
        {_output, 0} -> :ok
        {output, code} -> flunk("failed to start epmd (#{code}): #{output}")
      end

      assert {:ok, _pid} = :net_kernel.start([:merge_audit_cache_invalidation, :shortnames])
      Node.set_cookie(:merge_audit_cache_invalidation_test)
    end
  end

  defp stop_peer(peer) do
    if Process.alive?(peer), do: :peer.stop(peer)
  catch
    :exit, _reason -> :ok
  end

  defp sync_caches do
    _ = :sys.get_state(IdentityCache)
    _ = :sys.get_state(DeviceCorrelationCache)
  end

  defp create_notification(details, opts \\ []) do
    %Notification{
      resource: MergeAudit,
      action: %{type: :create},
      data: %MergeAudit{
        event_id: Keyword.get(opts, :event_id, Ecto.UUID.generate()),
        from_device_id: @from_id,
        to_device_id: @to_id,
        reason: "duplicate_mac",
        source: "identity_reconciler",
        details: details
      }
    }
  end

  defp identity_record(canonical_id) do
    %{
      canonical_device_id: canonical_id,
      partition: "default",
      metadata_hash: nil,
      attributes: %{},
      updated_at: DateTime.utc_now()
    }
  end

  defp ip_key(ip), do: DeviceCorrelationCache.cache_key(%{ip: ip, partition: "default"})

  defp hostname_key(hostname),
    do: DeviceCorrelationCache.cache_key(%{hostname: hostname, partition: "default"})

  defp uid_key(uid), do: DeviceCorrelationCache.cache_key(%{device_uid: uid})

  defp mqtt_ip_key(ip), do: {:plugin_device_attribution_identity, {:ip, ip}}

  defp plugin_key(ext_id), do: {:plugin_device_attribution_ref, {"synthetic", ext_id}}

  defp attach_telemetry(events) do
    test_pid = self()
    handler_id = "merge-audit-cache-invalidation-test-\#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler_id,
        events,
        fn event, measurements, metadata, _config ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end
end
