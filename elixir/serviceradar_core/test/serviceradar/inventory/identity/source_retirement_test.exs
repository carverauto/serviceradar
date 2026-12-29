defmodule ServiceRadar.Inventory.Identity.SourceRetirementTest do
  @moduledoc """
  Integration coverage for source identifier retirement (change `add-source-id-succession`,
  tasks 3.1-3.4, 6.1, 6.2, 14.1 and 14.4): an exact collection counts the absences it proves
  when it activates, and a retirement pass archives an identifier absent from N consecutive
  exact collections under one query and unreported for T, unless the pass is over the mass
  guard. A retirement that leaves its record retired-only marks the record `source_retired`,
  and the database holds the mark to that definition whichever writer touches the record.
  """

  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ServiceRadar.TestSupport.SourceRetirementFixtures

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Identity.SourceRetirement
  alias ServiceRadar.Inventory.IdentityDecision
  alias ServiceRadar.Inventory.Remediation.SourceIdentityRepair
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration

  @prefix "platform"

  @settings retirement_settings()

  @doc false
  def activate_after_count(_event, _measurements, %{query: query}, {parent, activate}) do
    if self() == parent and not Process.get(:collection_activated, false) and
         String.contains?(query, "SELECT count(DISTINCT di.device_id)") do
      Process.put(:collection_activated, true)
      activate.()
      send(parent, :collection_activated)
    end
  end

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, new_instance()}
  end

  describe "absence counting" do
    test "one absence holds the identifier", ctx do
      a = armis_record(ctx, 1)
      b = armis_record(ctx, 2)

      collect(ctx, 1, [a, b], hours: 0)
      collect(ctx, 2, [a], hours: 1)

      assert %{absent_count: 1} = absence(ctx, b)
      assert absence(ctx, a) == nil
      assert {:ok, %{status: :completed, retired: 0}} = retire(ctx, 100)
      assert held?(ctx, b)
    end

    test "a collection counts an absence once", ctx do
      a = armis_record(ctx, 1)
      b = armis_record(ctx, 2)

      collect(ctx, 1, [a, b])
      second = collect(ctx, 2, [a])

      assert {:ok, %{absent: 0}} = SourceRetirement.record_collection(second)
      assert %{absent_count: 1, collection_ids: [only]} = absence(ctx, b)
      assert only == second.collection_id
    end

    test "a collection that reports the identifier resets its count", ctx do
      a = armis_record(ctx, 1)
      b = armis_record(ctx, 2)

      collect(ctx, 1, [a, b])
      collect(ctx, 2, [a])
      collect(ctx, 3, [a])
      assert %{absent_count: 2} = absence(ctx, b)

      collect(ctx, 4, [a, b])
      assert absence(ctx, b) == nil

      collect(ctx, 5, [a])
      collect(ctx, 6, [a])
      assert %{absent_count: 2} = absence(ctx, b)
      assert {:ok, %{retired: 0}} = retire(ctx, 100)
      assert held?(ctx, b)
    end

    test "a collection that is not exact counts neither absence nor presence", ctx do
      a = armis_record(ctx, 1)
      b = armis_record(ctx, 2)

      collect(ctx, 1, [a, b])
      collect(ctx, 2, [a])
      collect(ctx, 3, [a])
      collect(ctx, 4, [a], exact: false)
      assert %{absent_count: 2} = absence(ctx, b)

      # While the latest collection is not exact, nothing retires.
      assert {:ok, %{status: :no_exact_collection}} = retire(ctx, 100)

      collect(ctx, 5, [a, b], exact: false)
      assert %{absent_count: 2} = absence(ctx, b)

      collect(ctx, 6, [a])
      assert %{absent_count: 3} = absence(ctx, b)
    end

    test "a change of collection query restarts the count", ctx do
      a = armis_record(ctx, 1)
      b = armis_record(ctx, 2)
      first_query = sha("query-1")
      second_query = sha("query-2")

      collect(ctx, 1, [a, b], query_hash: first_query)
      collect(ctx, 2, [a], query_hash: first_query)
      collect(ctx, 3, [a], query_hash: first_query)
      assert %{absent_count: 2, query_hash: ^first_query} = absence(ctx, b)

      collect(ctx, 4, [a], query_hash: second_query)

      assert %{absent_count: 1, query_hash: ^second_query, collection_ids: [restart]} =
               absence(ctx, b)

      assert restart == "#{ctx.inst}-c4"
      assert {:ok, %{retired: 0}} = retire(ctx, 100)
      assert held?(ctx, b)
    end

    test "a source with no exact collections never counts or retires", ctx do
      instance = %{ctx.instance | source: "netbox"}
      reported = netbox_record(ctx, 1)
      unreported = netbox_record(ctx, 2)

      for k <- 1..4, do: collect(ctx, k, [reported], source: "netbox")

      assert absences(ctx, "netbox") == []
      assert retirement_jobs(ctx) == []

      assert {:ok, %{status: :unscoped}} =
               SourceRetirement.run(instance,
                 settings: @settings,
                 now: DateTime.shift(ctx.t0, hour: 100),
                 actor: ctx.actor
               )

      assert {:error, :unscoped_source} =
               SourceIdentityRepair.dry_run("netbox", ctx.inst, settings: @settings)

      assert typed_id_holder(:netbox_device_id, unreported.source_id, "default") ==
               unreported.uid
    end
  end

  describe "retirement" do
    test "absent from N collections within T is not retired", ctx do
      {_a, b} = sustained_absence(ctx)

      assert %{absent_count: 3} = absence(ctx, b)
      assert {:ok, %{status: :completed, candidates: 0, retired: 0}} = retire(ctx, 6)
      assert held?(ctx, b)
      assert %{absent_count: 3} = absence(ctx, b)
    end

    test "sustained absence archives the identifier and records the proof", ctx do
      {a, b} = sustained_absence(ctx)
      revision = revision(b)
      attach_events(ctx)

      assert {:ok, %{status: :completed, retired: 1, devices: 1, failed: 0}} = retire(ctx, 30)

      refute held?(ctx, b)
      assert held?(ctx, a)
      assert absence(ctx, b) == nil
      assert revision(b) > revision

      assert [%{device_id: device_id, partition: partition, archive_reason: "source_absent"}] =
               archived(b)

      assert device_id == b.uid
      assert partition == ctx.id_partition

      {:ok, decisions} = IdentityDecision.for_device(b.uid, actor: ctx.actor)
      assert [decision] = Enum.filter(decisions, &(&1.decision_kind == :source_id_retired))
      assert decision.device_uids == [b.uid]
      assert decision.subject == b.source_id
      assert decision.reason == "source_absent"
      assert decision.evidence["identifier_type"] == "armis_device_id"
      assert decision.evidence["source_instance"] == ctx.inst
      assert decision.evidence["absent_collections"] == 3
      assert decision.evidence["collection_ids"] == Enum.map(2..4, &"#{ctx.inst}-c#{&1}")

      # The record stays live and keeps the retired id as history.
      assert {:ok, %Device{deleted_at: nil}} = Device.get_by_uid(b.uid, true, actor: ctx.actor)

      {uid, source_id} = {b.uid, b.source_id}

      assert_received {:source_retirement, :retired, %{identifiers: 1},
                       %{
                         device_uid: ^uid,
                         identifier_type: :armis_device_id,
                         identifier_values: [^source_id]
                       }}

      refute_received {:source_retirement, :retired, _measurements, _metadata}
    end

    test "the integration id derived from a retired id retires with it", ctx do
      {a, b} = sustained_absence(ctx)

      for record <- [a, b],
          do:
            register(
              ctx,
              record.uid,
              :integration_id,
              integration_id(ctx, record),
              ctx.id_partition
            )

      # An integration id derived from another Armis id is not the retired id's: it stays.
      unrelated = integration_id(ctx, %{source_id: b.source_id <> "9"})
      register(ctx, b.uid, :integration_id, unrelated, ctx.id_partition)

      assert {:ok, %{retired: 1, devices: 1, failed: 0}} = retire(ctx, 30)

      assert typed_id_holder(:integration_id, integration_id(ctx, b), ctx.id_partition) == nil
      assert typed_id_holder(:integration_id, integration_id(ctx, a), ctx.id_partition) == a.uid
      assert typed_id_holder(:integration_id, unrelated, ctx.id_partition) == b.uid

      assert [%{device_id: device_id, archive_reason: "source_absent"}] =
               archived(:integration_id, integration_id(ctx, b))

      assert device_id == b.uid

      {:ok, decisions} = IdentityDecision.for_device(b.uid, actor: ctx.actor)
      assert [decision] = Enum.filter(decisions, &(&1.decision_kind == :source_id_retired))

      assert [%{"identifier_type" => "integration_id", "identifier_value" => value}] =
               decision.evidence["accompanying_identifiers"]

      assert value == integration_id(ctx, b)
    end

    test "a pass limited to some devices retires only theirs", ctx do
      a = armis_record(ctx, 1)
      b = armis_record(ctx, 2)
      c = armis_record(ctx, 3)
      d = armis_record(ctx, 4)

      collect(ctx, 1, [a, b, c, d], hours: 0)
      for k <- 2..4, do: collect(ctx, k, [a, d], hours: k)

      assert {:ok, %{retired: 1}} =
               SourceRetirement.run(ctx.instance,
                 settings: @settings,
                 now: DateTime.shift(ctx.t0, hour: 100),
                 actor: ctx.actor,
                 uids: [a.uid, b.uid, d.uid]
               )

      refute held?(ctx, b)
      assert held?(ctx, c)
    end

    test "an id a collection reports after the pass read its candidates is kept", ctx do
      {a, b} = sustained_absence(ctx)

      # Not exact, so it leaves b's absence count alone and writes only b's observation time,
      # after the time the pass's candidates read for b.
      after_candidates(ctx, fn -> collect(ctx, 5, [a, b], hours: 8, exact: false) end)

      result = retire(ctx, 30)
      assert_received :collection_activated
      assert {:ok, %{status: :completed, candidates: 1, retired: 0, skipped: 1}} = result
      assert held?(ctx, b)
      assert archived(b) == []
      assert %{absent_count: 3} = absence(ctx, b)
    end

    test "the dry run classifies what a pass would retire and writes nothing", ctx do
      {a, b} = sustained_absence(ctx)

      assert {:ok, report} =
               SourceIdentityRepair.dry_run("armis", ctx.inst,
                 settings: @settings,
                 now: DateTime.shift(ctx.t0, hour: 30)
               )

      assert report.mode == "dry_run"
      assert report.identifier_type == "armis_device_id"
      assert report.collection_id == "#{ctx.inst}-c4"
      assert report.retirable_count == 1
      assert [row] = report.classifications
      assert row.device_uid == b.uid
      assert row.classification == "no_current_ids"
      assert row.retirable_ids == [b.source_id]
      assert row.proposed_action == "retire_stale_ids"
      refute row.device_uid == a.uid
      assert held?(ctx, b)
    end
  end

  defp netbox_record(ctx, i) do
    device = create_device(ctx, i)
    source_id = "nb-#{ctx.n}-#{i}"
    register(ctx, device.uid, :netbox_device_id, source_id, "default")
    %{uid: device.uid, source_id: source_id}
  end

  defp absences(ctx, source) do
    Repo.all(
      from(a in "source_identifier_absences",
        where: a.source == ^source and a.source_instance == ^ctx.inst,
        select: a.source_object_id
      ),
      prefix: @prefix
    )
  end

  # The integration id an Armis update carries for its device id.
  defp integration_id(ctx, record), do: "armis:#{ctx.inst}:device:#{record.source_id}"

  defp revision(record) do
    Repo.one(from(d in "ocsf_devices", where: d.uid == ^record.uid, select: d.identity_revision),
      prefix: @prefix
    )
  end

  # Runs `activate` once, when this process next counts the live holders of the scope: a pass
  # counts them for the mass guard after reading its candidates and before retiring any.
  defp after_candidates(ctx, activate) do
    handler_id = "source-retirement-after-candidates-#{ctx.n}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:service_radar, :repo, :query],
        &__MODULE__.activate_after_count/4,
        {self(), activate}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end
end
