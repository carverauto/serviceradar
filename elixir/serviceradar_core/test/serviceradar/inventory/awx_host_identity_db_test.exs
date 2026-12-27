defmodule ServiceRadar.Inventory.AwxHostIdentityDbTest do
  @moduledoc """
  D15 AWX admission contract (partition-scoped, fail-closed):
  - An address (including a Proxmox guest's address) or host name never attaches an AWX
    observation; it can only record an `active_ip_conflict` and, for an AWX-reported address
    held by another eligible endpoint with an agreeing first DNS label, an `awx_host_name`
    decision.
  - Only a controller-scoped primary (`awx:v2:<controller>:host:<id>`) or an admissible
    universally administered unicast MAC (`SourceCorroboration.hardware_macs/1`) attaches or
    admits an AWX observation.
  """
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.AwxMembershipReconciler
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceDiscoveryIngestor
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.Deduplication
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.IntegrationIdentity
  alias ServiceRadar.Inventory.ProxmoxEnrichmentIngestor
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Repo

  @moduletag :integration

  @proxmox_cluster "cluster01"
  @proxmox_node "pve01"

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok,
     actor: SystemActor.system(:awx_host_identity_db_test),
     suffix: System.unique_integer([:positive])}
  end

  test "a short AWX host name does not merge into the agent-managed device holding its address under the FQDN",
       %{actor: actor, suffix: suffix} do
    ip = test_ip()

    agent_uid =
      create_device!(actor, %{
        ip: ip,
        hostname: "host#{suffix}.example.com",
        agent_id: "agent-#{suffix}",
        discovery_sources: ["agent", "sysmon"],
        is_managed: true
      })

    register_mac!(actor, agent_uid, mac(suffix, 1))
    {awx_uid, integration_id} = create_awx_record!(actor, suffix)

    ingest_awx_host!(actor, integration_id, "HOST#{suffix}", ip)

    assert_not_merged(awx_uid, agent_uid)
    assert integration_owner(integration_id) == awx_uid
    assert agent_id(agent_uid) == "agent-#{suffix}"
    assert device_ip(agent_uid) == ip
    assert is_nil(device_ip(awx_uid))
    assert device_metadata(awx_uid)["awx"]["ansible_host"] == ip
    assert hostname_decisions(awx_uid, agent_uid, "awx_host_name") != []
  end

  test "an AWX host does not merge into the MAC-anchored swept device sharing only address and host name",
       %{actor: actor, suffix: suffix} do
    ip = test_ip()

    swept_uid =
      create_device!(actor, %{
        ip: ip,
        mac: mac(suffix, 1),
        hostname: "host#{suffix}",
        discovery_sources: ["sweep", "mapper"]
      })

    register_mac!(actor, swept_uid, mac(suffix, 1))
    {awx_uid, integration_id} = create_awx_record!(actor, suffix)

    ingest_awx_host!(actor, integration_id, "host#{suffix}", ip)

    assert_not_merged(awx_uid, swept_uid)
    assert integration_owner(integration_id) == awx_uid
    assert device_ip(swept_uid) == ip
    assert is_nil(device_ip(awx_uid))
    assert hostname_decisions(awx_uid, swept_uid, "awx_host_name") != []
  end

  test "an AWX host does not claim an agent-managed device that holds its address under another name",
       %{actor: actor, suffix: suffix} do
    ip = test_ip()

    agent_uid =
      create_device!(actor, %{
        ip: ip,
        hostname: "other#{suffix}.example.com",
        agent_id: "agent-#{suffix}",
        discovery_sources: ["agent", "sysmon"],
        is_managed: true
      })

    {awx_uid, integration_id} = create_awx_record!(actor, suffix)

    ingest_awx_host!(actor, integration_id, "host#{suffix}", ip)

    assert_not_merged(awx_uid, agent_uid)
  end

  test "an AWX host does not merge into a device that shares only its host name",
       %{actor: actor, suffix: suffix} do
    agent_uid =
      create_device!(actor, %{
        ip: test_ip(),
        hostname: "host#{suffix}.example.com",
        agent_id: "agent-#{suffix}",
        discovery_sources: ["agent", "sysmon"],
        is_managed: true
      })

    {awx_uid, integration_id} = create_awx_record!(actor, suffix)

    ingest_awx_host!(actor, integration_id, "host#{suffix}", test_ip("198.51.100"))

    assert_not_merged(awx_uid, agent_uid)
  end

  test "an AWX host does not attach by address to an unanchored holder without a matching MAC",
       %{actor: actor, suffix: suffix} do
    ip = test_ip()

    holder_uid =
      create_device!(actor, %{
        ip: ip,
        hostname: "unrelated#{suffix}",
        discovery_sources: ["sweep"]
      })

    {awx_uid, integration_id} = create_awx_record!(actor, suffix)

    ingest_awx_host!(actor, integration_id, "other#{suffix}", ip, [mac(suffix, 1)])

    assert_not_merged(awx_uid, holder_uid)
    assert integration_owner(integration_id) == awx_uid
    assert device_ip(holder_uid) == ip
    assert is_nil(device_ip(awx_uid))
    assert active_ip_conflict_decisions(awx_uid, holder_uid, ip) != []
    assert hostname_decisions(awx_uid, holder_uid, "awx_host_name") == []
  end

  test "an overlapping MAC stored only on the device row is recorded as a MAC match",
       %{actor: actor, suffix: suffix} do
    ip = test_ip()
    colon_mac = mac(suffix, 1)

    holder_uid =
      create_device!(actor, %{
        ip: ip,
        hostname: "unrelated#{suffix}",
        discovery_sources: ["sweep"]
      })

    Repo.query!(
      "UPDATE platform.ocsf_devices SET mac = $1 WHERE uid = $2",
      [colon_mac, holder_uid]
    )

    {awx_uid, integration_id} = create_awx_record!(actor, suffix)

    ingest_awx_host!(actor, integration_id, "other#{suffix}", ip, [colon_mac])

    assert live?(holder_uid)
    refute live?(awx_uid)
    assert integration_owner(integration_id) == holder_uid
    assert [["awx_host_network_match", "mac"]] = merge_audit(awx_uid, holder_uid)
  end

  test "an AWX host whose MAC an agent-managed device holds merges into that device",
       %{actor: actor, suffix: suffix} do
    agent_uid =
      create_device!(actor, %{
        ip: test_ip(),
        hostname: "agentbox#{suffix}.example.com",
        agent_id: "agent-#{suffix}",
        discovery_sources: ["agent", "sysmon"],
        is_managed: true
      })

    register_mac!(actor, agent_uid, mac(suffix, 1))
    {awx_uid, integration_id} = create_awx_record!(actor, suffix)

    ingest_awx_host!(actor, integration_id, "host#{suffix}", nil, [mac(suffix, 1)])

    assert live?(agent_uid)
    refute live?(awx_uid)
    assert integration_owner(integration_id) == agent_uid
    assert agent_id(agent_uid) == "agent-#{suffix}"
    assert [["awx_host_network_match", "mac"]] = merge_audit(awx_uid, agent_uid)
  end

  for agent_managed? <- [false, true] do
    holder = if agent_managed?, do: "an agent-managed", else: "a swept"

    test "a MAC contradiction refuses #{holder} holder although address and host name agree",
         %{actor: actor, suffix: suffix} do
      ip = test_ip()

      holder_attrs =
        if unquote(agent_managed?) do
          %{
            hostname: "host#{suffix}.example.com",
            agent_id: "agent-#{suffix}",
            discovery_sources: ["agent", "sysmon"],
            is_managed: true
          }
        else
          %{hostname: "host#{suffix}", discovery_sources: ["sweep", "mapper"]}
        end

      holder_uid = create_device!(actor, Map.merge(holder_attrs, %{ip: ip, mac: mac(suffix, 1)}))

      register_mac!(actor, holder_uid, mac(suffix, 1))
      {awx_uid, integration_id} = create_awx_record!(actor, suffix)

      ingest_awx_host!(actor, integration_id, "host#{suffix}", ip, [mac(suffix, 2)])

      assert_not_merged(awx_uid, holder_uid)
    end
  end

  test "a shared locally administered MAC does not hide a universally administered contradiction",
       %{actor: actor, suffix: suffix} do
    ip = test_ip()

    holder_uid =
      create_device!(actor, %{
        ip: ip,
        hostname: "host#{suffix}",
        mac: mac(suffix, 1),
        discovery_sources: ["sweep", "mapper"]
      })

    # Both machines carry the fixed veth MAC a CNI gives every node, plus their own NIC.
    register_mac!(actor, holder_uid, "EE:EE:EE:EE:EE:EE")
    register_mac!(actor, holder_uid, mac(suffix, 1))
    {awx_uid, integration_id} = create_awx_record!(actor, suffix)

    ingest_awx_host!(actor, integration_id, "host#{suffix}", ip, [
      "EE:EE:EE:EE:EE:EE",
      mac(suffix, 2)
    ])

    assert_not_merged(awx_uid, holder_uid)
  end

  test "a shared locally administered MAC does not corroborate an AWX host's match",
       %{actor: actor, suffix: suffix} do
    agent_uid =
      create_device!(actor, %{
        ip: test_ip(),
        hostname: "agentbox#{suffix}.example.com",
        agent_id: "agent-#{suffix}",
        discovery_sources: ["agent", "sysmon"],
        is_managed: true
      })

    # The fixed address a CNI gives every node's container veth.
    register_mac!(actor, agent_uid, "EE:EE:EE:EE:EE:EE")
    {awx_uid, integration_id} = create_awx_record!(actor, suffix)

    ingest_awx_host!(actor, integration_id, "host#{suffix}", nil, ["EE:EE:EE:EE:EE:EE"])

    assert_not_merged(awx_uid, agent_uid)
  end

  describe "Proxmox guest binding across clusters that reuse node names and VMIDs" do
    test "an AWX host is not bound to another cluster's lone guest with its node name and VMID",
         %{actor: actor, suffix: suffix} do
      vmid = vmid(suffix)

      other_guest_uid =
        ingest_proxmox_guest!(actor, vmid, [config_nic(mac(suffix, 2), "198.51.100.20")])

      {awx_uid, integration_id} = create_awx_record!(actor, suffix)

      ingest_awx_host!(actor, integration_id, "host#{suffix}", "192.0.2.10", [], vmid)

      assert_not_merged(awx_uid, other_guest_uid)
      assert integration_owner(integration_id) == awx_uid
    end

    test "an AWX host is bound to no guest when guests of two clusters both report its address",
         %{actor: actor, suffix: suffix} do
      vmid = vmid(suffix)
      guest_a = ingest_proxmox_guest!(actor, vmid, [config_nic(mac(suffix, 1), "198.51.100.10")])
      guest_b = ingest_proxmox_guest!(actor, vmid, [config_nic(mac(suffix, 2), "198.51.100.10")])
      {awx_uid, integration_id} = create_awx_record!(actor, suffix)

      ingest_awx_host!(actor, integration_id, "host#{suffix}", "198.51.100.10", [], vmid)

      assert_not_merged(awx_uid, guest_a)
      assert_not_merged(awx_uid, guest_b)
    end

    test "a locally administered MAC a guest reports binds no guest",
         %{actor: actor, suffix: suffix} do
      vmid = vmid(suffix)
      guest_a = ingest_proxmox_guest!(actor, vmid, [config_nic(mac(suffix, 1), "198.51.100.10")])

      guest_b =
        ingest_proxmox_guest!(actor, vmid, [
          config_nic(mac(suffix, 2), "198.51.100.20"),
          %{"name" => "ens19", "mac_address" => local_mac(suffix, 3), "source" => "agent"}
        ])

      {awx_uid, integration_id} = create_awx_record!(actor, suffix)

      ingest_awx_host!(
        actor,
        integration_id,
        "host#{suffix}",
        "192.0.2.10",
        [local_mac(suffix, 3)],
        vmid
      )

      assert_not_merged(awx_uid, guest_a)
      assert_not_merged(awx_uid, guest_b)
    end

    test "an AWX host does not bind a Proxmox guest by address alone",
         %{actor: actor, suffix: suffix} do
      vmid = vmid(suffix)
      guest_a = ingest_proxmox_guest!(actor, vmid, [config_nic(mac(suffix, 1), "198.51.100.10")])
      guest_b = ingest_proxmox_guest!(actor, vmid, [config_nic(mac(suffix, 2), "198.51.100.20")])
      {awx_uid, integration_id} = create_awx_record!(actor, suffix)

      ingest_awx_host!(actor, integration_id, "host#{suffix}", "198.51.100.10", [], vmid)

      assert_not_merged(awx_uid, guest_a)
      assert_not_merged(awx_uid, guest_b)
      assert integration_owner(integration_id) == awx_uid
    end

    test "an AWX host binds the guest that shares its universally administered MAC",
         %{actor: actor, suffix: suffix} do
      vmid = vmid(suffix)
      guest_a = ingest_proxmox_guest!(actor, vmid, [config_nic(mac(suffix, 1), "198.51.100.10")])
      guest_b = ingest_proxmox_guest!(actor, vmid, [config_nic(mac(suffix, 2), "198.51.100.20")])
      {awx_uid, integration_id} = create_awx_record!(actor, suffix)

      ingest_awx_host!(actor, integration_id, "host#{suffix}", nil, [mac(suffix, 1)], vmid)

      refute live?(awx_uid)
      assert integration_owner(integration_id) == guest_a
      assert [["awx_proxmox_network_match", _corroboration]] = merge_audit(awx_uid, guest_a)
      assert merge_audit(awx_uid, guest_b) == []
      assert live?(guest_b)
    end
  end

  # One Proxmox cluster, reported by its own integration, holding one node and one QEMU guest.
  # Every call reports the same cluster name, node name and the given VMID, as two clusters
  # built the same way do. Returns the guest's device.
  # Two same-named guests of different clusters, once welded into one record and since split:
  # the AWX host's integration id stayed on one record while its MAC names the other. The merge
  # guards hold the pair as different machines, so the match must not propose it; a refused
  # proposal recurs on every sync. The AWX update stays with the record holding its integration
  # id, and no other device is merged in the holder's place.
  for {case_name, distinct} <- [
        {"an operator or remediation asserted them distinct", :asserted},
        {"they hold different hypervisor guests", :guests}
      ] do
    test "an AWX host does not propose merging records #{case_name}",
         %{actor: actor, suffix: suffix} do
      {awx_uid, integration_id} = create_awx_record!(actor, suffix)

      holder_uid =
        create_device!(actor, %{
          ip: test_ip(),
          hostname: "host#{suffix}",
          discovery_sources: ["sweep"]
        })

      register_mac!(actor, holder_uid, mac(suffix, 1))
      make_distinct!(actor, unquote(distinct), awx_uid, holder_uid, suffix)

      ingest_awx_host!(actor, integration_id, "host#{suffix}", nil, [mac(suffix, 1)])

      assert_not_merged(awx_uid, holder_uid)
      assert integration_owner(integration_id) == awx_uid
      assert awx_match_blocks(awx_uid, holder_uid) == []
    end
  end

  defp make_distinct!(actor, :asserted, a, b, _suffix) do
    {:ok, _assertion} = Deduplication.assert_distinct(a, b, "test: split guests", actor)
  end

  defp make_distinct!(actor, :guests, a, b, suffix) do
    for {uid, vmid} <- [{a, vmid(suffix)}, {b, vmid(suffix) + 1}] do
      {:ok, identity} =
        IntegrationIdentity.proxmox_v3_fields(
          Ecto.UUID.generate(),
          Ecto.UUID.generate(),
          @proxmox_cluster,
          "lxc",
          vmid
        )

      register_identifier!(actor, uid, :integration_id, identity.provider_ref, "proxmox")
    end
  end

  # The blocked-merge decisions the AWX host match recorded for the pair, in either direction.
  defp awx_match_blocks(a, b) do
    Repo.query!(
      """
      SELECT reason FROM platform.identity_decisions
      WHERE decision_kind = 'guard_block' AND source = 'awx_host_network_match'
        AND device_uids @> ARRAY[$1, $2]::text[]
      """,
      [a, b]
    ).rows
  end

  describe "D15 admission decisions (Q3-Q8, partition scope, legacy keys, migration)" do
    test "Q3: unheld admissible MAC without a valid scoped primary seeds one deterministic device",
         %{actor: actor, suffix: suffix} do
      hw_mac = mac(suffix, 9)

      payload =
        awx_discovery_payload(%{
          "hostname" => "unkeyed-#{suffix}",
          "type" => "host",
          "metadata" => %{
            "mac_addresses" => [hw_mac],
            "awx" => %{"host_name" => "unkeyed-#{suffix}"}
          }
        })

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)
      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      norm_mac = String.upcase(String.replace(hw_mac, ":", ""))

      assert [[uid]] =
               Repo.query!(
                 """
                 SELECT device_id FROM platform.device_identifiers
                 WHERE identifier_type = 'mac' AND identifier_value = $1
                 """,
                 [norm_mac]
               ).rows

      assert live?(uid)

      assert Repo.query!(
               """
               SELECT 1 FROM platform.device_identifiers
               WHERE device_id = $1 AND identifier_type = 'integration_id'
                 AND identifier_value LIKE 'awx:host:%'
               """,
               [uid]
             ).rows == []
    end

    test "Q4 and Q5: address-only and LA-MAC-only AWX records without a scoped primary are skipped",
         %{actor: actor, suffix: suffix} do
      ip_only =
        awx_discovery_payload(%{
          "hostname" => "ip-only-#{suffix}",
          "ip" => test_ip(),
          "type" => "host",
          "metadata" => %{"awx" => %{"host_name" => "ip-only-#{suffix}"}}
        })

      la_only =
        awx_discovery_payload(%{
          "hostname" => "la-only-#{suffix}",
          "type" => "host",
          "metadata" => %{
            "mac_addresses" => [local_mac(suffix, 4)],
            "awx" => %{"host_name" => "la-only-#{suffix}"}
          }
        })

      assert {:settled, :no_identity_evidence, %{no_identity_evidence: 1}} =
               DeviceDiscoveryIngestor.ingest(ip_only, %{partition: "default"}, actor: actor)

      assert {:settled, :no_identity_evidence, %{no_identity_evidence: 1}} =
               DeviceDiscoveryIngestor.ingest(la_only, %{partition: "default"}, actor: actor)
    end

    test "Q6a: folded Armis and AWX updates attribute active-IP conflict to Armis regardless of order",
         %{actor: actor, suffix: suffix} do
      ip = test_ip()

      _holder =
        create_device!(actor, %{
          ip: ip,
          hostname: "holder-#{suffix}",
          discovery_sources: ["sweep"]
        })

      for {order, nic} <- [armis_first: 7, awx_first: 10] do
        hw_mac = mac(suffix, nic)
        armis_id = "armis-#{suffix}-#{order}"
        awx_id = "awx:v2:ctrl-#{suffix}-#{order}:host:#{suffix}"

        shared_uid =
          create_device!(actor, %{
            hostname: "shared-#{suffix}-#{order}",
            discovery_sources: ["armis", "awx"]
          })

        register_identifier!(actor, shared_uid, :armis_device_id, armis_id, "armis")
        register_identifier!(actor, shared_uid, :integration_id, awx_id, "awx")
        register_mac!(actor, shared_uid, hw_mac)

        armis_update = %{
          "ip" => ip,
          "mac" => hw_mac,
          "hostname" => "shared-#{suffix}-#{order}",
          "source" => "armis",
          "metadata" => %{
            "integration_type" => "armis",
            "armis_device_id" => armis_id
          }
        }

        awx_update = %{
          "ip" => ip,
          "mac" => hw_mac,
          "hostname" => "shared-#{suffix}-#{order}",
          "source" => "awx",
          "metadata" => %{
            "integration_type" => "awx",
            "integration_id" => awx_id
          }
        }

        updates =
          if order == :armis_first,
            do: [armis_update, awx_update],
            else: [awx_update, armis_update]

        assert :ok = SyncIngestor.ingest_updates(updates, actor: actor)

        assert [["armis", "armis_device_id", ^armis_id]] =
                 Repo.query!(
                   """
                   SELECT source_type, source_identifier_type, source_identifier_value
                   FROM platform.source_identity_conflicts
                   WHERE conflict_category = 'active_ip_conflict' AND device_uid = $1
                   """,
                   [shared_uid]
                 ).rows
      end
    end

    test "Q6a: an Armis claim on an address AWX was refused outranks the AWX pre-refusal",
         %{actor: actor, suffix: suffix} do
      free_ip = test_ip("198.51.100")

      cases = [{:armis_first, 19, "203.0.113"}, {:awx_first, 20, "192.0.2"}]

      for {order, nic, prefix} <- cases do
        occupied_ip = test_ip(prefix)

        holder_uid =
          create_device!(actor, %{
            ip: occupied_ip,
            hostname: "occupant-#{suffix}-#{order}",
            discovery_sources: ["sweep"]
          })

        hw_mac = mac(suffix, nic)
        armis_id = "armis-pre-#{suffix}-#{order}"
        awx_id = "awx:v2:ctrl-pre-#{suffix}-#{order}:host:#{suffix}"

        shared_uid =
          create_device!(actor, %{
            hostname: "prerefused-#{suffix}-#{order}",
            discovery_sources: ["armis", "awx"]
          })

        register_identifier!(actor, shared_uid, :armis_device_id, armis_id, "armis")
        register_identifier!(actor, shared_uid, :integration_id, awx_id, "awx")
        register_mac!(actor, shared_uid, hw_mac)

        armis_update = %{
          "ip" => occupied_ip,
          "mac" => hw_mac,
          "source" => "armis",
          "metadata" => %{"integration_type" => "armis", "armis_device_id" => armis_id}
        }

        awx_update = %{
          "ip" => free_ip,
          "mac" => hw_mac,
          "source" => "awx",
          "metadata" => %{"integration_type" => "awx", "integration_id" => awx_id},
          awx_refused_address_claims: [
            %{
              ip: occupied_ip,
              existing_device_uid: holder_uid,
              mac: hw_mac,
              source_type: "awx",
              source_id: nil,
              source_identifier_type: :integration_id,
              source_identifier_value: awx_id,
              metadata: %{}
            }
          ]
        }

        updates =
          if order == :armis_first,
            do: [armis_update, awx_update],
            else: [awx_update, armis_update]

        assert :ok = SyncIngestor.ingest_updates(updates, actor: actor)

        assert [["armis", "armis_device_id", ^armis_id, action]] =
                 Repo.query!(
                   """
                   SELECT source_type, source_identifier_type, source_identifier_value,
                          proposed_action
                   FROM platform.source_identity_conflicts
                   WHERE conflict_category = 'active_ip_conflict' AND device_uid = $1
                     AND current_ip = $2
                   """,
                   [shared_uid, occupied_ip]
                 ).rows

        [[holder_ip]] =
          Repo.query!("SELECT ip FROM platform.ocsf_devices WHERE uid = $1", [holder_uid]).rows

        expected_action =
          if holder_ip == occupied_ip,
            do: "preserve_source_identity_drop_conflicting_ip",
            else: "preserve_source_identity_release_stale_ip"

        assert action == expected_action
      end
    end

    test "Q6b: two AWX memberships on one device both stay indexed", %{
      actor: actor,
      suffix: suffix
    } do
      ctrl_a = Ecto.UUID.generate()
      ctrl_b = Ecto.UUID.generate()
      hw_mac = mac(suffix, 8)

      payload_a =
        awx_discovery_payload(%{
          "hostname" => "dual-#{suffix}",
          "type" => "host",
          "metadata" => %{
            "integration_id" => "awx:v2:#{ctrl_a}:host:11",
            "mac_addresses" => [hw_mac],
            "awx" => %{
              "controller_id" => ctrl_a,
              "inventory_id" => 1,
              "host_id" => 11,
              "host_name" => "dual-#{suffix}"
            }
          }
        })

      payload_b =
        awx_discovery_payload(%{
          "hostname" => "dual-#{suffix}",
          "type" => "host",
          "metadata" => %{
            "integration_id" => "awx:v2:#{ctrl_b}:host:22",
            "mac_addresses" => [hw_mac],
            "awx" => %{
              "controller_id" => ctrl_b,
              "inventory_id" => 2,
              "host_id" => 22,
              "host_name" => "dual-#{suffix}"
            }
          }
        })

      assert :ok =
               DeviceDiscoveryIngestor.ingest(payload_a, %{partition: "default"}, actor: actor)

      owner_a = integration_owner("awx:v2:#{ctrl_a}:host:11")

      assert :ok =
               DeviceDiscoveryIngestor.ingest(payload_b, %{partition: "default"}, actor: actor)

      assert integration_owner("awx:v2:#{ctrl_a}:host:11") == owner_a
      assert integration_owner("awx:v2:#{ctrl_b}:host:22") == owner_a
      assert live?(owner_a)

      metadata = device_metadata(owner_a)
      index = AwxMembershipReconciler.device_evidence_index([%{uid: owner_a, metadata: metadata}])
      assert index[{ctrl_a, 1, 11}] == [owner_a]
      assert index[{ctrl_b, 2, 22}] == [owner_a]
    end

    test "Q6b: two controllers reporting one MAC holder in one batch both stay indexed",
         %{actor: actor, suffix: suffix} do
      ctrl_a = Ecto.UUID.generate()
      ctrl_b = Ecto.UUID.generate()
      hw_mac = mac(suffix, 16)

      holder_uid =
        create_device!(actor, %{hostname: "shared-#{suffix}", discovery_sources: ["sweep"]})

      register_mac!(actor, holder_uid, hw_mac)

      membership = fn ctrl, inventory_id, host_id ->
        %{
          "integration_id" => "awx:v2:#{ctrl}:host:#{host_id}",
          "mac_addresses" => [hw_mac],
          "awx" => %{
            "controller_id" => ctrl,
            "inventory_id" => inventory_id,
            "host_id" => host_id,
            "host_name" => "shared-#{suffix}"
          }
        }
      end

      payload = awx_batch_payload([membership.(ctrl_a, 1, 11), membership.(ctrl_b, 2, 22)])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      assert integration_owner("awx:v2:#{ctrl_a}:host:11") == holder_uid
      assert integration_owner("awx:v2:#{ctrl_b}:host:22") == holder_uid

      metadata = device_metadata(holder_uid)

      index =
        AwxMembershipReconciler.device_evidence_index([%{uid: holder_uid, metadata: metadata}])

      assert index[{ctrl_a, 1, 11}] == [holder_uid]
      assert index[{ctrl_b, 2, 22}] == [holder_uid]
    end

    test "Q7: owner plus agent-managed guest-NIC MAC holder refuses merge and clears incoming MACs",
         %{actor: actor, suffix: suffix} do
      vmid = vmid(suffix)
      hw_mac = mac(suffix, 5)
      guest_uid = ingest_proxmox_guest!(actor, vmid, [config_nic(hw_mac, "198.51.100.30")])

      Repo.query!(
        "UPDATE platform.ocsf_devices SET agent_id = $1, discovery_sources = ARRAY['agent', 'proxmox'] WHERE uid = $2",
        ["agent-guest-#{suffix}", guest_uid]
      )

      {awx_uid, integration_id} = create_awx_record!(actor, suffix)

      ingest_awx_host!(actor, integration_id, "host#{suffix}", nil, [hw_mac], vmid)

      assert_not_merged(awx_uid, guest_uid)
      assert integration_owner(integration_id) == awx_uid

      assert Repo.query!(
               "SELECT 1 FROM platform.device_identifiers WHERE device_id = $1 AND identifier_type = 'mac'",
               [awx_uid]
             ).rows == []
    end

    test "Q7: a sibling observation without VMID does not undo a new scoped host's refusal",
         %{actor: actor, suffix: suffix} do
      vmid = vmid(suffix)
      hw_mac = mac(suffix, 16)
      norm_mac = String.upcase(String.replace(hw_mac, ":", ""))
      guest_uid = ingest_proxmox_guest!(actor, vmid, [config_nic(hw_mac, "198.51.100.31")])

      Repo.query!(
        "UPDATE platform.ocsf_devices SET agent_id = $1, mac = $2, discovery_sources = ARRAY['agent', 'proxmox'] WHERE uid = $3",
        ["agent-guest-#{suffix}", hw_mac, guest_uid]
      )

      scoped_id = "awx:v2:ctrl-q7-#{suffix}:host:1"

      payload =
        awx_batch_payload([
          %{
            "integration_id" => scoped_id,
            "mac_addresses" => [hw_mac],
            "awx" => %{"proxmox_node" => @proxmox_node, "proxmox_vmid" => vmid}
          },
          %{"integration_id" => scoped_id, "mac_addresses" => [hw_mac]}
        ])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      receiver = integration_owner(scoped_id)
      assert receiver != guest_uid
      assert live?(guest_uid)

      assert Repo.query!(
               "SELECT 1 FROM platform.device_identifiers WHERE device_id = $1 AND identifier_type = 'mac' AND identifier_value = $2",
               [receiver, norm_mac]
             ).rows == []
    end

    test "a MAC-less sibling observation does not refuse the owner's merge into its MAC holder",
         %{actor: actor, suffix: suffix} do
      holder_uid =
        create_device!(actor, %{
          ip: test_ip(),
          hostname: "swept#{suffix}",
          discovery_sources: ["sweep"]
        })

      register_mac!(actor, holder_uid, mac(suffix, 17))
      {awx_uid, integration_id} = create_awx_record!(actor, suffix)

      payload =
        awx_batch_payload([
          %{"integration_id" => integration_id, "mac_addresses" => [mac(suffix, 17)]},
          %{"integration_id" => integration_id}
        ])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      assert live?(holder_uid)
      refute live?(awx_uid)
      assert integration_owner(integration_id) == holder_uid
      assert [["awx_host_network_match", "mac"]] = merge_audit(awx_uid, holder_uid)
    end

    test "a vetoed merge keeps a MAC-less sibling observation on the owner too",
         %{actor: actor, suffix: suffix} do
      holder_uid =
        create_device!(actor, %{
          hostname: "sighted#{suffix}",
          discovery_sources: ["mapper"],
          metadata: %{
            "identity_state" => "provisional",
            "identity_source" => "mapper_topology_sighting"
          }
        })

      register_mac!(actor, holder_uid, mac(suffix, 18))
      {awx_uid, integration_id} = create_awx_record!(actor, suffix)

      payload =
        awx_batch_payload([
          %{"integration_id" => integration_id, "mac_addresses" => [mac(suffix, 18)]},
          %{"integration_id" => integration_id}
        ])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      assert_not_merged(awx_uid, holder_uid)
      assert integration_owner(integration_id) == awx_uid

      assert Repo.query!(
               "SELECT 1 FROM platform.device_identifiers WHERE device_id = $1 AND identifier_type = 'integration_id'",
               [holder_uid]
             ).rows == []

      assert Repo.query!(
               "SELECT 1 FROM platform.device_identifiers WHERE device_id = $1 AND identifier_type = 'mac'",
               [awx_uid]
             ).rows == []
    end

    test "a Q8 refusal strips the refused MAC from the AWX block and its memberships",
         %{actor: actor, suffix: suffix} do
      shared_mac = mac(suffix, 19)
      controller = "ctrl-strip-#{suffix}"

      observation = fn host_id ->
        %{
          "integration_id" => "awx:v2:#{controller}:host:#{host_id}",
          "mac_addresses" => [shared_mac],
          "awx" => %{
            "controller_id" => controller,
            "inventory_id" => 3,
            "host_id" => host_id,
            "mac_addresses" => [shared_mac],
            "proxmox_hwaddr" => shared_mac,
            "proxmox_net0" => "virtio=#{String.upcase(shared_mac)},bridge=vmbr0"
          }
        }
      end

      payload = awx_batch_payload([observation.(1), observation.(2)])
      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      for host_id <- [1, 2] do
        meta = device_metadata(integration_owner("awx:v2:#{controller}:host:#{host_id}"))
        membership = meta["awx_memberships"]["#{controller}:3:#{host_id}"]
        assert is_map(meta["awx"])
        assert is_map(membership)

        for block <- [meta["awx"], membership] do
          refute Map.has_key?(block, "mac_addresses")
          refute Map.has_key?(block, "proxmox_hwaddr")
          refute Map.has_key?(block, "proxmox_net0")
        end

        refute Map.has_key?(meta, "mac_addresses")
      end
    end

    test "an admitted AWX host keeps no locally administered MAC in any copy of its metadata",
         %{actor: actor, suffix: suffix} do
      universal = mac(suffix, 25)
      local = local_mac(suffix, 26)
      controller = "ctrl-lamac-#{suffix}"
      scoped_id = "awx:v2:#{controller}:host:1"

      payload =
        awx_batch_payload([
          %{
            "integration_id" => scoped_id,
            "proxmox_net1" => "virtio=#{String.upcase(local)},bridge=vmbr0",
            "awx" => %{
              "controller_id" => controller,
              "inventory_id" => 3,
              "host_id" => 1,
              "mac_addresses" => [universal, local],
              "proxmox_hwaddr" => local,
              "proxmox_net0" => "virtio=#{String.upcase(universal)},bridge=vmbr0",
              "proxmox_net2" => "virtio=#{String.upcase(local)},bridge=vmbr1"
            }
          }
        ])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      meta = device_metadata(integration_owner(scoped_id))
      membership = meta["awx_memberships"]["#{controller}:3:1"]

      for block <- [meta["awx"], membership] do
        assert block["mac_addresses"] == [universal]
        assert block["proxmox_net0"] == "virtio=#{String.upcase(universal)},bridge=vmbr0"
        refute Map.has_key?(block, "proxmox_hwaddr")
        refute Map.has_key?(block, "proxmox_net2")
      end

      refute Map.has_key?(meta, "proxmox_net1")
      assert meta["mac_addresses"] == [String.upcase(String.replace(universal, ":", ""))]
    end

    test "an admitted AWX host keeps only the admissible MAC of a mixed MAC field",
         %{actor: actor, suffix: suffix} do
      controller = "ctrl-mixedmac-#{suffix}"
      scoped_id = "awx:v2:#{controller}:host:1"
      mixed = "00:00:5E:00:53:14,02:00:5E:00:53:15"

      payload =
        awx_batch_payload([
          %{
            "integration_id" => scoped_id,
            "mac_addresses" => ["00:00:5E:00:53:14"],
            "awx" => %{
              "controller_id" => controller,
              "inventory_id" => 3,
              "host_id" => 1,
              "mac_addresses" => [mixed],
              "proxmox_hwaddr" => mixed
            }
          }
        ])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      meta = device_metadata(integration_owner(scoped_id))

      for block <- [meta["awx"], meta["awx_memberships"]["#{controller}:3:1"]] do
        assert block["mac_addresses"] == ["00:00:5E:00:53:14"]
        assert block["proxmox_hwaddr"] == "00:00:5E:00:53:14"
      end

      assert meta["mac_addresses"] == ["00005E005314"]
    end

    test "an envelope without a source records AWX observations under the payload's source",
         %{actor: actor, suffix: suffix} do
      scoped_id = "awx:v2:ctrl-inherit-#{suffix}:host:1"

      payload = %{
        "status" => "OK",
        "source" => "awx",
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "devices" => [
              %{
                "device_id" => scoped_id,
                "hostname" => "inherit-#{suffix}",
                "type" => "host",
                "metadata" => %{"integration_id" => scoped_id}
              }
            ]
          }
        ]
      }

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      assert device_metadata(integration_owner(scoped_id))["integration_type"] == "awx"
    end

    test "a mixed MAC field naming the locally administered MAC first still admits the other",
         %{actor: actor, suffix: suffix} do
      controller = "ctrl-lafirst-#{suffix}"
      scoped_id = "awx:v2:#{controller}:host:1"

      payload =
        awx_batch_payload([
          %{
            "integration_id" => scoped_id,
            "awx" => %{
              "controller_id" => controller,
              "inventory_id" => 3,
              "host_id" => 1,
              "mac_addresses" => ["02:00:5E:00:53:15,00:00:5E:00:53:14"]
            }
          }
        ])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      owner_uid = integration_owner(scoped_id)
      meta = device_metadata(owner_uid)
      assert meta["mac_addresses"] == ["00005E005314"]
      assert meta["awx"]["mac_addresses"] == ["00:00:5E:00:53:14"]

      assert Repo.query!(
               """
               SELECT device_id FROM platform.device_identifiers
               WHERE identifier_type = 'mac' AND identifier_value = '00005E005314'
               """,
               []
             ).rows == [[owner_uid]]
    end

    test "a tuple-less observation keeps a pre-upgrade AWX block's membership",
         %{actor: actor, suffix: suffix} do
      controller = "ctrl-legacy-#{suffix}"
      scoped_id = "awx:v2:#{controller}:host:1"
      legacy = %{"controller_id" => controller, "inventory_id" => 3, "host_id" => 1}

      uid =
        create_device!(actor, %{
          hostname: "legacy#{suffix}",
          discovery_sources: ["awx"],
          metadata: %{"integration_id" => scoped_id, "awx" => legacy}
        })

      register_identifier!(actor, uid, :integration_id, scoped_id, "awx")
      refute Map.has_key?(device_metadata(uid), "awx_memberships")

      ingest_awx_host!(actor, scoped_id, "legacy#{suffix}", test_ip("198.51.100"))

      meta = device_metadata(uid)
      assert meta["awx"]["host_name"] == "legacy#{suffix}"
      membership = meta["awx_memberships"]["#{controller}:3:1"]
      assert membership["controller_id"] == controller
      assert to_string(membership["inventory_id"]) == "3"
      assert to_string(membership["host_id"]) == "1"
    end

    for order <- [:awx_first, :awx_last] do
      test "a non-AWX observation of the device keeps its AWX block (#{order})",
           %{actor: actor, suffix: suffix} do
        ip = test_ip("198.51.100")
        controller = "ctrl-fold-#{suffix}"

        owner_uid =
          create_device!(actor, %{hostname: "host#{suffix}", discovery_sources: ["sweep"]})

        scoped_id = "awx:v2:#{controller}:host:1"
        register_identifier!(actor, owner_uid, :integration_id, scoped_id, "awx")
        sibling_id = "integration-fold-#{suffix}"
        register_identifier!(actor, owner_uid, :integration_id, sibling_id, "integration-test")

        awx_envelope = %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "awx",
          "devices" => [
            %{
              "device_id" => scoped_id,
              "hostname" => "host#{suffix}",
              "ip" => ip,
              "type" => "host",
              "metadata" => %{
                "integration_id" => scoped_id,
                "awx" => %{
                  "controller_id" => controller,
                  "inventory_id" => 3,
                  "host_id" => 1,
                  "host_name" => "host#{suffix}",
                  "ansible_host" => ip
                }
              }
            }
          ]
        }

        sibling_envelope = %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "integration-test",
          "devices" => [
            %{
              "device_id" => sibling_id,
              "hostname" => "host#{suffix}",
              "type" => "host",
              "metadata" => %{
                "integration_type" => "test-integration",
                "integration_id" => sibling_id
              }
            }
          ]
        }

        envelopes =
          if unquote(order) == :awx_first,
            do: [awx_envelope, sibling_envelope],
            else: [sibling_envelope, awx_envelope]

        payload = %{"status" => "OK", "device_discovery" => envelopes}

        assert :ok =
                 DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

        meta = device_metadata(owner_uid)
        assert meta["awx"]["ansible_host"] == ip
        assert meta["awx_memberships"]["#{controller}:3:1"]["ansible_host"] == ip

        assert Enum.sort(device_discovery_sources(owner_uid)) ==
                 ["awx", "integration-test", "sweep"]
      end
    end

    for with_rival? <- [false, true] do
      test "an unheld-MAC observation follows its host's merge (rival: #{with_rival?})",
           %{actor: actor, suffix: suffix} do
        holder_uid =
          create_device!(actor, %{hostname: "swept-u#{suffix}", discovery_sources: ["sweep"]})

        held_mac = mac(suffix, 27)
        unseen_mac = mac(suffix, 28)
        register_mac!(actor, holder_uid, held_mac)
        {owner_uid, scoped_id} = create_awx_record!(actor, suffix * 10 + 9)
        rival_id = "awx:v2:ctrl-rival-#{suffix}:host:1"

        observations =
          [
            %{"integration_id" => scoped_id, "mac_addresses" => [held_mac]},
            %{"integration_id" => scoped_id, "mac_addresses" => [unseen_mac]}
          ] ++
            if unquote(with_rival?),
              do: [%{"integration_id" => rival_id, "mac_addresses" => [unseen_mac]}],
              else: []

        payload = awx_batch_payload(observations)

        assert :ok =
                 DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

        unseen = String.upcase(String.replace(unseen_mac, ":", ""))

        decisions =
          Repo.query!(
            """
            SELECT device_uids FROM platform.identity_decisions
            WHERE decision_kind = 'policy_block'
              AND reason = 'ambiguous_awx_mac_owners'
              AND subject = $1
            """,
            [unseen]
          ).rows

        mac_owners =
          Repo.query!(
            """
            SELECT device_id FROM platform.device_identifiers
            WHERE identifier_type = 'mac' AND identifier_value = $1
            """,
            [unseen]
          ).rows

        if unquote(with_rival?) do
          assert_not_merged(owner_uid, holder_uid)
          assert [[[_, _]]] = decisions
          assert mac_owners == []
        else
          refute live?(owner_uid)
          assert integration_owner(scoped_id) == holder_uid
          assert decisions == []
          assert mac_owners == [[holder_uid]]
        end
      end
    end

    test "a whitespace-padded partition admits onto the scoped owner in that partition",
         %{actor: actor, suffix: suffix} do
      ip = test_ip("198.51.100")
      {owner_uid, scoped_id} = create_awx_record!(actor, suffix)

      payload =
        awx_discovery_payload(%{
          "device_id" => scoped_id,
          "hostname" => "host#{suffix}",
          "ip" => ip,
          "type" => "host",
          "metadata" => %{
            "integration_id" => scoped_id,
            "awx" => %{"host_name" => "host#{suffix}", "ansible_host" => ip}
          }
        })

      assert :ok =
               DeviceDiscoveryIngestor.ingest(payload, %{partition: " default "}, actor: actor)

      assert integration_owner(scoped_id) == owner_uid
      assert device_ip(owner_uid) == ip

      assert Repo.query!(
               "SELECT uid FROM platform.ocsf_devices WHERE ip = $1 AND deleted_at IS NULL",
               [ip]
             ).rows == [[owner_uid]]
    end

    test "a Q8 refusal strips a refused MAC reported in a root Proxmox NIC field",
         %{actor: actor, suffix: suffix} do
      shared_mac = mac(suffix, 24)
      controller = "ctrl-rootnic-#{suffix}"

      observation = fn host_id ->
        %{
          "integration_id" => "awx:v2:#{controller}:host:#{host_id}",
          "proxmox_net0" => "virtio=#{String.upcase(shared_mac)},bridge=vmbr0"
        }
      end

      payload = awx_batch_payload([observation.(1), observation.(2)])
      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      assert Repo.query!(
               """
               SELECT 1 FROM platform.identity_decisions
               WHERE decision_kind = 'policy_block'
                 AND reason = 'ambiguous_awx_mac_owners'
                 AND subject = $1
               """,
               [String.upcase(String.replace(shared_mac, ":", ""))]
             ).rows != []

      for host_id <- [1, 2] do
        meta = device_metadata(integration_owner("awx:v2:#{controller}:host:#{host_id}"))
        refute Map.has_key?(meta, "proxmox_net0")
        refute Map.has_key?(meta, "mac_addresses")
      end
    end

    test "Q8 names both competing receivers when the refusal returns both hosts to one owner",
         %{actor: actor, suffix: suffix} do
      holder_uid =
        create_device!(actor, %{
          ip: test_ip(),
          hostname: "swept#{suffix}",
          discovery_sources: ["sweep"]
        })

      held_mac = mac(suffix, 20)
      unseen_mac = mac(suffix, 21)
      register_mac!(actor, holder_uid, held_mac)
      {owner_uid, first_id} = create_awx_record!(actor, suffix)
      second_id = "awx:v2:ctrl-#{suffix}:host:#{suffix + 1}"
      register_identifier!(actor, owner_uid, :integration_id, second_id, "awx")

      payload =
        awx_batch_payload([
          %{"integration_id" => first_id, "mac_addresses" => [held_mac, unseen_mac]},
          %{"integration_id" => second_id, "mac_addresses" => [unseen_mac]}
        ])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)
      assert_not_merged(owner_uid, holder_uid)

      assert Repo.query!(
               """
               SELECT device_uids FROM platform.identity_decisions
               WHERE decision_kind = 'policy_block'
                 AND reason = 'ambiguous_awx_mac_owners'
                 AND subject = $1
               """,
               [String.upcase(String.replace(unseen_mac, ":", ""))]
             ).rows == [[Enum.sort([owner_uid, holder_uid])]]
    end

    test "an address the shared write refuses an AWX host leaves no alias of it",
         %{actor: actor, suffix: suffix} do
      ip = test_ip("198.51.100")
      scoped_id = "awx:v2:ctrl-mixed-#{suffix}:host:1"

      payload = %{
        "status" => "OK",
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "awx",
            "devices" => [
              %{
                "device_id" => scoped_id,
                "hostname" => "mixed-awx-#{suffix}",
                "ip" => ip,
                "type" => "host",
                "metadata" => %{
                  "integration_id" => scoped_id,
                  "awx" => %{"host_name" => "mixed-awx-#{suffix}", "ansible_host" => ip},
                  "alt_ip:#{ip}" => "2026-01-01T00:00:00Z"
                }
              }
            ]
          },
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "integration-test",
            "devices" => [
              %{
                "device_id" => "integration-#{suffix}",
                "hostname" => "mixed-other-#{suffix}",
                "ip" => ip,
                "type" => "host",
                "metadata" => %{
                  "integration_type" => "test-integration",
                  "integration_id" => "integration-#{suffix}"
                }
              }
            ]
          }
        ]
      }

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      awx_uid = integration_owner(scoped_id)
      assert device_ip(awx_uid) != ip

      meta = device_metadata(awx_uid)
      refute Map.has_key?(meta, "alt_ip:#{ip}")
      refute Map.has_key?(meta, "ip_alias:#{ip}")
      refute meta["_alias_last_seen_ip"] == ip

      assert Repo.query!(
               "SELECT 1 FROM platform.device_alias_states WHERE device_id = $1 AND alias_value = $2",
               [awx_uid, ip]
             ).rows == []
    end

    test "a refused AWX address leaves no last-seen alias when a sibling reported another",
         %{actor: actor, suffix: suffix} do
      contested_ip = test_ip("198.51.100")
      sibling_ip = test_ip("192.0.2")
      {shared_uid, scoped_id} = create_awx_record!(actor, suffix)
      sibling_id = "integration-sib-#{suffix}"
      register_identifier!(actor, shared_uid, :integration_id, sibling_id, "integration-test")

      integration_device = fn id, ip ->
        %{
          "device_id" => id,
          "hostname" => "#{id}-host",
          "ip" => ip,
          "type" => "host",
          "metadata" => %{
            "integration_type" => "test-integration",
            "integration_id" => id,
            "_alias_last_seen_ip" => ip
          }
        }
      end

      payload = %{
        "status" => "OK",
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "integration-test",
            "devices" => [
              integration_device.(sibling_id, sibling_ip),
              integration_device.("integration-rival-#{suffix}", contested_ip)
            ]
          },
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "awx",
            "devices" => [
              %{
                "device_id" => scoped_id,
                "hostname" => "host#{suffix}",
                "ip" => contested_ip,
                "type" => "host",
                "metadata" => %{
                  "integration_id" => scoped_id,
                  "awx" => %{"host_name" => "host#{suffix}", "ansible_host" => contested_ip},
                  "_alias_last_seen_ip" => contested_ip
                }
              }
            ]
          }
        ]
      }

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      assert integration_owner(scoped_id) == shared_uid
      assert device_ip(shared_uid) != contested_ip
      refute device_metadata(shared_uid)["_alias_last_seen_ip"] == contested_ip
    end

    test "a scoped host reporting two free addresses keeps an alias of each",
         %{actor: actor, suffix: suffix} do
      ipv4 = "198.51.100.#{rem(suffix, 254) + 1}"
      ipv6 = "2001:db8::7:#{hextet(suffix)}"
      scoped_id = "awx:v2:ctrl-dual-#{suffix}:host:1"

      observation = fn ip ->
        %{
          "device_id" => scoped_id,
          "hostname" => "dual-awx-#{suffix}",
          "ip" => ip,
          "type" => "host",
          "metadata" => %{
            "integration_id" => scoped_id,
            "awx" => %{"host_name" => "dual-awx-#{suffix}", "ansible_host" => ip},
            "_alias_last_seen_ip" => ip,
            "ip_alias:#{ip}" => "2026-01-01T00:00:00Z"
          }
        }
      end

      payload = %{
        "status" => "OK",
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "awx",
            "devices" => [observation.(ipv4), observation.(ipv6)]
          }
        ]
      }

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      awx_uid = integration_owner(scoped_id)
      assert device_ip(awx_uid) in [ipv4, ipv6]

      aliases =
        MapSet.new(
          Repo.query!(
            """
            SELECT alias_value FROM platform.device_alias_states
            WHERE device_id = $1 AND alias_type = 'ip'
              AND state IN ('detected', 'confirmed', 'updated')
            """,
            [awx_uid]
          ).rows,
          fn [value] -> value end
        )

      assert MapSet.subset?(MapSet.new([ipv4, ipv6]), aliases)
    end

    test "Q8: same-batch unseen MAC claimed by two distinct scoped owners refuses both as a set",
         %{actor: actor, suffix: suffix} do
      {uid_a, id_a} = create_awx_record!(actor, suffix * 10 + 1)
      {uid_b, id_b} = create_awx_record!(actor, suffix * 10 + 2)
      shared_mac = mac(suffix, 6)
      norm_mac = String.upcase(String.replace(shared_mac, ":", ""))

      payload = %{
        "status" => "OK",
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "awx",
            "devices" => [
              %{
                "device_id" => id_a,
                "hostname" => "a-#{suffix}",
                "type" => "host",
                "metadata" => %{"integration_id" => id_a, "mac_addresses" => [shared_mac]}
              },
              %{
                "device_id" => id_b,
                "hostname" => "b-#{suffix}",
                "type" => "host",
                "metadata" => %{"integration_id" => id_b, "mac_addresses" => [shared_mac]}
              }
            ]
          }
        ]
      }

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)
      assert_not_merged(uid_a, uid_b)

      assert Repo.query!(
               "SELECT 1 FROM platform.device_identifiers WHERE identifier_type = 'mac' AND identifier_value = $1",
               [norm_mac]
             ).rows == []

      sorted_pair = Enum.sort([uid_a, uid_b])

      assert Repo.query!(
               """
               SELECT 1 FROM platform.identity_decisions
               WHERE decision_kind = 'policy_block'
                 AND reason = 'ambiguous_awx_mac_owners'
                 AND device_uids = $1
               """,
               [sorted_pair]
             ).rows != []
    end

    test "Q8: the refusal names the receivers that two new scoped hosts actually land on",
         %{actor: actor, suffix: suffix} do
      id_a = "awx:v2:ctrl-new-#{suffix}:host:1"
      id_b = "awx:v2:ctrl-new-#{suffix}:host:2"
      shared_mac = mac(suffix, 11)

      payload =
        awx_batch_payload([
          %{"integration_id" => id_a, "mac_addresses" => [shared_mac]},
          %{"integration_id" => id_b, "mac_addresses" => [shared_mac]}
        ])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      landed = Enum.sort([integration_owner(id_a), integration_owner(id_b)])

      assert Repo.query!(
               """
               SELECT device_uids FROM platform.identity_decisions
               WHERE decision_kind = 'policy_block'
                 AND reason = 'ambiguous_awx_mac_owners'
                 AND subject = $1
               """,
               [String.upcase(String.replace(shared_mac, ":", ""))]
             ).rows == [[landed]]
    end

    test "two observations of one new scoped host with differing MAC sets land on one device",
         %{actor: actor, suffix: suffix} do
      scoped_id = "awx:v2:ctrl-split-#{suffix}:host:1"
      first_mac = mac(suffix, 14)
      second_mac = mac(suffix, 15)
      norm_macs = Enum.map([first_mac, second_mac], &String.upcase(String.replace(&1, ":", "")))

      payload =
        awx_batch_payload([
          %{"integration_id" => scoped_id, "mac_addresses" => [first_mac, second_mac]},
          %{"integration_id" => scoped_id, "mac_addresses" => [second_mac]}
        ])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      owner = integration_owner(scoped_id)

      assert Repo.query!(
               """
               SELECT DISTINCT device_id FROM platform.device_identifiers
               WHERE identifier_type = 'mac' AND identifier_value = ANY($1)
               """,
               [norm_macs]
             ).rows == [[owner]]

      assert Repo.query!(
               """
               SELECT 1 FROM platform.identity_decisions
               WHERE reason = 'ambiguous_awx_mac_owners' AND subject = ANY($1)
               """,
               [norm_macs]
             ).rows == []
    end

    test "a scoped host whose seed was merged into a now-retired record lands on an eligible one",
         %{actor: actor, suffix: suffix} do
      scoped_id = "awx:v2:ctrl-purged-#{suffix}:host:1"
      payload = awx_batch_payload([%{"integration_id" => scoped_id}])

      # Model the historical merge without creating and deleting an immutable fleet ordinal.
      seed_uid =
        Ids.generate_deterministic_device_id(%{integration_id: scoped_id, partition: "default"})

      survivor_uid =
        create_device!(actor, %{hostname: "survivor-#{suffix}", discovery_sources: ["sweep"]})

      Repo.query!(
        """
        INSERT INTO platform.merge_audit
          (event_id, from_device_id, to_device_id, reason, created_at)
        VALUES (gen_random_uuid(), $1, $2, 'test_merge', now())
        """,
        [seed_uid, survivor_uid]
      )

      Repo.query!(
        "UPDATE platform.ocsf_devices SET source_retired_at = now() WHERE uid = $1",
        [survivor_uid]
      )

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      receiver = integration_owner(scoped_id)
      refute receiver in [seed_uid, survivor_uid]
      assert live?(receiver)
    end

    test "Q8: the refusal names the survivor of a merge the same batch made",
         %{actor: actor, suffix: suffix} do
      holder_uid =
        create_device!(actor, %{hostname: "merged-#{suffix}", discovery_sources: ["sweep"]})

      held_mac = mac(suffix, 17)
      contested_mac = mac(suffix, 18)
      register_mac!(actor, holder_uid, held_mac)

      {owner_uid, first_id} = create_awx_record!(actor, suffix * 10 + 5)
      second_id = "awx:v2:ctrl-#{suffix}:host:#{suffix * 10 + 6}"
      register_identifier!(actor, owner_uid, :integration_id, second_id, "awx")
      new_id = "awx:v2:ctrl-new-#{suffix}:host:7"

      payload =
        awx_batch_payload([
          %{"integration_id" => first_id, "mac_addresses" => [held_mac]},
          %{"integration_id" => second_id, "mac_addresses" => [contested_mac]},
          %{"integration_id" => new_id, "mac_addresses" => [contested_mac]}
        ])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      refute live?(owner_uid)
      assert integration_owner(second_id) == holder_uid

      landed = Enum.sort([holder_uid, integration_owner(new_id)])

      assert Repo.query!(
               """
               SELECT device_uids FROM platform.identity_decisions
               WHERE decision_kind = 'policy_block'
                 AND reason = 'ambiguous_awx_mac_owners'
                 AND subject = $1
               """,
               [String.upcase(String.replace(contested_mac, ":", ""))]
             ).rows == [[landed]]
    end

    test "Q8 names both competing receivers when the same batch merges one into the other",
         %{actor: actor, suffix: suffix} do
      holder_uid =
        create_device!(actor, %{hostname: "swept-m#{suffix}", discovery_sources: ["sweep"]})

      held_mac = mac(suffix, 22)
      contested_mac = mac(suffix, 23)
      register_mac!(actor, holder_uid, held_mac)
      holder_id = "awx:v2:ctrl-held-#{suffix}:host:1"
      register_identifier!(actor, holder_uid, :integration_id, holder_id, "awx")

      {owner_uid, first_id} = create_awx_record!(actor, suffix * 10 + 7)
      second_id = "awx:v2:ctrl-#{suffix}:host:#{suffix * 10 + 8}"
      register_identifier!(actor, owner_uid, :integration_id, second_id, "awx")

      payload =
        awx_batch_payload([
          %{"integration_id" => first_id, "mac_addresses" => [held_mac]},
          %{"integration_id" => second_id, "mac_addresses" => [contested_mac]},
          %{"integration_id" => holder_id, "mac_addresses" => [contested_mac]}
        ])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      refute live?(owner_uid)
      assert integration_owner(second_id) == holder_uid
      assert integration_owner(holder_id) == holder_uid

      assert Repo.query!(
               """
               SELECT device_uids FROM platform.identity_decisions
               WHERE decision_kind = 'policy_block'
                 AND reason = 'ambiguous_awx_mac_owners'
                 AND subject = $1
               """,
               [String.upcase(String.replace(contested_mac, ":", ""))]
             ).rows == [[Enum.sort([owner_uid, holder_uid])]]
    end

    test "Q8: a refused MAC set discards the owner's proposed merge into a MAC holder",
         %{actor: actor, suffix: suffix} do
      holder_uid =
        create_device!(actor, %{hostname: "swept-#{suffix}", discovery_sources: ["sweep"]})

      held_mac = mac(suffix, 12)
      contested_mac = mac(suffix, 13)
      register_mac!(actor, holder_uid, held_mac)

      {uid_a, id_a} = create_awx_record!(actor, suffix * 10 + 3)
      {uid_b, id_b} = create_awx_record!(actor, suffix * 10 + 4)

      payload =
        awx_batch_payload([
          %{"integration_id" => id_a, "mac_addresses" => [held_mac, contested_mac]},
          %{"integration_id" => id_b, "mac_addresses" => [contested_mac]}
        ])

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

      assert_not_merged(uid_a, holder_uid)
      assert_not_merged(uid_b, holder_uid)
      assert integration_owner(id_a) == uid_a
      assert integration_owner(id_b) == uid_b

      assert Repo.query!(
               """
               SELECT device_id FROM platform.device_identifiers
               WHERE identifier_type = 'mac' AND identifier_value = ANY($1)
               """,
               [Enum.map([held_mac, contested_mac], &String.replace(&1, ":", ""))]
             ).rows == [[holder_uid]]
    end

    test "legacy awx:host: is ignored on lookup and partition isolation blocks cross-partition matches",
         %{actor: actor, suffix: suffix} do
      legacy_id = "awx:host:legacy-#{suffix}.example.com"
      assert IntegrationIdentity.ambiguous_name_keyed?(legacy_id)

      other_uid =
        create_device!(actor, %{
          ip: test_ip(),
          hostname: "legacy-#{suffix}",
          partition: "other-part-#{suffix}",
          discovery_sources: ["sweep"]
        })

      register_mac!(actor, other_uid, mac(suffix, 3))

      Repo.query!(
        """
        INSERT INTO platform.device_identifiers
          (device_id, identifier_type, identifier_value, partition, confidence, source, first_seen, last_seen, verified, metadata)
        VALUES ($1, 'integration_id', $2, 'default', 'strong', 'awx', now(), now(), false, '{}'::jsonb)
        """,
        [other_uid, legacy_id]
      )

      scoped_id = "awx:v2:ctrl-cross-#{suffix}:host:#{suffix}"

      payload =
        awx_discovery_payload(%{
          "hostname" => "legacy-#{suffix}",
          "type" => "host",
          "metadata" => %{
            "integration_id" => scoped_id,
            "legacy_integration_ids" => [legacy_id],
            "mac_addresses" => [mac(suffix, 3)]
          }
        })

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)
      assert integration_owner(scoped_id) != other_uid
    end

    test "refused AWX address suppresses matching alias inputs and preserves ansible_host",
         %{actor: actor, suffix: suffix} do
      ip = test_ip()
      keep_alias_ip = test_ip("198.51.100")

      holder_uid =
        create_device!(actor, %{
          ip: ip,
          hostname: "holder-#{suffix}.example.com",
          discovery_sources: ["sweep"]
        })

      {awx_uid, integration_id} = create_awx_record!(actor, suffix)

      payload =
        awx_discovery_payload(%{
          "hostname" => "holder-#{suffix}",
          "ip" => ip,
          "type" => "host",
          "metadata" => %{
            "integration_id" => integration_id,
            "awx" => %{"host_name" => "holder-#{suffix}", "ansible_host" => ip},
            "_alias_last_seen_ip" => ip,
            "ip_alias:#{ip}" => "2026-01-01T00:00:00Z",
            "interface_ip_alias:#{ip}" => "2026-01-01T00:00:00Z",
            "alt_ip:#{ip}" => "2026-01-01T00:00:00Z",
            "alt_ip:#{keep_alias_ip}" => "2026-01-01T00:00:00Z"
          }
        })

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)
      assert_not_merged(awx_uid, holder_uid)

      meta = device_metadata(awx_uid)
      assert meta["awx"]["ansible_host"] == ip
      refute Map.has_key?(meta, "_alias_last_seen_ip")
      refute Map.has_key?(meta, "ip_alias:#{ip}")
      refute Map.has_key?(meta, "interface_ip_alias:#{ip}")
      refute Map.has_key?(meta, "alt_ip:#{ip}")
      assert Map.has_key?(meta, "alt_ip:#{keep_alias_ip}")
    end

    for kind <- [
          :expanded_ipv6,
          :zero_padded_ipv6,
          :zoned_ipv6,
          :ipv4_mapped,
          :ipv4_mapped_hex
        ] do
      test "an AWX address is refused against a holder storing its #{kind} spelling",
           %{actor: actor, suffix: suffix} do
        {stored, reported} = equivalent_addresses(unquote(kind), suffix)

        holder_uid =
          create_device!(actor, %{
            hostname: "holder6-#{suffix}.example.com",
            discovery_sources: ["sweep"]
          })

        Repo.query!("UPDATE platform.ocsf_devices SET ip = $1 WHERE uid = $2", [
          stored,
          holder_uid
        ])

        {awx_uid, integration_id} = create_awx_record!(actor, suffix)

        payload =
          awx_discovery_payload(%{
            "hostname" => "awx6-#{suffix}",
            "ip" => reported,
            "type" => "host",
            "metadata" => %{
              "integration_id" => integration_id,
              "awx" => %{"host_name" => "awx6-#{suffix}", "ansible_host" => reported},
              "ip_alias:#{reported}" => "2026-01-01T00:00:00Z"
            }
          })

        assert :ok =
                 DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)

        assert_not_merged(awx_uid, holder_uid)

        assert device_ip(holder_uid) == stored
        assert device_ip(awx_uid) in [nil, ""]

        meta = device_metadata(awx_uid)
        assert meta["awx"]["ansible_host"] == reported
        refute Map.has_key?(meta, "ip_alias:#{reported}")
        assert active_ip_conflict_decisions(awx_uid, holder_uid, reported) != []
      end
    end

    test "an AWX record holding one spelling is refused against another holder of the address",
         %{actor: actor, suffix: suffix} do
      tail =
        suffix |> rem(0xFFFF_FFFF_FFFF) |> Integer.to_string(16) |> String.pad_leading(12, "0")

      awx_uid = "sr:00000000-0000-4000-8000-" <> String.downcase(tail)
      holder_uid = "sr:ffffffff-0000-4000-8000-" <> String.downcase(tail)
      integration_id = "awx:v2:ctrl-#{suffix}:host:#{suffix}"
      padded = "2001:0db8::7:#{hextet(suffix)}"
      reported = "2001:db8::7:#{hextet(suffix)}"

      for {uid, hostname, metadata} <- [
            {awx_uid, "pair#{suffix}", %{"integration_id" => integration_id}},
            {holder_uid, "pair#{suffix}.example.com", %{}}
          ] do
        {:ok, _device} =
          Device
          |> Ash.Changeset.for_create(
            :create,
            %{
              uid: uid,
              type: "Server",
              type_id: 1,
              name: hostname,
              hostname: hostname,
              discovery_sources: if(metadata == %{}, do: ["sweep"], else: ["awx"]),
              metadata: metadata
            },
            actor: actor
          )
          |> Ash.create()
      end

      register_identifier!(actor, awx_uid, :integration_id, integration_id, "awx")

      for {uid, ip} <- [{awx_uid, padded}, {holder_uid, reported}] do
        Repo.query!("UPDATE platform.ocsf_devices SET ip = $1 WHERE uid = $2", [ip, uid])
      end

      payload =
        awx_discovery_payload(%{
          "hostname" => "pair#{suffix}",
          "ip" => reported,
          "type" => "host",
          "metadata" => %{
            "integration_id" => integration_id,
            "awx" => %{"host_name" => "pair#{suffix}", "ansible_host" => reported}
          }
        })

      assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)
      assert_not_merged(awx_uid, holder_uid)

      assert device_ip(holder_uid) == reported
      assert device_ip(awx_uid) != reported
      assert active_ip_conflict_decisions(awx_uid, holder_uid, reported) != []
      assert hostname_decisions(awx_uid, holder_uid, "awx_host_name") != []
    end

    test "task 3.8 migration archives live awx:host: rows and strips metadata references idempotently",
         %{actor: actor, suffix: suffix} do
      alias ServiceRadar.Repo.Migrations.ArchiveAwxNameKeyedIdentifiers

      migration_path =
        Path.expand(
          "../../../priv/repo/migrations/20261227040000_archive_awx_name_keyed_identifiers.exs",
          __DIR__
        )

      Code.require_file(migration_path)
      legacy_a = "awx:host:mig-a-#{suffix}.example.com"
      legacy_b = "awx:host:mig-b-#{suffix}.example.com"
      keep_v2 = "awx:v2:ctrl-keep-#{suffix}:host:77"

      live_uid =
        create_device!(actor, %{
          hostname: "mig-live-#{suffix}",
          discovery_sources: ["awx"],
          metadata: %{
            "integration_id" => legacy_a,
            "legacy_integration_ids" => [legacy_a, keep_v2]
          }
        })

      deleted_uid =
        create_device!(actor, %{
          hostname: "mig-del-#{suffix}",
          discovery_sources: ["awx"],
          metadata: %{
            "integrationId" => legacy_b,
            "legacyIntegrationIds" => [legacy_b]
          }
        })

      Repo.query!(
        "UPDATE platform.ocsf_devices SET deleted_at = now(), deleted_reason = 'manual' WHERE uid = $1",
        [deleted_uid]
      )

      %{rows: [[id_row]]} =
        Repo.query!(
          """
          INSERT INTO platform.device_identifiers
            (device_id, identifier_type, identifier_value, partition, confidence, source, first_seen, last_seen, verified, metadata)
          VALUES ($1, 'integration_id', $2, 'default', 'strong', 'awx', now(), now(), false, '{}'::jsonb)
          RETURNING id
          """,
          [live_uid, legacy_a]
        )

      # Execute the exact migration SQL statements twice inside this transaction (idempotent).
      for _ <- 1..2 do
        Enum.each(
          ArchiveAwxNameKeyedIdentifiers.archive_and_scrub_statements("platform"),
          &Repo.query!/1
        )
      end

      assert Repo.query!("SELECT 1 FROM platform.device_identifiers WHERE id = $1", [id_row]).rows ==
               []

      assert [["awx_name_keyed"]] =
               Repo.query!(
                 "SELECT archive_reason FROM platform.device_identifier_archive WHERE id = $1",
                 [id_row]
               ).rows

      # Two spellings of one address (RFC 4291 sections 2.2 and 2.5.5.2): what the holder stores,
      # and what AWX reports.
      live_meta = device_metadata(live_uid)
      refute Map.has_key?(live_meta, "integration_id")
      assert live_meta["legacy_integration_ids"] == [keep_v2]

      del_meta = device_metadata(deleted_uid)
      refute Map.has_key?(del_meta, "integrationId")
      refute Map.has_key?(del_meta, "legacyIntegrationIds")
      refute live?(deleted_uid)
      assert live?(live_uid)
    end
  end

  defp equivalent_addresses(:expanded_ipv6, suffix),
    do: {"2001:db8:0:0:0:0:1:#{hextet(suffix)}", "2001:db8::1:#{hextet(suffix)}"}

  defp equivalent_addresses(:zero_padded_ipv6, suffix),
    do: {"2001:0db8::2:#{hextet(suffix)}", "2001:db8::2:#{hextet(suffix)}"}

  defp equivalent_addresses(:zoned_ipv6, suffix),
    do: {"2001:db8::5:#{hextet(suffix)}%eth0", "2001:db8::5:#{hextet(suffix)}"}

  defp equivalent_addresses(:ipv4_mapped, suffix) do
    ip = "198.51.100.#{rem(suffix, 254) + 1}"
    {"::ffff:" <> ip, ip}
  end

  defp equivalent_addresses(:ipv4_mapped_hex, suffix) do
    host = rem(suffix, 254) + 1
    low = host |> Integer.to_string(16) |> String.pad_leading(2, "0") |> String.downcase()
    {"::ffff:c000:02" <> low, "192.0.2.#{host}"}
  end

  defp hextet(suffix),
    do: suffix |> rem(0xFFFE) |> Kernel.+(1) |> Integer.to_string(16) |> String.downcase()

  defp awx_discovery_payload(device) do
    %{
      "status" => "OK",
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "awx",
          "devices" => [device]
        }
      ]
    }
  end

  defp device_ip(uid) do
    [[ip]] = Repo.query!("SELECT ip FROM platform.ocsf_devices WHERE uid = $1", [uid]).rows
    ip
  end

  defp device_discovery_sources(uid) do
    [[sources]] =
      Repo.query!("SELECT discovery_sources FROM platform.ocsf_devices WHERE uid = $1", [uid]).rows

    sources || []
  end

  defp device_metadata(uid) do
    [[meta]] =
      Repo.query!("SELECT metadata FROM platform.ocsf_devices WHERE uid = $1", [uid]).rows

    meta || %{}
  end

  defp hostname_decisions(a, b, source) do
    Repo.query!(
      """
      SELECT reason FROM platform.identity_decisions
      WHERE decision_kind = 'policy_block'
        AND reason = 'hostname_agreement_not_identity'
        AND source = $3
        AND device_uids @> ARRAY[$1, $2]::text[]
      """,
      [a, b, source]
    ).rows
  end

  defp active_ip_conflict_decisions(incoming_uid, existing_uid, ip) do
    Repo.query!(
      """
      SELECT 1 FROM platform.source_identity_conflicts
      WHERE conflict_category = 'active_ip_conflict'
        AND device_uid = $1
        AND current_ip = $2
        AND conflicting_identifiers->>'existing_device_uid' = $3
      """,
      [incoming_uid, ip, existing_uid]
    ).rows
  end

  defp ingest_proxmox_guest!(actor, vmid, interfaces) do
    scope = %{
      integration_id: Ecto.UUID.generate(),
      controller_id: Ecto.UUID.generate(),
      partition_id: "default"
    }

    payload = %{
      "observed_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "details" => %{
        "schema" => "serviceradar.proxmox_enrichment.v1",
        "targets" => [
          %{
            "cluster" => [%{"type" => "cluster", "name" => @proxmox_cluster}],
            "nodes" => [%{"node" => @proxmox_node, "status" => "online"}],
            "guests" => [
              %{
                "node" => @proxmox_node,
                "type" => "qemu",
                "vmid" => vmid,
                "name" => "vm#{vmid}",
                "status" => "running",
                "interfaces" => interfaces
              }
            ]
          }
        ]
      }
    }

    assert :ok =
             ProxmoxEnrichmentIngestor.ingest(payload, %{}, actor: actor, source_scope: scope)

    {:ok, identity} =
      IntegrationIdentity.proxmox_v3_fields(
        scope.integration_id,
        scope.controller_id,
        @proxmox_cluster,
        "qemu",
        vmid
      )

    [[uid]] =
      Repo.query!(
        "SELECT device_uid FROM platform.virtualization_guests WHERE provider_ref = $1",
        [identity.provider_ref]
      ).rows

    uid
  end

  defp config_nic(mac, ip) do
    %{
      "name" => "eth0",
      "mac_address" => mac,
      "ip_addresses" => ["#{ip}/24"],
      "source" => "config+agent"
    }
  end

  defp vmid(suffix), do: 100 + rem(suffix, 900_000)

  defp create_device!(actor, attrs) do
    uid = "sr:" <> Ecto.UUID.generate()

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(%{uid: uid, type: "Server", type_id: 1, name: attrs.hostname}, attrs),
        actor: actor
      )
      |> Ash.create()

    uid
  end

  # A pre-existing, address-less AWX record: what earlier syncs left when the address was held.
  defp create_awx_record!(actor, suffix) do
    integration_id = "awx:v2:ctrl-#{suffix}:host:#{suffix}"

    uid =
      create_device!(actor, %{
        hostname: "host#{suffix}",
        discovery_sources: ["awx"],
        metadata: %{"integration_id" => integration_id}
      })

    register_identifier!(actor, uid, :integration_id, integration_id, "awx")
    {uid, integration_id}
  end

  defp register_mac!(actor, uid, mac),
    do: register_identifier!(actor, uid, :mac, String.replace(mac, ":", ""), "sweep")

  defp register_identifier!(actor, uid, type, value, source) do
    {:ok, _identifier} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(
        :register,
        %{
          device_id: uid,
          identifier_type: type,
          identifier_value: value,
          partition: "default",
          source: source
        },
        actor: actor
      )
      |> Ash.create()
  end

  defp ingest_awx_host!(actor, integration_id, host_name, ip, macs \\ [], vmid \\ nil) do
    awx = %{"host_name" => host_name, "ansible_host" => ip}

    awx =
      if vmid,
        do: Map.merge(awx, %{"proxmox_node" => @proxmox_node, "proxmox_vmid" => vmid}),
        else: awx

    metadata = %{"integration_id" => integration_id, "awx" => awx}

    metadata = if macs == [], do: metadata, else: Map.put(metadata, "mac_addresses", macs)

    payload = %{
      "status" => "OK",
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "awx",
          "devices" => [
            %{
              "device_id" => integration_id,
              "hostname" => host_name,
              "ip" => ip,
              "type" => "host",
              "metadata" => metadata
            }
          ]
        }
      ]
    }

    assert :ok = DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"}, actor: actor)
  end

  defp awx_batch_payload(metadata_list) do
    devices =
      metadata_list
      |> Enum.with_index(1)
      |> Enum.map(fn {metadata, index} ->
        %{
          "device_id" => metadata["integration_id"],
          "hostname" => "batch-host-#{index}",
          "type" => "host",
          "metadata" => metadata
        }
      end)

    %{
      "status" => "OK",
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "awx",
          "devices" => devices
        }
      ]
    }
  end

  defp assert_not_merged(awx_uid, holder_uid) do
    assert live?(awx_uid)
    assert live?(holder_uid)
    assert merge_audit(awx_uid, holder_uid) == []
    assert merge_audit(holder_uid, awx_uid) == []
  end

  defp live?(uid) do
    [[deleted_at]] =
      Repo.query!("SELECT deleted_at FROM platform.ocsf_devices WHERE uid = $1", [uid]).rows

    is_nil(deleted_at)
  end

  defp agent_id(uid) do
    [[agent_id]] =
      Repo.query!("SELECT agent_id FROM platform.ocsf_devices WHERE uid = $1", [uid]).rows

    agent_id
  end

  defp integration_owner(integration_id) do
    [[device_id]] =
      Repo.query!(
        """
        SELECT device_id FROM platform.device_identifiers
        WHERE identifier_type = 'integration_id' AND identifier_value = $1
        """,
        [integration_id]
      ).rows

    device_id
  end

  defp merge_audit(from_uid, to_uid) do
    Repo.query!(
      """
      SELECT reason, details->>'corroboration' FROM platform.merge_audit
      WHERE from_device_id = $1 AND to_device_id = $2
      """,
      [from_uid, to_uid]
    ).rows
  end

  defp test_ip(prefix \\ "203.0.113"), do: "#{prefix}.#{Enum.random(1..254)}"

  # A universally administered MAC: bit 1 of the first octet is clear.
  defp mac(suffix, nic), do: format_mac([0x00, 0x00 | mac_tail(suffix, nic)])

  # A locally administered MAC: bit 1 of the first octet is set.
  defp local_mac(suffix, nic), do: format_mac([0x02, 0x00 | mac_tail(suffix, nic)])

  defp mac_tail(suffix, nic), do: [div(rem(suffix, 65_536), 256), rem(suffix, 256), 0x5E, nic]

  defp format_mac(octets) do
    Enum.map_join(octets, ":", &(&1 |> Integer.to_string(16) |> String.pad_leading(2, "0")))
  end
end
