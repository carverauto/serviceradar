defmodule ServiceRadar.EventWriter.Processors.EdgeRecordPluginResultsDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Edge.OutputGrants
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.Observability.PluginResultRepairAssignmentSupport
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport.EdgeRecord.Batches
  alias ServiceRadar.TestSupport.EdgeRecord.Common
  alias ServiceRadar.TestSupport.EdgeRecord.Ledger

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  describe "ingest/4 of plugin result batch records" do
    test "a fresh batch ingests under its assignment identity and a replay adds no row" do
      suffix = System.unique_integer([:positive])
      name = "synthetic-edge-check-#{suffix}"
      {agent_id, partition} = Batches.plugin_result_agent!()

      status = %{agent_id: agent_id, service_name: name, partition: "default"}
      package = PluginResultRepairAssignmentSupport.create_repair_package!(name)

      assignment =
        PluginResultRepairAssignmentSupport.create_repair_assignment_for_package!(status, package)

      frame =
        Batches.build_plugin_result_frame([Batches.plugin_result_item(name)],
          agent_id: agent_id,
          partition: partition,
          assignment_id: to_string(assignment.id),
          plugin_id: package.plugin_id
        )

      assert {:ok, :inserted} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      assert Ledger.ledger_count(frame.record) == 1
      assert [^name] = Batches.plugin_service_names(frame.agent_id)
      assert Batches.plugin_service_row_count(frame.agent_id) == 1

      assert {:ok, :replay} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      assert Ledger.ledger_count(frame.record) == 1
      assert [^name] = Batches.plugin_service_names(frame.agent_id)
      assert Batches.plugin_service_row_count(frame.agent_id) == 1
    end

    test "a coexisting assignment ingests under its disambiguated service identity" do
      suffix = System.unique_integer([:positive])
      name = "synthetic-shared-check-#{suffix}"
      {agent_id, partition} = Batches.plugin_result_agent!()

      status = %{agent_id: agent_id, service_name: name, partition: "default"}
      package = PluginResultRepairAssignmentSupport.create_repair_package!(name)
      secondary_package = package

      primary =
        PluginResultRepairAssignmentSupport.create_repair_assignment_for_package!(
          status,
          package,
          source: :policy,
          source_key: "coexist-primary-#{suffix}",
          policy_id: "network-credential-rule:rule-primary-#{suffix}:inventory"
        )

      # The sandbox runs both creates in one transaction, so their
      # inserted_at stamps are identical; the primary was enabled first.
      Repo.query!(
        "UPDATE platform.plugin_assignments SET inserted_at = inserted_at - interval '1 hour' WHERE id = $1",
        [Ecto.UUID.dump!(to_string(primary.id))]
      )

      # Two enabled assignments of one package coexist only under different
      # credential-rule owners.
      secondary =
        PluginResultRepairAssignmentSupport.create_repair_assignment_for_package!(
          status,
          secondary_package,
          source: :policy,
          source_key: "coexist-secondary-#{suffix}",
          policy_id: "network-credential-rule:rule-secondary-#{suffix}:inventory"
        )

      frame =
        Batches.build_plugin_result_frame([Batches.plugin_result_item(name)],
          agent_id: agent_id,
          partition: partition,
          assignment_id: to_string(secondary.id),
          plugin_id: secondary_package.plugin_id
        )

      assert {:ok, "#{name}##{secondary.id}"} ==
               ServiceRadar.Observability.ServiceStateRegistry.PluginServiceIdentity.service_name_for_assignment(
                 agent_id,
                 to_string(secondary.id)
               )

      assert {:ok, :inserted} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      expected = "#{name}##{secondary.id}"
      assert [^expected] = Batches.plugin_service_names(frame.agent_id)
    end

    test "a record whose grant was revoked is refused and ingests nothing" do
      frame =
        Batches.build_plugin_result_frame([Batches.plugin_result_item("synthetic-revoked-check")])

      assert {:ok, 1} = OutputGrants.revoke_agent(frame.agent_id, :identity_superseded)

      assert {:error, :output_grant_not_current} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      assert Ledger.ledger_count(frame.record) == 0
      assert [] = Batches.plugin_service_names(frame.agent_id)
    end

    # The Proxmox source-scope resolver gates on the delivering agent's
    # authenticated capabilities, which the edge path takes from the agent's
    # stored record. With them the resolver moves on to the assignment lookup;
    # an absent assignment (:plugin_assignment_not_found) is refused for
    # first-delivery dead-lettering. Without capabilities the resolver refuses
    # at the capability gate (:missing_proxmox_identity_delivery_capabilities).
    test "a Proxmox result is gated on the authenticated agent's stored capabilities" do
      proxmox_capabilities = [
        "plugin-host-authority:v1",
        "proxmox-semantic-connector:v1",
        "proxmox-identity:v3"
      ]

      test_pid = self()

      handler_outcome = fn _event, measurements, metadata, _config ->
        send(test_pid, {:handler_outcome, measurements, metadata})
      end

      {agent_id, partition} =
        Batches.plugin_result_agent!(proxmox_capabilities ++ ["synthetic-other:v1"])

      frame =
        Batches.build_plugin_result_frame([Batches.proxmox_result_item()],
          agent_id: agent_id,
          partition: partition
        )

      Common.with_telemetry(
        [[:serviceradar, :plugin_result, :handler, :outcome]],
        handler_outcome,
        fn ->
          assert {:error, {:plugin_assignment_not_found, _meta}} =
                   EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                     request: Common.stored_ack()
                   )
        end
      )

      assert_receive {:handler_outcome, %{count: 1},
                      %{
                        outcome: :refused,
                        handler: "proxmox_enrichment_ingestor",
                        reason: :plugin_assignment_not_found,
                        agent_id: ^agent_id
                      }}

      assert Ledger.ledger_count(frame.record) == 0

      {agent_id, partition} = Batches.plugin_result_agent!(["plugin-host-authority:v1"])

      frame =
        Batches.build_plugin_result_frame([Batches.proxmox_result_item()],
          agent_id: agent_id,
          partition: partition
        )

      Common.with_telemetry(
        [[:serviceradar, :plugin_result, :handler, :outcome]],
        handler_outcome,
        fn ->
          assert {:error, {:missing_proxmox_identity_delivery_capabilities, _meta}} =
                   EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                     request: Common.stored_ack()
                   )
        end
      )

      assert_receive {:handler_outcome, %{count: 1},
                      %{
                        outcome: :refused,
                        handler: "proxmox_enrichment_ingestor",
                        reason: :missing_proxmox_identity_delivery_capabilities,
                        agent_id: ^agent_id
                      }}

      assert Ledger.ledger_count(frame.record) == 0
    end

    test "a batch without host provenance is refused at decode" do
      frame =
        Batches.build_plugin_result_frame([Batches.plugin_result_item("synthetic-bare-check")],
          provenance: nil
        )

      assert {:error, :plugin_result_batch_no_provenance} =
               EdgeRecord.ingest(frame.record_bytes, frame.headers, Repo,
                 request: Common.stored_ack()
               )

      assert Ledger.ledger_count(frame.record) == 0
    end
  end
end
