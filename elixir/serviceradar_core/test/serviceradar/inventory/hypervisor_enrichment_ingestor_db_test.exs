defmodule ServiceRadar.Inventory.HypervisorEnrichmentIngestorDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.DeduplicationTask
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.HypervisorEnrichmentIngestor
  alias ServiceRadar.Inventory.IdentityDecision
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.IntegrationIdentity
  alias ServiceRadar.Inventory.ProxmoxEnrichmentIngestor
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Inventory.VirtualizationGuest
  alias ServiceRadar.Inventory.VirtualizationHost
  alias ServiceRadar.Repo
  alias ServiceRadar.Repo.Migrations.ArchiveDisplacedBridgeIdentityAliases

  @moduletag :integration

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, actor: SystemActor.system(:hypervisor_enrichment_ingestor_db_test)}
  end

  test "creates placeholder inventory devices for hypervisor assets without network identity", %{
    actor: actor
  } do
    suffix = System.unique_integer([:positive])
    provider = "testhv"
    host_ref = "#{provider}:node:pve-placeholder-#{suffix}"
    guest_ref = "#{provider}:guest:pve-placeholder-#{suffix}:vm:132"

    payload = %{
      "details" => %{
        "schema" => "serviceradar.hypervisor_enrichment.v1",
        "provider" => provider,
        "hosts" => [
          %{
            "provider_ref" => host_ref,
            "name" => "pve-placeholder-#{suffix}",
            "status" => "online",
            "metadata" => %{"ip" => "10.10.#{rem(suffix, 200)}.11/24"}
          }
        ],
        "guests" => [
          %{
            "provider_ref" => guest_ref,
            "host_provider_ref" => host_ref,
            "name" => "vm-placeholder-#{suffix}",
            "guest_type" => "vm",
            "vmid" => 132,
            "status" => "unknown"
          }
        ],
        "network_interfaces" => [
          %{
            "provider_ref" => "#{provider}:guest-nic:pve-placeholder-#{suffix}:vm:132:net0",
            "host_provider_ref" => host_ref,
            "guest_provider_ref" => guest_ref,
            "name" => "net0",
            "mac_address" => "02:00:00:00:#{rem(suffix, 90) + 10}:01",
            "ip_addresses" => ["10.20.#{rem(suffix, 200)}.12/24"],
            "source" => "config"
          }
        ]
      }
    }

    assert :ok = HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)

    [[host_uid]] =
      Repo.query!(
        """
        SELECT device_uid
        FROM platform.virtualization_hosts
        WHERE provider = $1 AND provider_ref = $2
        """,
        [provider, host_ref]
      ).rows

    [[guest_uid]] =
      Repo.query!(
        """
        SELECT device_uid
        FROM platform.virtualization_guests
        WHERE provider = $1 AND provider_ref = $2
        """,
        [provider, guest_ref]
      ).rows

    assert String.starts_with?(host_uid, "sr:")
    assert String.starts_with?(guest_uid, "sr:")
    assert host_uid != guest_uid

    assert [[host_uid, "Hypervisor", 99, "10.10.#{rem(suffix, 200)}.11", host_ref]] ==
             Repo.query!(
               """
               SELECT d.uid, d.type, d.type_id, d.ip, di.identifier_value
               FROM platform.ocsf_devices d
               JOIN platform.device_identifiers di
                 ON di.device_id = d.uid
                AND di.identifier_type = 'integration_id'
               WHERE d.uid = $1
               """,
               [host_uid]
             ).rows

    assert [[guest_uid, "Virtual", 6, "10.20.#{rem(suffix, 200)}.12", guest_ref]] ==
             Repo.query!(
               """
               SELECT d.uid, d.type, d.type_id, d.ip, di.identifier_value
               FROM platform.ocsf_devices d
               JOIN platform.device_identifiers di
                 ON di.device_id = d.uid
                AND di.identifier_type = 'integration_id'
               WHERE d.uid = $1
               """,
               [guest_uid]
             ).rows
  end

  # fix-device-attribute-source-precedence, decision 2: the inventory record's name
  # is the platform-inventory name of a host, carried by the repeating update for an
  # existing device too, which used to send no hostname and so renamed the node to
  # its address every cycle.
  describe "host names" do
    test "a host keeps its inventory name across mapper passes and enrichment cycles", %{
      actor: actor
    } do
      suffix = System.unique_integer([:positive])
      host_ref = "testhv:node:pve-named-#{suffix}"
      name = "pve-node-#{suffix}"
      ip = "198.51.100.#{rem(suffix, 200) + 1}"
      payload = host_payload(host_ref, name, ip)

      assert :ok = HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)
      host_uid = host_device_uid!(host_ref)

      for _cycle <- 1..2 do
        assert :ok =
                 SyncIngestor.ingest_updates([mapper_update(host_uid, ip, "pve-a")], actor: actor)

        assert :ok = HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)
        assert {^name, ^name} = device_names!(host_uid)
      end
    end
  end

  defp host_payload(host_ref, name, ip) do
    host =
      then(
        %{"provider_ref" => host_ref, "status" => "online", "metadata" => %{"ip" => "#{ip}/24"}},
        &if(name, do: Map.put(&1, "name", name), else: &1)
      )

    %{
      "details" => %{
        "schema" => "serviceradar.hypervisor_enrichment.v1",
        "provider" => "testhv",
        "hosts" => [host],
        "guests" => [],
        "network_interfaces" => []
      }
    }
  end

  defp mapper_update(uid, ip, sys_name) do
    %{
      "device_id" => uid,
      "ip" => ip,
      "partition" => "default",
      "source" => "mapper",
      "hostname" => sys_name
    }
  end

  defp host_device_uid!(host_ref) do
    [[uid]] =
      Repo.query!(
        "SELECT device_uid FROM platform.virtualization_hosts WHERE provider = 'testhv' AND provider_ref = $1",
        [host_ref]
      ).rows

    uid
  end

  defp device_names!(uid) do
    [[name, hostname]] =
      Repo.query!("SELECT name, hostname FROM platform.ocsf_devices WHERE uid = $1", [uid]).rows

    {name, hostname}
  end

  test "links a streamed Proxmox guest batch to a host persisted by the node batch", %{
    actor: actor
  } do
    suffix = System.unique_integer([:positive])
    node = "pve-streamed-#{suffix}"
    native_cluster_id = "streamed-#{suffix}"

    source_scope = %{
      integration_id: Ecto.UUID.generate(),
      controller_id: Ecto.UUID.generate(),
      partition_id: "farm01"
    }

    {:ok, host_identity} =
      IntegrationIdentity.proxmox_v3_fields(
        source_scope.integration_id,
        source_scope.controller_id,
        native_cluster_id,
        "node",
        node
      )

    {:ok, guest_identity} =
      IntegrationIdentity.proxmox_v3_fields(
        source_scope.integration_id,
        source_scope.controller_id,
        native_cluster_id,
        "qemu",
        suffix
      )

    host_ref = host_identity.provider_ref
    guest_ref = guest_identity.provider_ref

    {:ok, nic_ref} =
      IntegrationIdentity.proxmox_v3_child_ref(
        host_identity.provider_instance_ref,
        "guest-nic",
        [guest_ref, "020000000001"]
      )

    observed_at = DateTime.utc_now()

    node_payload = %{
      "observed_at" => DateTime.to_iso8601(observed_at),
      "details" => %{
        "schema" => "serviceradar.proxmox_enrichment.v1",
        "targets" => [
          %{
            "cluster" => [%{"type" => "cluster", "name" => native_cluster_id}],
            "nodes" => [
              %{
                "node" => node,
                "status" => "online",
                "ip" => "10.78.#{rem(suffix, 200)}.11"
              }
            ],
            "guests" => []
          }
        ]
      }
    }

    assert :ok =
             ProxmoxEnrichmentIngestor.ingest(node_payload, %{},
               actor: actor,
               source_scope: source_scope
             )

    VirtualizationHost
    |> Ash.Changeset.for_create(:create, %{
      provider: "vsphere",
      provider_ref: host_ref,
      name: "wrong-provider-#{node}",
      observed_at: observed_at
    })
    |> Ash.create!(actor: actor)

    guest_payload = %{
      "observed_at" => DateTime.to_iso8601(observed_at),
      "details" => %{
        "schema" => "serviceradar.proxmox_enrichment.v1",
        "targets" => [
          %{
            "cluster" => [%{"type" => "cluster", "name" => native_cluster_id}],
            "nodes" => [],
            "guests" => [
              %{
                "node" => node,
                "type" => "qemu",
                "vmid" => suffix,
                "name" => "vm-streamed-#{suffix}",
                "status" => "running",
                "interfaces" => [
                  %{
                    "name" => "eth0",
                    "mac_address" => "02:00:00:00:00:01",
                    "ip_addresses" => ["10.79.#{rem(suffix, 200)}.12/24"],
                    "source" => "config"
                  }
                ]
              }
            ]
          }
        ]
      }
    }

    assert :ok =
             ProxmoxEnrichmentIngestor.ingest(guest_payload, %{},
               actor: actor,
               source_scope: source_scope
             )

    assert [[host_id, ^host_ref, guest_id, ^guest_ref, ^host_ref, ^nic_ref]] =
             Repo.query!(
               """
               SELECT h.id, h.provider_ref, g.id, g.provider_ref, nh.provider_ref, n.provider_ref
               FROM platform.virtualization_hosts h
               JOIN platform.virtualization_guests g ON g.host_id = h.id
               JOIN platform.virtualization_network_interfaces n
                 ON n.host_id = h.id AND n.guest_id = g.id
               JOIN platform.virtualization_hosts nh ON nh.id = n.host_id
               WHERE h.provider = 'proxmox'
                 AND h.provider_ref = $1
                 AND g.provider_ref = $2
                 AND n.provider_ref = $3
               """,
               [host_ref, guest_ref, nic_ref]
             ).rows

    assert is_binary(host_id)
    assert is_binary(guest_id)
  end

  test "a new guest reported with its node gets its own device, not the node's", %{actor: actor} do
    suffix = System.unique_integer([:positive])
    node = "pve-guest-scope-#{suffix}"
    native_cluster_id = "guest-scope-#{suffix}"
    guest_name = "vm-guest-scope-#{suffix}"

    source_scope = %{
      integration_id: Ecto.UUID.generate(),
      controller_id: Ecto.UUID.generate(),
      partition_id: "default"
    }

    node_entry = %{
      "node" => node,
      "status" => "online",
      "ip" => "192.0.2.#{rem(suffix, 200) + 1}"
    }

    payload = fn guests ->
      %{
        "observed_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "details" => %{
          "schema" => "serviceradar.proxmox_enrichment.v1",
          "targets" => [
            %{
              "cluster" => [%{"type" => "cluster", "name" => native_cluster_id}],
              "nodes" => [node_entry],
              "guests" => guests
            }
          ]
        }
      }
    end

    # The node is persisted first, so its integration identity is registered
    # when the guest arrives alongside it.
    assert :ok =
             ProxmoxEnrichmentIngestor.ingest(payload.([]), %{},
               actor: actor,
               source_scope: source_scope
             )

    guest = %{
      "node" => node,
      "type" => "lxc",
      "vmid" => 100 + rem(suffix, 800),
      "name" => guest_name,
      "status" => "running",
      "interfaces" => [
        %{
          "name" => "eth0",
          "mac_address" => "02:00:00:00:00:02",
          "ip_addresses" => ["198.51.100.#{rem(suffix, 200) + 1}/24"],
          "source" => "config"
        }
      ]
    }

    assert :ok =
             ProxmoxEnrichmentIngestor.ingest(payload.([guest]), %{},
               actor: actor,
               source_scope: source_scope
             )

    assert [[node_uid, guest_uid, guest_hostname]] =
             Repo.query!(
               """
               SELECT h.device_uid, g.device_uid, d.hostname
               FROM platform.virtualization_hosts h
               JOIN platform.virtualization_guests g ON g.host_id = h.id
               JOIN platform.ocsf_devices d ON d.uid = g.device_uid
               WHERE h.provider = 'proxmox' AND h.name = $1 AND g.name = $2
               """,
               [node, guest_name]
             ).rows

    assert is_binary(node_uid)
    refute guest_uid == node_uid
    assert guest_hostname == guest_name
  end

  # The device's address and MAC are one NIC's: the lowest configured index. Interface names
  # are the guest's own choice and need not sort that way: here net0 is "mgmt" and net1 is
  # "data", reported first. Invented addresses and MACs under the Proxmox OUI.
  test "a dual-homed guest's device MAC comes from the NIC its primary IP comes from", %{
    actor: actor
  } do
    suffix = System.unique_integer([:positive])
    node = "pve-nic-order-#{suffix}"
    guest_name = "ct-nic-order-#{suffix}"
    octet = rem(suffix, 200) + 1
    byte = suffix |> rem(250) |> Integer.to_string(16) |> String.pad_leading(2, "0")
    net0_mac = "BC:24:11:F0:#{byte}:01"
    net1_mac = "BC:24:11:0A:#{byte}:02"

    source_scope = %{
      integration_id: Ecto.UUID.generate(),
      controller_id: Ecto.UUID.generate(),
      partition_id: "default"
    }

    guest = %{
      "node" => node,
      "type" => "lxc",
      "vmid" => 100 + rem(suffix, 800),
      "name" => guest_name,
      "status" => "running",
      "interfaces" => [
        %{
          "name" => "data",
          "config_key" => "net1",
          "mac_address" => net1_mac,
          "ip_addresses" => ["198.51.100.#{octet}/24"],
          "source" => "config"
        },
        %{
          "name" => "mgmt",
          "config_key" => "net0",
          "mac_address" => net0_mac,
          "ip_addresses" => ["192.0.2.#{octet}/24"],
          "source" => "config"
        }
      ]
    }

    payload = %{
      "observed_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "details" => %{
        "schema" => "serviceradar.proxmox_enrichment.v1",
        "targets" => [
          %{
            "cluster" => [%{"type" => "cluster", "name" => "nic-order-#{suffix}"}],
            "nodes" => [%{"node" => node, "status" => "online", "ip" => "203.0.113.#{octet}"}],
            "guests" => [guest]
          }
        ]
      }
    }

    assert :ok =
             ProxmoxEnrichmentIngestor.ingest(payload, %{},
               actor: actor,
               source_scope: source_scope
             )

    net0_ip = "192.0.2.#{octet}"
    net0_normalized_mac = IdentityReconciler.normalize_mac(net0_mac)

    assert [[^net0_ip, ^net0_normalized_mac]] =
             Repo.query!(
               """
               SELECT d.ip, d.mac
               FROM platform.virtualization_guests g
               JOIN platform.ocsf_devices d ON d.uid = g.device_uid
               WHERE g.provider = 'proxmox' AND g.name = $1
               """,
               [guest_name]
             ).rows
  end

  # The primary NIC (net0) reports no MAC; net1's MAC must not stand in for it, or the
  # device's MAC and IP come from different NICs. Invented addresses and MAC.
  test "a guest whose primary NIC has no MAC gets no device MAC from another NIC", %{
    actor: actor
  } do
    suffix = System.unique_integer([:positive])
    node = "pve-nic-nomac-#{suffix}"
    guest_name = "ct-nic-nomac-#{suffix}"
    octet = rem(suffix, 200) + 1
    byte = suffix |> rem(250) |> Integer.to_string(16) |> String.pad_leading(2, "0")
    net1_mac = "BC:24:11:0B:#{byte}:02"

    source_scope = %{
      integration_id: Ecto.UUID.generate(),
      controller_id: Ecto.UUID.generate(),
      partition_id: "default"
    }

    guest = %{
      "node" => node,
      "type" => "lxc",
      "vmid" => 100 + rem(suffix, 800),
      "name" => guest_name,
      "status" => "running",
      "interfaces" => [
        %{
          "name" => "eth0",
          "config_key" => "net0",
          "ip_addresses" => ["192.0.2.#{octet}/24"],
          "source" => "config"
        },
        %{
          "name" => "eth1",
          "config_key" => "net1",
          "mac_address" => net1_mac,
          "ip_addresses" => ["198.51.100.#{octet}/24"],
          "source" => "config"
        }
      ]
    }

    payload = %{
      "observed_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "details" => %{
        "schema" => "serviceradar.proxmox_enrichment.v1",
        "targets" => [
          %{
            "cluster" => [%{"type" => "cluster", "name" => "nic-nomac-#{suffix}"}],
            "nodes" => [%{"node" => node, "status" => "online", "ip" => "203.0.113.#{octet}"}],
            "guests" => [guest]
          }
        ]
      }
    }

    assert :ok =
             ProxmoxEnrichmentIngestor.ingest(payload, %{},
               actor: actor,
               source_scope: source_scope
             )

    net0_ip = "192.0.2.#{octet}"

    assert [[^net0_ip, nil]] =
             Repo.query!(
               """
               SELECT d.ip, NULLIF(btrim(d.mac), '')
               FROM platform.virtualization_guests g
               JOIN platform.ocsf_devices d ON d.uid = g.device_uid
               WHERE g.provider = 'proxmox' AND g.name = $1
               """,
               [guest_name]
             ).rows
  end

  test "a host whose only link to a live device is its name creates its own device and opens a review",
       %{actor: actor} do
    suffix = System.unique_integer([:positive])
    provider = "testhv"
    host_ref = "#{provider}:node:pve-case-#{suffix}"
    existing_uid = "sr:existing-host-case-#{suffix}"
    name = "PVE-Case-#{suffix}"
    ip = "198.51.100.#{rem(suffix, 200) + 1}"

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: existing_uid,
          type: "Server",
          type_id: 1,
          name: name,
          hostname: name,
          discovery_sources: ["mapper"],
          is_managed: false
        },
        actor: actor
      )
      |> Ash.create()

    payload = %{
      "details" => %{
        "schema" => "serviceradar.hypervisor_enrichment.v1",
        "provider" => provider,
        "hosts" => [
          %{
            "provider_ref" => host_ref,
            "name" => String.downcase(name),
            "status" => "online",
            "metadata" => %{"ip" => ip}
          }
        ]
      }
    }

    assert :ok = HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)

    assert [[host_uid]] =
             Repo.query!(
               """
               SELECT device_uid
               FROM platform.virtualization_hosts
               WHERE provider = $1 AND provider_ref = $2
               """,
               [provider, host_ref]
             ).rows

    assert is_binary(host_uid)
    assert String.starts_with?(host_uid, "sr:")
    refute host_uid == existing_uid

    decision = assert_hypervisor_name_review!(host_uid, existing_uid, ip, actor)
    assert decision.evidence["name"] == String.downcase(name)
    assert decision.evidence["ip"] == ip
    assert decision.evidence["incoming_device_uid"] == host_uid
    assert decision.evidence["existing_device_uid"] == existing_uid
    assert decision.occurrence_count == 1

    # Re-ingesting the now-existing host emits no review (created-only).
    assert :ok = HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)
    {:ok, decisions} = IdentityDecision.for_device(host_uid, actor: actor)

    assert [%{occurrence_count: 1}] =
             Enum.filter(
               decisions,
               &(&1.source == "hypervisor_name" and &1.reason == "hostname_agreement_not_identity")
             )
  end

  test "a guest whose only link to a live device is its name creates its own device and reviews only unique matches",
       %{actor: actor} do
    suffix = System.unique_integer([:positive])
    provider = "testhv"
    host_ref = "#{provider}:node:pve-guest-name-#{suffix}"
    unique_guest_ref = "#{provider}:guest:pve-guest-name-#{suffix}:vm:201"
    ambig_guest_ref = "#{provider}:guest:pve-guest-name-#{suffix}:vm:202"
    unique_name = "guest-unique-#{suffix}.example.com"
    ambig_name = "guest-ambig-#{suffix}.example.com"
    unique_ip = "192.0.2.#{rem(suffix, 100) + 10}"
    ambig_ip = "192.0.2.#{rem(suffix, 100) + 120}"
    unique_existing = "sr:existing-guest-unique-#{suffix}"
    ambig_existing_a = "sr:existing-guest-ambig-a-#{suffix}"
    ambig_existing_b = "sr:existing-guest-ambig-b-#{suffix}"

    for {uid, name} <- [
          {unique_existing, unique_name},
          {ambig_existing_a, ambig_name},
          {ambig_existing_b, ambig_name}
        ] do
      {:ok, _} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: uid,
            type: "Server",
            type_id: 1,
            name: name,
            hostname: name,
            discovery_sources: ["mapper"],
            is_managed: false
          },
          actor: actor
        )
        |> Ash.create()
    end

    payload = %{
      "details" => %{
        "schema" => "serviceradar.hypervisor_enrichment.v1",
        "provider" => provider,
        "hosts" => [
          %{
            "provider_ref" => host_ref,
            "name" => "pve-guest-name-#{suffix}.example.com",
            "status" => "online",
            "metadata" => %{"ip" => "198.51.100.#{rem(suffix, 200) + 1}"}
          }
        ],
        "guests" => [
          %{
            "provider_ref" => unique_guest_ref,
            "host_provider_ref" => host_ref,
            "name" => unique_name,
            "guest_type" => "vm",
            "vmid" => 201,
            "status" => "running"
          },
          %{
            "provider_ref" => ambig_guest_ref,
            "host_provider_ref" => host_ref,
            "name" => ambig_name,
            "guest_type" => "vm",
            "vmid" => 202,
            "status" => "running"
          }
        ],
        "network_interfaces" => [
          %{
            "provider_ref" => "#{unique_guest_ref}:net0",
            "host_provider_ref" => host_ref,
            "guest_provider_ref" => unique_guest_ref,
            "name" => "net0",
            "mac_address" => "00:00:5e:00:53:11",
            "ip_addresses" => ["#{unique_ip}/24"],
            "source" => "qemu_agent",
            "metadata" => %{"partition" => "default"}
          },
          %{
            "provider_ref" => "#{ambig_guest_ref}:net0",
            "host_provider_ref" => host_ref,
            "guest_provider_ref" => ambig_guest_ref,
            "name" => "net0",
            "mac_address" => "00:00:5e:00:53:12",
            "ip_addresses" => ["#{ambig_ip}/24"],
            "source" => "qemu_agent",
            "metadata" => %{"partition" => "default"}
          }
        ]
      }
    }

    assert :ok = HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)

    %{rows: guest_rows} =
      Repo.query!(
        """
        SELECT provider_ref, device_uid
        FROM platform.virtualization_guests
        WHERE provider = $1 AND provider_ref = ANY($2)
        """,
        [provider, [unique_guest_ref, ambig_guest_ref]]
      )

    guest_uids = Map.new(guest_rows, fn [ref, uid] -> {ref, uid} end)
    unique_uid = Map.fetch!(guest_uids, unique_guest_ref)
    ambig_uid = Map.fetch!(guest_uids, ambig_guest_ref)

    refute unique_uid == unique_existing
    refute ambig_uid in [ambig_existing_a, ambig_existing_b]

    assert_hypervisor_name_review!(unique_uid, unique_existing, unique_ip, actor)

    {:ok, ambig_decisions} = IdentityDecision.for_device(ambig_uid, actor: actor)

    refute Enum.any?(
             ambig_decisions,
             &(&1.source == "hypervisor_name" and &1.reason == "hostname_agreement_not_identity")
           )
  end

  test "two same-named guests created in one batch get one review for their pair", %{
    actor: actor
  } do
    suffix = System.unique_integer([:positive])
    provider = "testhv"
    host_ref = "#{provider}:node:pve-twin-#{suffix}"
    guest_a_ref = "#{provider}:guest:pve-twin-#{suffix}:vm:301"
    guest_b_ref = "#{provider}:guest:pve-twin-#{suffix}:vm:302"
    twin_name = "guest-twin-#{suffix}.example.com"
    ip_a = "192.0.2.#{rem(suffix, 100) + 10}"
    ip_b = "192.0.2.#{rem(suffix, 100) + 120}"

    guest = fn ref, vmid ->
      %{
        "provider_ref" => ref,
        "host_provider_ref" => host_ref,
        "name" => twin_name,
        "guest_type" => "vm",
        "vmid" => vmid,
        "status" => "running"
      }
    end

    nic = fn ref, mac, ip ->
      %{
        "provider_ref" => "#{ref}:net0",
        "host_provider_ref" => host_ref,
        "guest_provider_ref" => ref,
        "name" => "net0",
        "mac_address" => mac,
        "ip_addresses" => ["#{ip}/24"],
        "source" => "qemu_agent",
        "metadata" => %{"partition" => "default"}
      }
    end

    payload = %{
      "details" => %{
        "schema" => "serviceradar.hypervisor_enrichment.v1",
        "provider" => provider,
        "hosts" => [
          %{
            "provider_ref" => host_ref,
            "name" => "pve-twin-#{suffix}.example.com",
            "status" => "online",
            "metadata" => %{"ip" => "198.51.100.#{rem(suffix, 200) + 1}"}
          }
        ],
        "guests" => [guest.(guest_a_ref, 301), guest.(guest_b_ref, 302)],
        "network_interfaces" => [
          nic.(guest_a_ref, "00:00:5e:00:53:21", ip_a),
          nic.(guest_b_ref, "00:00:5e:00:53:22", ip_b)
        ]
      }
    }

    assert :ok = HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)

    %{rows: guest_rows} =
      Repo.query!(
        """
        SELECT provider_ref, device_uid
        FROM platform.virtualization_guests
        WHERE provider = $1 AND provider_ref = ANY($2)
        """,
        [provider, [guest_a_ref, guest_b_ref]]
      )

    guest_uids = Map.new(guest_rows, fn [ref, uid] -> {ref, uid} end)
    uid_a = Map.fetch!(guest_uids, guest_a_ref)
    uid_b = Map.fetch!(guest_uids, guest_b_ref)
    refute uid_a == uid_b

    {:ok, decisions} = IdentityDecision.for_device(uid_a, actor: actor)

    assert [_one] =
             Enum.filter(
               decisions,
               &(&1.source == "hypervisor_name" and
                   &1.reason == "hostname_agreement_not_identity" and
                   &1.device_uids == Enum.sort([uid_a, uid_b]))
             )
  end

  test "keeps created device and name review when a later persist step fails", %{actor: actor} do
    suffix = System.unique_integer([:positive])
    provider = "testhv"
    host_ref = "#{provider}:node:pve-later-fail-#{suffix}"
    existing_uid = "sr:existing-later-fail-#{suffix}"
    name = "pve-later-fail-#{suffix}.example.com"
    ip = "203.0.113.#{rem(suffix, 200) + 1}"

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: existing_uid,
          type: "Server",
          type_id: 1,
          name: name,
          hostname: name,
          discovery_sources: ["mapper"],
          is_managed: false
        },
        actor: actor
      )
      |> Ash.create()

    payload = %{
      "details" => %{
        "schema" => "serviceradar.hypervisor_enrichment.v1",
        "provider" => provider,
        "clusters" => [
          %{
            "provider_ref" => "#{provider}:cluster:bad-#{suffix}",
            "name" => "bad-cluster-#{suffix}",
            "identity_state" => "invalid-state"
          }
        ],
        "hosts" => [
          %{
            "provider_ref" => host_ref,
            "name" => name,
            "status" => "online",
            "metadata" => %{"ip" => ip}
          }
        ]
      }
    }

    assert {:error, _reason} = HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)

    assert [[created_uid]] =
             Repo.query!(
               """
               SELECT di.device_id
               FROM platform.device_identifiers di
               JOIN platform.ocsf_devices d ON d.uid = di.device_id AND d.deleted_at IS NULL
               WHERE di.identifier_type = 'integration_id' AND di.identifier_value = $1
               """,
               [host_ref]
             ).rows

    refute created_uid == existing_uid
    assert_hypervisor_name_review!(created_uid, existing_uid, ip, actor)
  end

  defp assert_hypervisor_name_review!(incoming_uid, existing_uid, ip, actor) do
    pair = Enum.sort([incoming_uid, existing_uid])
    {:ok, decisions} = IdentityDecision.for_device(existing_uid, actor: actor)

    decision =
      Enum.find(
        decisions,
        &(&1.decision_kind == :policy_block and
            &1.reason == "hostname_agreement_not_identity" and
            &1.source == "hypervisor_name" and
            &1.device_uids == pair and
            &1.subject == ip)
      )

    assert decision, "expected hypervisor_name decision for #{inspect(pair)}"

    {:ok, tasks} = DeduplicationTask.for_device(existing_uid, actor: actor)
    assert Enum.any?(tasks, &(&1.device_uids == pair and &1.status == :open))
    decision
  end

  test "resolves hosts to existing devices by host NIC MAC identity", %{actor: actor} do
    suffix = System.unique_integer([:positive])
    provider = "testhv"
    host_ref = "#{provider}:node:esx-mac-#{suffix}"
    existing_uid = "sr:existing-host-mac-#{suffix}"
    mac = "02:00:00:66:#{rem(suffix, 90) + 10}:31"
    normalized_mac = IdentityReconciler.normalize_mac(mac)

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: existing_uid,
          type: "Server",
          type_id: 1,
          name: "esx-host-mac-#{suffix}",
          hostname: "esx-host-mac-#{suffix}.lab.example",
          discovery_sources: ["mapper"],
          is_managed: false
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, _identifier} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(
        :register,
        %{
          device_id: existing_uid,
          identifier_type: :mac,
          identifier_value: normalized_mac,
          partition: "default",
          source: "mapper"
        },
        actor: actor
      )
      |> Ash.create()

    payload = %{
      "details" => %{
        "schema" => "serviceradar.hypervisor_enrichment.v1",
        "provider" => provider,
        "hosts" => [
          %{
            # Name intentionally does not match the existing device: only the
            # NIC MAC ties the host to it.
            "provider_ref" => host_ref,
            "name" => "esx-mac-#{suffix}",
            "status" => "online",
            "metadata" => %{}
          }
        ],
        "network_interfaces" => [
          %{
            "provider_ref" => "#{provider}:nic:esx-mac-#{suffix}:vmnic0",
            "host_provider_ref" => host_ref,
            "name" => "vmnic0",
            "mac_address" => mac,
            "address" => "10.62.#{rem(suffix, 200)}.11",
            "source" => "host_config"
          }
        ]
      }
    }

    assert :ok = HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)

    assert [[^existing_uid]] =
             Repo.query!(
               """
               SELECT device_uid
               FROM platform.virtualization_hosts
               WHERE provider = $1 AND provider_ref = $2
               """,
               [provider, host_ref]
             ).rows

    # No parallel placeholder device was minted for the host.
    assert [[^existing_uid, ^host_ref]] =
             Repo.query!(
               """
               SELECT device_id, identifier_value
               FROM platform.device_identifiers
               WHERE identifier_type = 'integration_id' AND identifier_value = $1
               """,
               [host_ref]
             ).rows
  end

  test "rejects new legacy Proxmox v2 writes", %{actor: actor} do
    suffix = System.unique_integer([:positive])
    provider = "proxmox"
    cluster = "farm-#{suffix}"
    node = "pve-legacy-#{suffix}"
    guest_name = "legacy-guest-#{suffix}"
    guest_ref = "#{provider}:guest:#{node}:qemu:132"
    v2_id = "proxmox:v2:#{cluster}:vm:132"

    payload = %{
      "details" => %{
        "schema" => "serviceradar.hypervisor_enrichment.v1",
        "provider" => provider,
        "guests" => [
          %{
            "provider_ref" => guest_ref,
            "host_provider_ref" => "#{provider}:node:#{node}",
            "name" => guest_name,
            "guest_type" => "vm",
            "vmid" => 132,
            "status" => "running",
            "metadata" => %{"integration_id" => v2_id}
          }
        ]
      }
    }

    assert {:refused, :proxmox_v3_identity_required, %{provider_ref: ^guest_ref}} =
             HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)

    assert [] ==
             Repo.query!(
               """
               SELECT id
               FROM platform.virtualization_guests
               WHERE provider = $1 AND provider_ref = $2
               """,
               [provider, guest_ref]
             ).rows
  end

  test "does not let virtual guests claim an agent-managed host UID", %{actor: actor} do
    suffix = System.unique_integer([:positive])
    provider = "testhv"
    host_uid = "sr:agent-managed-hv-parent-#{suffix}"
    host_ref = "#{provider}:node:pve-parent-#{suffix}"
    guest_ref = "#{provider}:guest:pve-parent-#{suffix}:vm:133"

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: host_uid,
          type: "Server",
          type_id: 1,
          name: "agent-managed-parent-#{suffix}",
          hostname: "agent-managed-parent-#{suffix}",
          agent_id: "agent-hv-parent-#{suffix}",
          discovery_sources: ["agent", "sysmon"],
          is_managed: true
        },
        actor: actor
      )
      |> Ash.create()

    payload = %{
      "details" => %{
        "schema" => "serviceradar.hypervisor_enrichment.v1",
        "provider" => provider,
        "hosts" => [
          %{
            "provider_ref" => host_ref,
            "device_uid" => host_uid,
            "name" => "pve-parent-#{suffix}",
            "status" => "online",
            "metadata" => %{}
          }
        ],
        "guests" => [
          %{
            "provider_ref" => guest_ref,
            "host_provider_ref" => host_ref,
            "device_uid" => host_uid,
            "name" => "vm-parent-#{suffix}",
            "guest_type" => "vm",
            "vmid" => 133,
            "status" => "running"
          }
        ],
        "network_interfaces" => [
          %{
            "provider_ref" => "#{provider}:guest-nic:pve-parent-#{suffix}:vm:133:net0",
            "host_provider_ref" => host_ref,
            "guest_provider_ref" => guest_ref,
            "name" => "net0",
            "mac_address" => "02:00:00:00:85:01",
            "ip_addresses" => ["10.66.#{rem(suffix, 200)}.13/24"],
            "source" => "config"
          }
        ]
      }
    }

    assert :ok = HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)

    [[guest_uid]] =
      Repo.query!(
        """
        SELECT device_uid
        FROM platform.virtualization_guests
        WHERE provider = $1 AND provider_ref = $2
        """,
        [provider, guest_ref]
      ).rows

    assert String.starts_with?(guest_uid, "sr:")
    assert guest_uid != host_uid

    assert [[guest_uid, "Virtual", 6, guest_ref]] ==
             Repo.query!(
               """
               SELECT d.uid, d.type, d.type_id, di.identifier_value
               FROM platform.ocsf_devices d
               JOIN platform.device_identifiers di
                 ON di.device_id = d.uid
                AND di.identifier_type = 'integration_id'
               WHERE d.uid = $1
               """,
               [guest_uid]
             ).rows
  end

  test "binds Proxmox result to server-owned integration identity and ignores supplied UID", %{
    actor: actor
  } do
    suffix = System.unique_integer([:positive])
    provider = "proxmox"
    native_cluster_id = "network-#{suffix}"
    native_node_id = "pve-network-ip-#{suffix}"

    {:ok, host_identity} =
      IntegrationIdentity.proxmox_v3_fields(
        Ecto.UUID.generate(),
        Ecto.UUID.generate(),
        native_cluster_id,
        "node",
        native_node_id
      )

    host_ref = host_identity.provider_ref
    host_uid = "sr:existing-hv-network-ip-#{suffix}"
    unrelated_uid = "sr:unrelated-hv-network-ip-#{suffix}"
    host_ip = "10.55.#{rem(suffix, 200)}.11"

    {:ok, link_local_nic_ref} =
      IntegrationIdentity.proxmox_v3_child_ref(
        host_identity.provider_instance_ref,
        "nic",
        [host_ref, "eno1"]
      )

    {:ok, management_nic_ref} =
      IntegrationIdentity.proxmox_v3_child_ref(
        host_identity.provider_instance_ref,
        "nic",
        [host_ref, "vmbr0"]
      )

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: host_uid,
          type: "Hypervisor",
          type_id: 99,
          name: "pve-network-ip-#{suffix}",
          hostname: "pve-network-ip-#{suffix}",
          discovery_sources: ["mapper"],
          is_managed: false
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, _unrelated_device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: unrelated_uid,
          type: "Server",
          type_id: 1,
          name: "unrelated-network-ip-#{suffix}",
          hostname: "unrelated-network-ip-#{suffix}",
          discovery_sources: ["mapper"],
          is_managed: false
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, _identifier} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(
        :register,
        %{
          device_id: host_uid,
          identifier_type: :integration_id,
          identifier_value: host_ref,
          partition: "default",
          source: "serviceradar"
        },
        actor: actor
      )
      |> Ash.create()

    payload = %{
      "details" => %{
        "schema" => "serviceradar.hypervisor_enrichment.v1",
        "provider" => provider,
        "hosts" => [
          Map.merge(host_identity, %{
            "device_uid" => unrelated_uid,
            "name" => native_node_id,
            "status" => "online",
            "metadata" => %{"partition" => "default"}
          })
        ],
        "network_interfaces" => [
          %{
            "provider_ref" => link_local_nic_ref,
            "host_provider_ref" => host_ref,
            "name" => "eno1",
            "address" => "169.254.10.1",
            "source" => "host_config",
            "metadata" => %{"partition" => "default"}
          },
          %{
            "provider_ref" => management_nic_ref,
            "host_provider_ref" => host_ref,
            "name" => "vmbr0",
            "address" => host_ip,
            "cidr" => "#{host_ip}/24",
            "source" => "host_config",
            "metadata" => %{"partition" => "default"}
          }
        ]
      }
    }

    assert :ok =
             HypervisorEnrichmentIngestor.ingest(payload, %{},
               actor: actor,
               source_scope: %{
                 integration_id: host_identity.integration_id,
                 controller_id: host_identity.controller_id,
                 partition_id: "default"
               }
             )

    assert [[^host_uid, ^host_ip]] =
             Repo.query!(
               """
               SELECT uid, ip
               FROM platform.ocsf_devices
               WHERE uid = $1
               """,
               [host_uid]
             ).rows

    assert [[^unrelated_uid, nil]] =
             Repo.query!(
               "SELECT uid, ip FROM platform.ocsf_devices WHERE uid = $1",
               [unrelated_uid]
             ).rows

    assert [[true, "hypervisor_enrichment", "pve-api"]] =
             Repo.query!(
               """
               SELECT
                 metadata->>'proxmox_candidate' = 'true',
                 metadata->>'proxmox_candidate_source',
                 metadata->>'proxmox_candidate_service'
               FROM platform.ocsf_devices
               WHERE uid = $1
               """,
               [host_uid]
             ).rows

    assert [[^host_uid, ^host_ip]] =
             Repo.query!(
               """
               SELECT device_uid, metadata->>'ip'
               FROM platform.virtualization_hosts
               WHERE provider = $1 AND provider_ref = $2
               """,
               [provider, host_ref]
             ).rows
  end

  test "links guests to existing discovered devices by MAC and backfills IP evidence", %{
    actor: actor
  } do
    suffix = System.unique_integer([:positive])
    provider = "testhv"
    host_ref = "#{provider}:node:pve-identity-#{suffix}"
    guest_ref = "#{provider}:guest:pve-identity-#{suffix}:lxc:201"
    existing_uid = "sr:mapper-guest-#{suffix}"
    mac = "02:00:00:44:#{rem(suffix, 90) + 10}:21"
    normalized_mac = IdentityReconciler.normalize_mac(mac)
    ip = "10.44.#{rem(suffix, 200)}.21"
    cidr = "#{ip}/24"

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: existing_uid,
          type: "Server",
          type_id: 1,
          name: "mapper-guest-#{suffix}",
          hostname: "mapper-guest-#{suffix}",
          discovery_sources: ["mapper"],
          is_managed: false
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, _identifier} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(
        :register,
        %{
          device_id: existing_uid,
          identifier_type: :mac,
          identifier_value: normalized_mac,
          partition: "default",
          source: "mapper"
        },
        actor: actor
      )
      |> Ash.create()

    payload = %{
      "details" => %{
        "schema" => "serviceradar.hypervisor_enrichment.v1",
        "provider" => provider,
        "hosts" => [
          %{
            "provider_ref" => host_ref,
            "name" => "pve-identity-#{suffix}",
            "status" => "online",
            "metadata" => %{"ip" => "10.44.#{rem(suffix, 200)}.10"}
          }
        ],
        "guests" => [
          %{
            "provider_ref" => guest_ref,
            "host_provider_ref" => host_ref,
            "name" => "lxc-identity-#{suffix}",
            "guest_type" => "container",
            "vmid" => 201,
            "status" => "running"
          }
        ],
        "network_interfaces" => [
          %{
            "provider_ref" => "#{provider}:guest-nic:pve-identity-#{suffix}:lxc:201:eth0",
            "host_provider_ref" => host_ref,
            "guest_provider_ref" => guest_ref,
            "name" => "eth0",
            "mac_address" => mac,
            "ip_addresses" => [cidr],
            "source" => "lxc_interfaces",
            "metadata" => %{"partition" => "default"}
          }
        ]
      }
    }

    assert :ok = HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)

    assert [[^existing_uid, ^ip]] =
             Repo.query!(
               """
               SELECT uid, ip
               FROM platform.ocsf_devices
               WHERE uid = $1
               """,
               [existing_uid]
             ).rows

    assert [[^existing_uid, ^guest_ref]] =
             Repo.query!(
               """
               SELECT device_uid, provider_ref
               FROM platform.virtualization_guests
               WHERE provider = $1 AND provider_ref = $2
               """,
               [provider, guest_ref]
             ).rows

    assert [[^existing_uid, "eth0", ^mac, [^cidr], "lxc_interfaces"]] =
             Repo.query!(
               """
               SELECT device_uid, name, mac_address, ip_addresses, source
               FROM platform.virtualization_network_interfaces
               WHERE provider = $1 AND guest_provider_ref = $2
               """,
               [provider, guest_ref]
             ).rows
  end

  test "failed identifier or device lookups do not mint placeholder devices", %{actor: actor} do
    suffix = System.unique_integer([:positive])
    provider = "testhv-fail"
    host_ref = "#{provider}:node:pve-fail-#{suffix}"
    guest_ref = "#{provider}:guest:pve-fail-#{suffix}:vm:999"

    payload = %{
      "details" => %{
        "schema" => "serviceradar.hypervisor_enrichment.v1",
        "provider" => provider,
        "hosts" => [
          %{
            "provider_ref" => host_ref,
            "name" => "pve-fail-#{suffix}",
            "status" => "online",
            "metadata" => %{"ip" => "192.0.2.#{rem(suffix, 200) + 10}/24"}
          }
        ],
        "guests" => [
          %{
            "provider_ref" => guest_ref,
            "host_provider_ref" => host_ref,
            "name" => "vm-fail-#{suffix}",
            "guest_type" => "vm",
            "vmid" => 999,
            "status" => "online"
          }
        ],
        "network_interfaces" => [
          %{
            "provider_ref" => "#{provider}:guest-nic:pve-fail-#{suffix}:vm:999:net0",
            "host_provider_ref" => host_ref,
            "guest_provider_ref" => guest_ref,
            "name" => "net0",
            "mac_address" => "02:00:00:00:#{rem(suffix, 90) + 10}:99",
            "ip_addresses" => ["192.0.2.#{rem(suffix, 200) + 20}/24"],
            "source" => "config"
          }
        ]
      }
    }

    # An unshared process cannot checkout a connection from the test sandbox,
    # replicating a DB query failure / timeout.
    parent = self()

    spawn(fn ->
      send(
        parent,
        {:ingest_result, HypervisorEnrichmentIngestor.ingest(payload, %{}, actor: actor)}
      )
    end)

    assert_receive {:ingest_result, result}, 30_000
    assert {:error, _reason} = result

    # Assert no device or virtualization record was created
    assert [] =
             Repo.query!(
               """
               SELECT uid FROM platform.ocsf_devices
               WHERE hostname IN ($1, $2)
               """,
               ["pve-fail-#{suffix}", "vm-fail-#{suffix}"]
             ).rows

    assert [] =
             Repo.query!(
               """
               SELECT device_uid FROM platform.virtualization_hosts
               WHERE provider = $1 AND provider_ref = $2
               """,
               [provider, host_ref]
             ).rows
  end

  test "merges pre-existing IP-less Proxmox guest, swept IP holder, and AWX host into one device and retires legacy proxmox:vm:* records",
       %{actor: actor} do
    suffix = System.unique_integer([:positive])
    node_name = "pve-merge-#{suffix}"
    native_cluster_id = "cluster-merge-#{suffix}"
    vmid = 500 + rem(suffix, 400)

    source_scope = %{
      integration_id: Ecto.UUID.generate(),
      controller_id: Ecto.UUID.generate(),
      partition_id: "default"
    }

    {:ok, guest_identity} =
      IntegrationIdentity.proxmox_v3_fields(
        source_scope.integration_id,
        source_scope.controller_id,
        native_cluster_id,
        "qemu",
        vmid
      )

    guest_ref = guest_identity.provider_ref
    guest_uid = "sr:" <> Ecto.UUID.generate()
    swept_uid = "sr:" <> Ecto.UUID.generate()
    awx_uid = "sr:" <> Ecto.UUID.generate()
    legacy_uid = "sr:" <> Ecto.UUID.generate()
    legacy_integration_id = "proxmox:vm:qemu/#{vmid}"

    octet4 = rem(suffix, 200) + 10
    guest_ip = "198.51.100.#{rem(octet4, 240) + 10}"
    guest_cidr = "#{guest_ip}/24"
    mac_hex = suffix |> rem(250) |> Integer.to_string(16) |> String.pad_leading(2, "0")
    guest_mac = "02:AA:BB:CC:#{String.upcase(mac_hex)}:11"
    normalized_mac = "02AABBCC#{String.upcase(mac_hex)}11"

    # 1. Pre-existing IP-less Proxmox guest device
    {:ok, _} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: guest_uid,
          type: "Virtual",
          type_id: 1,
          name: "vm-#{vmid}",
          hostname: "vm-#{vmid}",
          discovery_sources: ["proxmox"],
          metadata: %{
            "integration_id" => guest_ref,
            "hypervisor_provider" => "proxmox",
            "hypervisor_guest_ref" => guest_ref
          }
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, _} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(
        :register,
        %{
          device_id: guest_uid,
          identifier_type: :integration_id,
          identifier_value: guest_ref,
          partition: "default",
          source: "proxmox"
        },
        actor: actor
      )
      |> Ash.create()

    # 2. Live swept device holding the guest's IP (without a MAC identifier yet)
    {:ok, _} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: swept_uid,
          ip: guest_ip,
          type: "Server",
          type_id: 1,
          name: "swept-#{vmid}",
          hostname: "swept-#{vmid}",
          discovery_sources: ["sweep", "mapper"]
        },
        actor: actor
      )
      |> Ash.create()

    # 3. Live IP-less AWX host referencing the same Proxmox (node, vmid) and ansible_host
    awx_integration_id = "awx:v2:ctrl-#{suffix}:host:#{vmid}"

    {:ok, _} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: awx_uid,
          type: "Server",
          type_id: 1,
          name: "awx-#{vmid}",
          hostname: "awx-#{vmid}",
          discovery_sources: ["awx"],
          metadata: %{
            "integration_id" => awx_integration_id,
            "awx" => %{
              "ansible_host" => guest_ip,
              "proxmox_vmid" => Integer.to_string(vmid),
              "proxmox_node" => node_name
            }
          }
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, _} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(
        :register,
        %{
          device_id: awx_uid,
          identifier_type: :integration_id,
          identifier_value: awx_integration_id,
          partition: "default",
          source: "awx"
        },
        actor: actor
      )
      |> Ash.create()

    # 4. Legacy proxmox:vm:qemu/<vmid> device record
    {:ok, _} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: legacy_uid,
          type: "Virtual",
          type_id: 1,
          name: "qemu/#{vmid}",
          hostname: "qemu/#{vmid}",
          discovery_sources: ["proxmox"]
        },
        actor: actor
      )
      |> Ash.create()

    Repo.query!(
      """
      INSERT INTO platform.device_identifiers
        (device_id, identifier_type, identifier_value, partition, confidence, source, first_seen, last_seen, verified, metadata)
      VALUES ($1, 'integration_id', $2, 'default', 'strong', 'proxmox', NOW(), NOW(), false, '{}'::jsonb)
      """,
      [legacy_uid, legacy_integration_id]
    )

    payload = %{
      "observed_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "details" => %{
        "schema" => "serviceradar.proxmox_enrichment.v1",
        "targets" => [
          %{
            "cluster" => [%{"type" => "cluster", "name" => native_cluster_id}],
            "nodes" => [
              %{
                "node" => node_name,
                "status" => "online",
                "ip" => "192.0.2.#{rem(octet4, 200) + 1}"
              }
            ],
            "guests" => [
              %{
                "node" => node_name,
                "type" => "qemu",
                "vmid" => vmid,
                "name" => "vm-#{vmid}",
                "status" => "running",
                "interfaces" => [
                  %{
                    "name" => "eth0",
                    "mac_address" => guest_mac,
                    "ip_addresses" => [guest_cidr],
                    "source" => "config+agent"
                  }
                ]
              }
            ]
          }
        ]
      }
    }

    assert :ok =
             ProxmoxEnrichmentIngestor.ingest(payload, %{},
               actor: actor,
               source_scope: source_scope
             )

    # Guest device owns the IP and MAC (swept merged via MAC), while AWX stays separate on address alone
    assert [[^guest_uid, ^guest_ip, ^normalized_mac, nil]] =
             Repo.query!(
               """
               SELECT uid, ip, mac, deleted_at
               FROM platform.ocsf_devices
               WHERE uid = $1
               """,
               [guest_uid]
             ).rows

    assert [[swept_deleted_at]] =
             Repo.query!(
               "SELECT deleted_at FROM platform.ocsf_devices WHERE uid = $1",
               [swept_uid]
             ).rows

    assert swept_deleted_at

    assert [[nil]] =
             Repo.query!(
               "SELECT deleted_at FROM platform.ocsf_devices WHERE uid = $1",
               [awx_uid]
             ).rows

    assert [[^guest_uid]] =
             Repo.query!(
               """
               SELECT device_id
               FROM platform.device_identifiers
               WHERE identifier_type = 'mac' AND identifier_value = $1 AND partition = 'default'
               """,
               [normalized_mac]
             ).rows

    # Legacy proxmox:vm:qemu/<vmid> record is retired through source retirement
    assert [[^legacy_uid, "source_absent"]] =
             Repo.query!(
               """
               SELECT device_id, archive_reason
               FROM platform.device_identifier_archive
               WHERE device_id = $1 AND identifier_value = $2
               """,
               [legacy_uid, legacy_integration_id]
             ).rows

    assert [[legacy_retired_at, "source_retired"]] =
             Repo.query!(
               """
               SELECT source_retired_at, metadata->>'identity_state'
               FROM platform.ocsf_devices
               WHERE uid = $1
               """,
               [legacy_uid]
             ).rows

    assert legacy_retired_at
  end

  # Proxmox clusters reuse node names and VMIDs, and an AWX host does not say which cluster it
  # came from, so the pair alone must not hand a guest of one cluster the AWX host of another.
  test "a Proxmox guest does not adopt an AWX host that shares only its node name and VMID",
       %{actor: actor} do
    suffix = System.unique_integer([:positive])
    node_name = "pve01"
    vmid = 100 + rem(suffix, 900_000)
    awx_uid = "sr:" <> Ecto.UUID.generate()
    awx_integration_id = "awx:v2:ctrl-#{suffix}:host:#{suffix}"

    source_scope = %{
      integration_id: Ecto.UUID.generate(),
      controller_id: Ecto.UUID.generate(),
      partition_id: "default"
    }

    {:ok, guest_identity} =
      IntegrationIdentity.proxmox_v3_fields(
        source_scope.integration_id,
        source_scope.controller_id,
        "cluster01",
        "qemu",
        vmid
      )

    {:ok, _} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: awx_uid,
          type: "Server",
          type_id: 1,
          name: "host#{suffix}",
          hostname: "host#{suffix}",
          discovery_sources: ["awx"],
          metadata: %{
            "integration_id" => awx_integration_id,
            "awx" => %{
              "ansible_host" => "192.0.2.10",
              "proxmox_vmid" => Integer.to_string(vmid),
              "proxmox_node" => node_name
            }
          }
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, _} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(
        :register,
        %{
          device_id: awx_uid,
          identifier_type: :integration_id,
          identifier_value: awx_integration_id,
          partition: "default",
          source: "awx"
        },
        actor: actor
      )
      |> Ash.create()

    # The guest reports no address (no guest agent), so nothing contradicts the AWX host either,
    # and an address-less guest gets no device of its own (its device_uid may be nil).
    payload = %{
      "observed_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "details" => %{
        "schema" => "serviceradar.proxmox_enrichment.v1",
        "targets" => [
          %{
            "cluster" => [%{"type" => "cluster", "name" => "cluster01"}],
            "nodes" => [%{"node" => node_name, "status" => "online"}],
            "guests" => [
              %{
                "node" => node_name,
                "type" => "qemu",
                "vmid" => vmid,
                "name" => "vm#{vmid}",
                "status" => "running",
                "interfaces" => [
                  %{"name" => "net0", "mac_address" => "00:00:5E:00:53:01", "source" => "config"}
                ]
              }
            ]
          }
        ]
      }
    }

    assert :ok =
             ProxmoxEnrichmentIngestor.ingest(payload, %{},
               actor: actor,
               source_scope: source_scope
             )

    assert [[guest_uid]] =
             Repo.query!(
               "SELECT device_uid FROM platform.virtualization_guests WHERE provider_ref = $1",
               [guest_identity.provider_ref]
             ).rows

    refute guest_uid == awx_uid

    assert [[nil]] =
             Repo.query!("SELECT deleted_at FROM platform.ocsf_devices WHERE uid = $1", [awx_uid]).rows

    assert [] =
             Repo.query!(
               "SELECT to_device_id FROM platform.merge_audit WHERE from_device_id = $1",
               [awx_uid]
             ).rows
  end

  # A locally administered MAC is assigned by software and repeats across machines, and a group
  # (multicast) address names no single NIC, so an AWX host that shares only such a MAC (and an
  # address) with a guest must not be adopted by it.
  for {kind, shared_mac} <- [
        {"locally administered", "02:00:00:00:01:05"},
        {"multicast group", "01:00:5E:00:00:01"}
      ] do
    @shared_mac shared_mac
    test "a Proxmox guest does not adopt an AWX host that shares only a #{kind} MAC",
         %{actor: actor} do
      suffix = System.unique_integer([:positive])
      node_name = "pve01"
      vmid = 100 + rem(suffix, 900_000)
      guest_ip = "198.51.100.#{rem(suffix, 240) + 10}"
      mac = @shared_mac
      awx_uid = "sr:" <> Ecto.UUID.generate()
      awx_integration_id = "awx:v2:ctrl-#{suffix}:host:#{suffix}"

      source_scope = %{
        integration_id: Ecto.UUID.generate(),
        controller_id: Ecto.UUID.generate(),
        partition_id: "default"
      }

      {:ok, guest_identity} =
        IntegrationIdentity.proxmox_v3_fields(
          source_scope.integration_id,
          source_scope.controller_id,
          "cluster01",
          "qemu",
          vmid
        )

      {:ok, _} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: awx_uid,
            ip: guest_ip,
            type: "Server",
            type_id: 1,
            name: "host#{suffix}",
            hostname: "host#{suffix}",
            discovery_sources: ["awx"],
            metadata: %{
              "integration_id" => awx_integration_id,
              "awx" => %{
                "ansible_host" => guest_ip,
                "mac_addresses" => [mac]
              }
            }
          },
          actor: actor
        )
        |> Ash.create()

      {:ok, _} =
        DeviceIdentifier
        |> Ash.Changeset.for_create(
          :register,
          %{
            device_id: awx_uid,
            identifier_type: :integration_id,
            identifier_value: awx_integration_id,
            partition: "default",
            source: "awx"
          },
          actor: actor
        )
        |> Ash.create()

      payload = %{
        "observed_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "details" => %{
          "schema" => "serviceradar.proxmox_enrichment.v1",
          "targets" => [
            %{
              "cluster" => [%{"type" => "cluster", "name" => "cluster01"}],
              "nodes" => [%{"node" => node_name, "status" => "online"}],
              "guests" => [
                %{
                  "node" => node_name,
                  "type" => "qemu",
                  "vmid" => vmid,
                  "name" => "vm#{vmid}",
                  "status" => "running",
                  "interfaces" => [
                    %{
                      "name" => "eth0",
                      "mac_address" => mac,
                      "ip_addresses" => ["#{guest_ip}/24"],
                      "source" => "config+agent"
                    }
                  ]
                }
              ]
            }
          ]
        }
      }

      assert :ok =
               ProxmoxEnrichmentIngestor.ingest(payload, %{},
                 actor: actor,
                 source_scope: source_scope
               )

      assert [[guest_uid]] =
               Repo.query!(
                 "SELECT device_uid FROM platform.virtualization_guests WHERE provider_ref = $1",
                 [guest_identity.provider_ref]
               ).rows

      refute guest_uid == awx_uid

      assert [[nil]] =
               Repo.query!(
                 "SELECT deleted_at FROM platform.ocsf_devices WHERE uid = $1",
                 [awx_uid]
               ).rows

      assert [] =
               Repo.query!(
                 "SELECT to_device_id FROM platform.merge_audit WHERE from_device_id = $1",
                 [awx_uid]
               ).rows
    end
  end

  test "ArchiveDisplacedBridgeIdentityAliases archives only non-config host-internal replaced_primary_address aliases and is idempotent",
       %{actor: actor} do
    if !Code.ensure_loaded?(ArchiveDisplacedBridgeIdentityAliases) do
      Code.require_file(
        Path.expand(
          "../../../priv/repo/migrations/20261025203100_archive_displaced_bridge_identity_aliases.exs",
          __DIR__
        )
      )
    end

    suffix = System.unique_integer([:positive])
    octet3 = rem(suffix, 200) + 10
    octet4 = rem(div(suffix, 200), 200) + 10
    vmid = rem(suffix, 8000) + 1000
    guest_uid = "sr:guest-bridge-repair-#{suffix}"
    primary_ip = "198.51.100.#{octet4}"
    bridge_ip = "192.0.2.#{octet3}"
    config_bridge_ip = "203.0.113.#{octet3}"
    plus_bridge_ip = "10.1.1.#{octet4}"
    secondary_lan_ip = "198.51.100.#{rem(octet4 + 1, 250) + 1}"

    guest_mac =
      "AA:BB:CC:DD:#{octet3 |> Integer.to_string(16) |> String.pad_leading(2, "0")}:#{octet4 |> Integer.to_string(16) |> String.pad_leading(2, "0")}"

    {:ok, host} =
      VirtualizationHost
      |> Ash.Changeset.for_create(
        :create,
        %{
          provider: "testhv",
          provider_ref: "testhv:node:pve-bridge-repair-#{suffix}",
          name: "pve-bridge-repair-#{suffix}"
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, _} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: guest_uid,
          ip: primary_ip,
          name: "vm-#{vmid}",
          hostname: "vm-#{vmid}"
        },
        actor: actor
      )
      |> Ash.create()

    now = DateTime.truncate(DateTime.utc_now(), :second)

    # Insert replaced_primary_address aliases:
    # 1. bridge_ip on non-config docker0 -> archived
    # 2. config_bridge_ip on config,guest_agent br-lan0 -> remains detected
    # 3. plus_bridge_ip on config+agent br-plus0 -> archived (`+` is not a config delimiter)
    # 4. secondary_lan_ip on eth1 -> remains detected (non-host-internal interface)
    for ip <- [bridge_ip, config_bridge_ip, plus_bridge_ip, secondary_lan_ip] do
      Repo.query!(
        """
        INSERT INTO platform.device_alias_states
          (id, device_id, partition, alias_type, alias_value, state, first_seen_at, last_seen_at, sighting_count, metadata, inserted_at, updated_at)
        VALUES ($1, $2, 'default', 'ip', $3, 'detected', $4, $4, 1, '{"source":"replaced_primary_address"}'::jsonb, $4, $4)
        """,
        [Ecto.UUID.bingenerate(), guest_uid, ip, now]
      )
    end

    for {if_name, source, ip} <- [
          {"docker0", "agent", bridge_ip},
          {"br-lan0", "config,guest_agent", config_bridge_ip},
          {"br-plus0", "config+agent", plus_bridge_ip},
          {"eth1", "agent", secondary_lan_ip}
        ] do
      Repo.query!(
        """
        INSERT INTO platform.virtualization_network_interfaces
          (id, provider, provider_ref, host_id, device_uid, name, source, mac_address, address, cidr, ip_addresses, exists, metadata, observed_at, inserted_at, updated_at)
        VALUES ($1, 'testhv', $2, $3, $4, $5, $6, $7, $8, $9, $10, true, '{}'::jsonb, $11, $11, $11)
        """,
        [
          Ecto.UUID.bingenerate(),
          "testhv:guest-nic:#{suffix}:#{if_name}",
          Ecto.UUID.dump!(host.id),
          guest_uid,
          if_name,
          source,
          guest_mac,
          ip,
          "#{ip}/24",
          ["#{ip}/24"],
          now
        ]
      )
    end

    repair_sql = apply(ArchiveDisplacedBridgeIdentityAliases, :repair_sql, ["platform"])

    assert %{num_rows: 2} = Repo.query!(repair_sql)

    assert [
             [^plus_bridge_ip, "archived"],
             [^bridge_ip, "archived"],
             [^secondary_lan_ip, "detected"],
             [^config_bridge_ip, "detected"]
           ] =
             Repo.query!(
               """
               SELECT alias_value, state
               FROM platform.device_alias_states
               WHERE device_id = $1
               ORDER BY state ASC, alias_value ASC
               """,
               [guest_uid]
             ).rows

    # Idempotent second run touches zero rows
    assert %{num_rows: 0} = Repo.query!(repair_sql)
  end

  test "ArchiveDisplacedBridgeIdentityAliases does not treat a guest NIC as the hypervisor host's interface",
       %{actor: actor} do
    if !Code.ensure_loaded?(ArchiveDisplacedBridgeIdentityAliases) do
      Code.require_file(
        Path.expand(
          "../../../priv/repo/migrations/20261025203100_archive_displaced_bridge_identity_aliases.exs",
          __DIR__
        )
      )
    end

    suffix = System.unique_integer([:positive])
    octet3 = rem(suffix, 200) + 10
    octet4 = rem(div(suffix, 200), 200) + 10
    host_uid = "sr:host-bridge-repair-#{suffix}"
    primary_ip = "198.51.100.#{octet4}"
    guest_bridge_ip = "192.0.2.#{octet3}"
    host_bridge_ip = "203.0.113.#{octet3}"

    {:ok, _} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: host_uid,
          ip: primary_ip,
          name: "pve-host-#{suffix}",
          hostname: "pve-host-#{suffix}"
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, host} =
      VirtualizationHost
      |> Ash.Changeset.for_create(
        :create,
        %{
          provider: "testhv",
          provider_ref: "testhv:node:pve-host-bridge-#{suffix}",
          name: "pve-host-bridge-#{suffix}",
          device_uid: host_uid
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, guest} =
      VirtualizationGuest
      |> Ash.Changeset.for_create(
        :create,
        %{
          provider: "testhv",
          provider_ref: "testhv:guest:pve-host-bridge-#{suffix}",
          name: "guest-#{suffix}",
          guest_type: "qemu",
          host_id: host.id
        },
        actor: actor
      )
      |> Ash.create()

    now = DateTime.truncate(DateTime.utc_now(), :second)

    # guest_bridge_ip sits only on a guest docker0 that shares the host's host_id.
    # host_bridge_ip sits on the host's own docker0 and also on a guest eth0.
    for ip <- [guest_bridge_ip, host_bridge_ip] do
      Repo.query!(
        """
        INSERT INTO platform.device_alias_states
          (id, device_id, partition, alias_type, alias_value, state, first_seen_at, last_seen_at, sighting_count, metadata, inserted_at, updated_at)
        VALUES ($1, $2, 'default', 'ip', $3, 'detected', $4, $4, 1, '{"source":"replaced_primary_address"}'::jsonb, $4, $4)
        """,
        [Ecto.UUID.bingenerate(), host_uid, ip, now]
      )
    end

    for {if_name, ip, guest_id} <- [
          {"docker0", guest_bridge_ip, guest.id},
          {"eth0", host_bridge_ip, guest.id},
          {"docker0", host_bridge_ip, nil}
        ] do
      Repo.query!(
        """
        INSERT INTO platform.virtualization_network_interfaces
          (id, provider, provider_ref, host_id, guest_id, name, source, address, cidr, ip_addresses, exists, metadata, observed_at, inserted_at, updated_at)
        VALUES ($1, 'testhv', $2, $3, $4, $5, 'agent', $6, $7, $8, true, '{}'::jsonb, $9, $9, $9)
        """,
        [
          Ecto.UUID.bingenerate(),
          "testhv:host-nic:#{suffix}:#{if_name}:#{if(guest_id, do: "guest", else: "host")}",
          Ecto.UUID.dump!(host.id),
          if(guest_id, do: Ecto.UUID.dump!(guest_id)),
          if_name,
          ip,
          "#{ip}/24",
          ["#{ip}/24"],
          now
        ]
      )
    end

    repair_sql = apply(ArchiveDisplacedBridgeIdentityAliases, :repair_sql, ["platform"])

    assert %{num_rows: 1} = Repo.query!(repair_sql)

    assert [
             [^host_bridge_ip, "archived"],
             [^guest_bridge_ip, "detected"]
           ] =
             Repo.query!(
               """
               SELECT alias_value, state
               FROM platform.device_alias_states
               WHERE device_id = $1
               ORDER BY state ASC, alias_value ASC
               """,
               [host_uid]
             ).rows
  end

  # Each guest is matched against every AWX record of its partition. The evidence is compared in
  # memory and only a matching candidate is checked against the database, so the statements a
  # result runs do not grow with the AWX records its guests do not match.
  test "a result's statements do not grow with the AWX records its guests do not match", %{
    actor: actor
  } do
    suffix = System.unique_integer([:positive])

    source_scope = %{
      integration_id: Ecto.UUID.generate(),
      controller_id: Ecto.UUID.generate(),
      partition_id: "default"
    }

    guests =
      for n <- 1..2 do
        %{
          "node" => "pve-awx-scale-#{suffix}",
          "type" => "qemu",
          "vmid" => 100 + n,
          "name" => "vm-awx-scale-#{suffix}-#{n}",
          "status" => "running",
          "interfaces" => [
            %{
              "name" => "eth0",
              "mac_address" => "02:00:5E:#{rem(suffix, 90) + 10}:00:0#{n}",
              "ip_addresses" => ["203.0.113.#{rem(suffix, 100) + n}/24"],
              "source" => "config"
            }
          ]
        }
      end

    payload = %{
      "observed_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "details" => %{
        "schema" => "serviceradar.proxmox_enrichment.v1",
        "targets" => [
          %{
            "cluster" => [%{"type" => "cluster", "name" => "awx-scale-#{suffix}"}],
            "nodes" => [%{"node" => "pve-awx-scale-#{suffix}", "status" => "online"}],
            "guests" => guests
          }
        ]
      }
    }

    ingest = fn ->
      assert :ok =
               ProxmoxEnrichmentIngestor.ingest(payload, %{},
                 actor: actor,
                 source_scope: source_scope
               )
    end

    ingest.()
    without_awx = count_statements(ingest)

    for n <- 1..20 do
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: "sr:" <> Ecto.UUID.generate(),
        type: "Server",
        type_id: 1,
        hostname: "awx-unrelated-#{suffix}-#{n}",
        discovery_sources: ["awx"],
        metadata: %{"integration_type" => "awx", "awx" => %{"host_name" => "unrelated-#{n}"}}
      })
      |> Ash.create!(actor: actor)
    end

    assert count_statements(ingest) - without_awx < 20
  end

  describe "a Proxmox node and the device fingerprinted at its address" do
    test "the node's identity lands on that device, not on a second record", %{actor: actor} do
      suffix = System.unique_integer([:positive])
      node = "pve-fp-#{suffix}"
      ip = "192.0.2.#{rem(suffix, 200) + 20}"
      candidate_uid = create_node_candidate!(actor, node, ip, suffix)
      scope = node_source_scope()

      assert :ok = ingest_node!(actor, scope, "cluster-fp-#{suffix}", node, ip)

      host_ref = node_host_ref(scope, "cluster-fp-#{suffix}", node)

      assert [[^candidate_uid, ^ip]] = live_devices_holding(host_ref)
      assert [[^candidate_uid]] = host_device_uids(host_ref)
    end

    test "a multihomed node binds the fingerprinted device at its explicit API address", %{
      actor: actor
    } do
      suffix = System.unique_integer([:positive])
      node = "pve-multihomed-#{suffix}"
      cluster = "cluster-multihomed-#{suffix}"
      ip = "192.0.2.#{rem(suffix, 200) + 20}"
      management_ip = "198.51.100.#{rem(suffix, 200) + 20}"
      candidate_uid = create_node_candidate!(actor, node, ip, suffix)
      scope = node_source_scope()

      network = [
        %{
          "iface" => "vmbr0",
          "type" => "bridge",
          "address" => management_ip,
          "cidr" => "#{management_ip}/24",
          "gateway" => "198.51.100.1"
        }
      ]

      assert :ok = ingest_node!(actor, scope, cluster, node, ip, network)

      host_ref = node_host_ref(scope, cluster, node)
      assert [[^candidate_uid, ^management_ip]] = live_devices_holding(host_ref)
      assert [[^candidate_uid]] = host_device_uids(host_ref)

      assert [[^candidate_uid]] =
               Repo.query!(
                 """
                 SELECT uid FROM platform.ocsf_devices
                 WHERE deleted_at IS NULL
                   AND (uid = $1 OR hostname = $2)
                 """,
                 [candidate_uid, node]
               ).rows
    end

    test "an address-less record already holding the node's identity merges into that device",
         %{actor: actor} do
      suffix = System.unique_integer([:positive])
      node = "pve-shell-#{suffix}"
      cluster = "cluster-shell-#{suffix}"
      ip = "192.0.2.#{rem(suffix, 200) + 20}"
      candidate_uid = create_node_candidate!(actor, node, ip, suffix)
      scope = node_source_scope()
      host_ref = node_host_ref(scope, cluster, node)
      shell_uid = "sr:" <> Ecto.UUID.generate()

      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: shell_uid,
        type: "Hypervisor",
        type_id: 99,
        hostname: node,
        discovery_sources: ["hypervisor_enrichment"],
        metadata: %{"integration_id" => host_ref, "hypervisor_provider" => "proxmox"}
      })
      |> Ash.create!(actor: actor)

      register_identifier!(actor, shell_uid, :integration_id, host_ref)

      assert :ok = ingest_node!(actor, scope, cluster, node, ip)

      assert [[^candidate_uid, ^ip]] = live_devices_holding(host_ref)
      assert [[^candidate_uid]] = host_device_uids(host_ref)

      assert [["hypervisor_node_candidate_match"]] =
               Repo.query!(
                 """
                 SELECT reason FROM platform.merge_audit
                 WHERE from_device_id = $1 AND to_device_id = $2
                 """,
                 [shell_uid, candidate_uid]
               ).rows
    end

    test "a node of another cluster, named alike, never binds a device the first cluster's node holds",
         %{actor: actor} do
      suffix = System.unique_integer([:positive])
      node = "pve-shared-#{suffix}"
      ip = "198.51.100.#{rem(suffix, 200) + 20}"
      candidate_uid = create_node_candidate!(actor, node, ip, suffix)
      first = node_source_scope()
      second = node_source_scope()

      assert :ok = ingest_node!(actor, first, "cluster-a-#{suffix}", node, ip)
      # The second cluster reports its node, named alike, at the same address.
      assert :ok = ingest_node!(actor, second, "cluster-b-#{suffix}", node, ip)

      first_ref = node_host_ref(first, "cluster-a-#{suffix}", node)
      second_ref = node_host_ref(second, "cluster-b-#{suffix}", node)

      assert [[^candidate_uid, ^ip]] = live_devices_holding(first_ref)
      assert [[other_uid, nil]] = live_devices_holding(second_ref)
      refute other_uid == candidate_uid

      assert [] ==
               Repo.query!(
                 """
                 SELECT 1 FROM platform.merge_audit
                 WHERE $1 IN (from_device_id, to_device_id)
                 """,
                 [candidate_uid]
               ).rows
    end

    test "existing guest without observed hypervisor IPs does not echo its stored link-local IP as hypervisor_enrichment",
         %{actor: actor} do
      suffix = System.unique_integer([:positive])
      scope = node_source_scope()
      cluster = "cluster-guest-ip-#{suffix}"
      node = "hv-node-#{suffix}"
      host_ip = "198.51.100.#{rem(suffix, 200) + 10}"
      guest_uid = "sr:" <> Ecto.UUID.generate()
      hex = suffix |> rem(65_535) |> Integer.to_string(16) |> String.pad_leading(4, "0")
      link_local = "fe80::200:5eff:fe00:#{String.downcase(hex)}"
      mac = "02005E00" <> String.upcase(hex)

      mac_colon =
        mac |> String.graphemes() |> Enum.chunk_every(2) |> Enum.map_join(":", &Enum.join/1)

      previous_seen_at = ~U[2026-01-15 12:00:00.000000Z]

      {:ok, host_identity} =
        IntegrationIdentity.proxmox_v3_fields(
          scope.integration_id,
          scope.controller_id,
          cluster,
          "node",
          node
        )

      {:ok, guest_identity} =
        IntegrationIdentity.proxmox_v3_fields(
          scope.integration_id,
          scope.controller_id,
          cluster,
          "qemu",
          "#{100 + rem(suffix, 800)}"
        )

      {:ok, nic_ref} =
        IntegrationIdentity.proxmox_v3_child_ref(
          host_identity.provider_instance_ref,
          "guest-nic",
          [guest_identity.provider_ref, mac]
        )

      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: guest_uid,
        ip: link_local,
        mac: mac,
        hostname: "guest-no-agent-#{suffix}",
        type: "Virtual",
        type_id: 6,
        discovery_sources: ["netprobe-census"]
      })
      |> Ash.create!(actor: actor)

      %{num_rows: 1} =
        Repo.query!(
          "UPDATE platform.ocsf_devices SET ip_source = $2, ip_seen_at = $3 WHERE uid = $1",
          [guest_uid, "netprobe-census", DateTime.to_naive(previous_seen_at)]
        )

      register_identifier!(actor, guest_uid, :mac, mac)
      register_identifier!(actor, guest_uid, :integration_id, guest_identity.provider_ref)

      payload = %{
        "details" => %{
          "schema" => "serviceradar.hypervisor_enrichment.v1",
          "provider" => "proxmox",
          "hosts" => [
            Map.merge(host_identity, %{
              "name" => node,
              "status" => "online",
              "metadata" => %{"partition" => "default", "ip" => host_ip}
            })
          ],
          "guests" => [
            Map.merge(guest_identity, %{
              "host_provider_ref" => host_identity.provider_ref,
              "name" => "guest-no-agent-#{suffix}",
              "guest_type" => "vm",
              "status" => "running",
              "vmid" => 100 + rem(suffix, 800),
              "metadata" => %{"partition" => "default"}
            })
          ],
          "network_interfaces" => [
            %{
              "provider_ref" => nic_ref,
              "host_provider_ref" => host_identity.provider_ref,
              "guest_provider_ref" => guest_identity.provider_ref,
              "name" => "net0",
              "mac_address" => mac_colon,
              "ip_addresses" => [],
              "source" => "config",
              "metadata" => %{"partition" => "default", "config_key" => "net0"}
            }
          ]
        }
      }

      assert :ok =
               HypervisorEnrichmentIngestor.ingest(payload, %{},
                 actor: actor,
                 source_scope: scope
               )

      reloaded = Ash.get!(Device, guest_uid, actor: actor)
      assert reloaded.ip == link_local
      assert reloaded.ip_source == "netprobe-census"
      assert reloaded.ip_seen_at == previous_seen_at
    end
  end

  defp node_source_scope do
    %{
      integration_id: Ecto.UUID.generate(),
      controller_id: Ecto.UUID.generate(),
      partition_id: "default"
    }
  end

  defp node_host_ref(scope, cluster, node) do
    {:ok, identity} =
      IntegrationIdentity.proxmox_v3_fields(
        scope.integration_id,
        scope.controller_id,
        cluster,
        "node",
        node
      )

    identity.provider_ref
  end

  # A record of the node the mapper found: a PVE web UI titled after the node answered at its
  # address. Its hostname is the address's DNS name, which never agrees with the node name.
  defp create_node_candidate!(actor, node, ip, suffix) do
    uid = "sr:" <> Ecto.UUID.generate()
    octet = suffix |> rem(256) |> Integer.to_string(16) |> String.pad_leading(2, "0")

    Device
    |> Ash.Changeset.for_create(:create, %{
      uid: uid,
      ip: ip,
      type: "Hypervisor",
      type_id: 99,
      hostname: "#{node}.example.com",
      discovery_sources: ["mapper", "sweep"],
      metadata: %{
        "proxmox_candidate" => "true",
        "proxmox_candidate_evidence" => "pve_web_fingerprint",
        "proxmox_candidate_title" => node
      }
    })
    |> Ash.create!(actor: actor)

    register_identifier!(actor, uid, :mac, "00005E0053" <> String.upcase(octet))
    uid
  end

  defp register_identifier!(actor, uid, type, value) do
    DeviceIdentifier
    |> Ash.Changeset.for_create(:register, %{
      device_id: uid,
      identifier_type: type,
      identifier_value: value,
      partition: "default",
      source: "test"
    })
    |> Ash.create!(actor: actor)
  end

  defp ingest_node!(actor, scope, cluster, node, ip, network \\ []) do
    payload = %{
      "observed_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "details" => %{
        "schema" => "serviceradar.proxmox_enrichment.v1",
        "targets" => [
          %{
            "cluster" => [%{"type" => "cluster", "name" => cluster}],
            "nodes" => [
              %{"node" => node, "status" => "online", "ip" => ip, "network" => network}
            ],
            "guests" => []
          }
        ]
      }
    }

    ProxmoxEnrichmentIngestor.ingest(payload, %{}, actor: actor, source_scope: scope)
  end

  defp live_devices_holding(integration_id) do
    Repo.query!(
      """
      SELECT d.uid, d.ip
      FROM platform.device_identifiers di
      JOIN platform.ocsf_devices d ON d.uid = di.device_id AND d.deleted_at IS NULL
      WHERE di.identifier_type = 'integration_id' AND di.identifier_value = $1
      """,
      [integration_id]
    ).rows
  end

  defp host_device_uids(host_ref) do
    Repo.query!(
      "SELECT device_uid FROM platform.virtualization_hosts WHERE provider_ref = $1",
      [host_ref]
    ).rows
  end

  @doc false
  def count_statement(_event, _measurements, _metadata, {test_pid, counter}) do
    if self() == test_pid or test_pid in Process.get(:"$callers", []) do
      :counters.add(counter, 1, 1)
    end
  end

  defp count_statements(fun) do
    counter = :counters.new(1, [])
    id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        id,
        [:service_radar, :repo, :query],
        &__MODULE__.count_statement/4,
        {self(), counter}
      )

    try do
      fun.()
    after
      :telemetry.detach(id)
    end

    :counters.get(counter, 1)
  end
end
