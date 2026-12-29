defmodule ServiceRadar.TestSupport.SourceRetirementFixtures do
  @moduledoc false

  import Ecto.Query, only: [from: 2]
  import ExUnit.Assertions, only: [assert: 1]
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.DeviceSourceObservationIngestor
  alias ServiceRadar.Inventory.Identity.SourceRetirement
  alias ServiceRadar.Inventory.Identity.SourceRetirementWorker
  alias ServiceRadar.Repo

  @prefix "platform"

  # N = 3 collections, T = 24 hours.
  @settings %{
    source_retirement_enabled: true,
    source_retirement_absent_collections: 3,
    source_retirement_min_absence_hours: 24,
    source_retirement_max_fraction: 0.5,
    source_retirement_guard_override: false
  }

  def retirement_settings, do: @settings

  def unguarded_settings, do: %{@settings | source_retirement_max_fraction: 1.0}

  # One Armis source instance per test. t0 lies ten days back, so the collections and passes a
  # test places after it are in the past. `ip_base` keeps the addresses of two instances in one
  # test apart.
  def new_instance(actor \\ SystemActor.system(:source_retirement_test), ip_base \\ 0) do
    n = System.unique_integer([:positive, :monotonic])
    inst = "retirement-test-#{n}"

    %{
      actor: actor,
      n: n,
      inst: inst,
      ip_base: ip_base,
      instance: %{partition: "default", source: "armis", source_instance: inst},
      id_partition: "default:armis:#{inst}",
      t0: DateTime.utc_now() |> DateTime.shift(day: -10) |> DateTime.truncate(:microsecond)
    }
  end

  # Records a and b; b is absent from collections 2-4, observed 2, 4 and 6 hours after t0.
  def sustained_absence(ctx) do
    a = armis_record(ctx, 1)
    b = armis_record(ctx, 2)

    collect(ctx, 1, [a, b], hours: 0)
    for k <- 2..4, do: collect(ctx, k, [a], hours: 2 * (k - 1))

    {a, b}
  end

  def armis_record(ctx, i) do
    device = create_device(ctx, i)
    source_id = "#{ctx.n}0#{i}"
    register(ctx, device.uid, :armis_device_id, source_id, ctx.id_partition)
    %{uid: device.uid, source_id: source_id}
  end

  def create_device(ctx, i) do
    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: "sr:" <> Ecto.UUID.generate(),
        ip: "192.0.2.#{ctx.ip_base + i}",
        hostname: "retirement-#{ctx.n}-#{i}"
      })
      |> Ash.create(actor: ctx.actor)

    device
  end

  # Registers the identifier, then backdates its sightings to t0, so only the collections
  # decide when it was last reported.
  def register(ctx, uid, type, value, partition) do
    register_identifier(ctx, uid, type, value, partition)

    {1, _} =
      Repo.update_all(
        from(di in "device_identifiers",
          where:
            di.identifier_type == ^Atom.to_string(type) and di.identifier_value == ^value and
              di.partition == ^partition
        ),
        [set: [first_seen: DateTime.to_naive(ctx.t0), last_seen: DateTime.to_naive(ctx.t0)]],
        prefix: @prefix
      )
  end

  # One INSERT, as an ingest registration is: the statement the mark-clearing trigger sees.
  def register_identifier(ctx, uid, type, value, partition) do
    {:ok, _identifier} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(:register, %{
        device_id: uid,
        identifier_type: type,
        identifier_value: value,
        partition: partition,
        confidence: :strong,
        source: "test"
      })
      |> Ash.create(actor: ctx.actor)
  end

  # Writes a column no device action accepts, as the writer that owns it does. Returns the
  # record, so writes chain.
  def put_column(record, column, value)
      when column in [:agent_id, :discovery_sources, :identity_observed_at, :ip] do
    %{num_rows: 1} =
      Repo.query!("UPDATE platform.ocsf_devices SET #{column} = $2 WHERE uid = $1", [
        record.uid,
        value
      ])

    record
  end

  # Activates collection k of the instance, observed `hours` (default k) after t0, reporting
  # `present`. Returns the snapshot.
  def collect(ctx, k, present, opts \\ []) do
    source = Keyword.get(opts, :source, "armis")
    collection_id = "#{ctx.inst}-c#{k}"
    content_hash = sha(collection_id)
    query_hash = Keyword.get(opts, :query_hash)
    observed_at = DateTime.shift(ctx.t0, hour: Keyword.get(opts, :hours, k))

    snapshot = %{
      partition: "default",
      source: source,
      source_instance: ctx.inst,
      collection_id: collection_id,
      content_hash: content_hash,
      query_hash: query_hash,
      observed_at: observed_at,
      metadata:
        if(Keyword.get(opts, :exact, true), do: %{"accounting_status" => "exact"}, else: %{})
    }

    observations =
      Enum.map(present, fn record ->
        %{
          device_id: record.uid,
          partition: "default",
          source: source,
          source_instance: ctx.inst,
          source_object_id: record.source_id,
          source_integration_id: "#{source}:source:#{ctx.inst}:#{record.source_id}",
          collection_id: collection_id,
          content_hash: content_hash,
          query_hash: query_hash,
          present: true,
          first_observed_at: observed_at,
          last_observed_at: observed_at,
          absent_since: nil,
          hostname: nil,
          ip: nil,
          mac: nil,
          serial_number: nil,
          vendor_name: nil,
          model: nil,
          device_type: nil,
          site_name: nil,
          management_status: nil,
          metadata: %{}
        }
      end)

    assert :ok = DeviceSourceObservationIngestor.activate_resolved(snapshot, observations)
    snapshot
  end

  def retire(ctx, hours, settings \\ @settings) do
    SourceRetirement.run(ctx.instance,
      settings: settings,
      now: DateTime.shift(ctx.t0, hour: hours),
      actor: ctx.actor
    )
  end

  def absence(ctx, record) do
    Repo.one(
      from(a in "source_identifier_absences",
        where:
          a.partition == "default" and a.source == "armis" and a.source_instance == ^ctx.inst and
            a.source_object_id == ^record.source_id,
        select: %{
          absent_count: a.absent_count,
          query_hash: a.query_hash,
          collection_ids: a.collection_ids
        }
      ),
      prefix: @prefix
    )
  end

  def held?(ctx, record),
    do: typed_id_holder(:armis_device_id, record.source_id, ctx.id_partition) == record.uid

  def typed_id_holder(type, value, partition) do
    Repo.one(
      from(di in "device_identifiers",
        where:
          di.identifier_type == ^Atom.to_string(type) and di.identifier_value == ^value and
            di.partition == ^partition,
        select: di.device_id
      ),
      prefix: @prefix
    )
  end

  def archived(record), do: archived(:armis_device_id, record.source_id)

  def archived(type, value) do
    Repo.all(
      from(a in "device_identifier_archive",
        where: a.identifier_type == ^Atom.to_string(type) and a.identifier_value == ^value,
        select: %{
          device_id: a.device_id,
          partition: a.partition,
          archive_reason: a.archive_reason
        }
      ),
      prefix: @prefix
    )
  end

  def retirement_jobs(ctx) do
    worker = Oban.Worker.to_string(SourceRetirementWorker)

    from(job in Oban.Job, where: job.worker == ^worker)
    |> Repo.all()
    |> Enum.filter(&(&1.args["source_instance"] == ctx.inst))
  end

  @doc false
  def forward_event([_, _, _, kind], measurements, metadata, {parent, source_instance}) do
    if metadata.source_instance == source_instance do
      send(parent, {:source_retirement, kind, measurements, metadata})
    end
  end

  def attach_events(ctx) do
    handler_id = "source-retirement-events-#{ctx.n}"

    :ok =
      :telemetry.attach_many(
        handler_id,
        [
          [:serviceradar, :inventory, :source_retirement, :refused],
          [:serviceradar, :inventory, :source_retirement, :retired]
        ],
        &__MODULE__.forward_event/4,
        {self(), ctx.inst}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  def sha(value), do: :sha256 |> :crypto.hash(value) |> Base.encode16(case: :lower)
end
