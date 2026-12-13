defmodule ServiceRadarCoreElx.CameraRecording.ArchiveRetentionJobTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ServiceRadarCoreElx.CameraRecording.ArchiveObjects
  alias ServiceRadarCoreElx.CameraRecording.ArchiveRetentionJob
  alias ServiceRadarCoreElx.Test.StorageHTTPFixture, as: Fixture

  @moduletag :tmp_dir

  @now ~U[2026-12-22 06:00:00.000000Z]
  @binding_id "00000000-0000-4000-8000-000000000031"
  @secret_id "00000000-0000-4000-8000-000000000041"
  @bucket "example-archive"
  @names ~w(init.mp4 media.m4s descriptor.json)

  defmodule Catalog do
    @moduledoc false
    # Stands in for the database. The query and the state changes themselves are
    # tested against PostgreSQL in serviceradar_core.

    def resumable_entries(_now, limit), do: {:ok, Enum.take(get(:resumable), limit)}
    def due_entries(_settings, _entitlement, _now, limit), do: {:ok, Enum.take(get(:due), limit)}

    def begin(entry, attrs, now) do
      case get(:begin) do
        :ok ->
          log({:begin, entry.id, attrs}, now)
          {:ok, %{entry: %{entry | archive_state: :deleting}, disposition: Map.put(attrs, :entry_id, entry.id)}}

        {:error, _} = error ->
          error
      end
    end

    def requested_disposition(entry), do: {:ok, Map.put(get(:requested), :entry_id, entry.id)}
    def complete(entry, _disposition, now), do: record({:complete, entry.id}, now)
    def refused(entry, _disposition, opts), do: record({:refused, entry.id, opts[:intact?]}, opts[:now])
    def missing(entry, disposition, class, now), do: record({:missing, entry.id, disposition, class}, now)
    def failed(entry, class, now), do: record({:failed, entry.id, class}, now)

    def budget(_settings, _entitlement) do
      %{
        limit_bytes: 1_000,
        high_water_percent: 90,
        low_water_percent: 80,
        policy: :reap_oldest,
        settings_revision: "example-revision"
      }
    end

    def overwritable_entries(_settings, _entitlement, _now, selected, limit) do
      send(self(), {:selected_before_overwrite, Enum.map(selected, & &1.id), limit})
      {:ok, Enum.take(get(:overwritable), limit)}
    end

    defp record(event, now) do
      log(event, now)
      {:ok, event}
    end

    defp log(event, now) do
      Agent.update(__MODULE__, &%{&1 | events: [event | &1.events], times: [{elem(event, 0), now} | &1.times]})
    end

    defp get(key), do: Agent.get(__MODULE__, &Map.fetch!(&1, key))
  end

  setup do
    {:ok, _} = Application.ensure_all_started(:ssl)
    algorithm = [{:digest, :sha256}, {:key, {:namedCurve, :secp256r1}}]
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"objects.example.test"]}

    certificates =
      :public_key.pkix_test_data(%{
        server_chain: %{root: algorithm, intermediates: [], peer: algorithm ++ [extensions: [san]]},
        client_chain: %{root: algorithm, intermediates: [], peer: algorithm}
      })

    start_supervised!(%{
      id: Catalog,
      start:
        {Agent, :start_link,
         [
           fn ->
             %{
               due: [],
               overwritable: [],
               resumable: [],
               requested: %{reason: :object_retention},
               begin: :ok,
               events: [],
               times: [],
               objects: %{},
               markers: MapSet.new(),
               mode: nil,
               close_gate: nil
             }
           end,
           [name: Catalog]
         ]}
    })

    port = Fixture.start(certificates.server_config, &provider/1)

    binding = %{
      id: @binding_id,
      endpoint: "https://objects.example.test",
      region: "example-region-1",
      bucket: @bucket,
      namespace: "recordings/v1"
    }

    parent = self()

    opts = [
      catalog: Catalog,
      capacity: Catalog,
      publish_event: fn event ->
        send(parent, {:published, event})
        {:ok, event}
      end,
      now: @now,
      entitlement: nil,
      recovery_gate: nil,
      settings: %{retention_credential_secret_id: @secret_id, updated_at: ~U[2026-12-01 00:00:00Z]},
      http: %{proxy: Fixture.proxy(port), cacerts: Keyword.fetch!(certificates.client_config, :cacerts)},
      binding_loader: fn @binding_id -> {:ok, binding} end,
      credential_resolver: fn ^binding, role, @secret_id ->
        send(parent, {:credential_role, role})
        {:ok, %{"access_key_id" => "EXAMPLEDELETEKEY01", "secret_access_key" => "invented-delete-secret"}}
      end,
      receipt_loader: fn ids -> Enum.map(ids, &receipt/1) end
    ]

    %{opts: opts}
  end

  test "deletes every object of an expired copy, and only those, before recording it deleted", ctx do
    expired = seed(1)
    kept = seed(2)
    put(due: [{expired, 30}])

    assert {:ok, %{status: :ok, deleted: 1, failed: 0}} = ArchiveRetentionJob.run_pass(ctx.opts)

    assert_received {:credential_role, :retention}
    assert Enum.sort(Map.keys(objects())) == Enum.sort(paths(kept))

    events = events()

    assert {:begin, expired.id, effective(30)} ==
             hd(for {:begin, id, attrs} <- events, do: {:begin, id, attrs.effective_settings})

    assert List.last(events) == {:complete, expired.id}
    refute_received {:published, _}

    # The decision is committed before the first DELETE, and every object is
    # looked up again after its own DELETE.
    assert Enum.find_index(events, &match?({:begin, _, _}, &1)) <
             Enum.find_index(events, &match?({:http, "DELETE", _, _}, &1))

    for path <- paths(expired) do
      assert [{"HEAD", _}, {"DELETE", _}, {"HEAD", _}] = for({:http, m, ^path, s} <- events, do: {m, s})
    end
  end

  test "overwrites the oldest footage for space after the expired copies, and says so", ctx do
    [expired, oldest, kept] = [seed(1), seed(2), seed(3)]
    put(due: [{expired, 30}], overwritable: [oldest])

    assert {:ok, %{status: :ok, deleted: 2, overwritten: 1, overwritten_bytes: 192}} =
             ArchiveRetentionJob.run_pass(ctx.opts)

    assert Enum.sort(Map.keys(objects())) == Enum.sort(paths(kept))
    expired_id = expired.id
    assert_received {:selected_before_overwrite, [^expired_id], 499}

    assert %{reason: :object_retention} = begun(expired)
    assert %{reason: :object_capacity, settings_revision: "example-revision"} = begun(oldest)

    assert_received {:published, %{status_code: "camera_archive_overwritten", metadata: metadata}}
    assert %{"deleted_copies" => 1, "deleted_bytes" => 192} = metadata
  end

  test "reports each overwritten copy under the limit that authorized it", ctx do
    [resumed, oldest] = [%{seed(1) | archive_state: :deleting}, seed(2)]

    requested = %{
      reason: :object_capacity,
      settings_revision: "earlier-revision",
      effective_settings: %{"limit_bytes" => 500, "capacity_policy" => "reap_oldest"}
    }

    put(resumable: [resumed], requested: requested, overwritable: [oldest])

    assert {:ok, %{status: :ok, overwritten: 2}} = ArchiveRetentionJob.run_pass(ctx.opts)
    assert_received {:published, %{metadata: %{"deleted_copies" => 2, "decisions" => decisions}}}

    assert [{"earlier-revision", 500, 1, 192}, {"example-revision", 1_000, 1, 192}] ==
             decisions
             |> Enum.map(&{&1["settings_revision"], &1["limit_bytes"], &1["deleted_copies"], &1["deleted_bytes"]})
             |> Enum.sort()
  end

  test "finishes and reports an interrupted overwrite after the limit was removed", ctx do
    defmodule NoLimit do
      @moduledoc false
      def budget(_settings, _entitlement), do: nil
      def overwritable_entries(_settings, _entitlement, _now, _selected, _limit), do: {:ok, []}
    end

    requested = %{
      reason: :object_capacity,
      settings_revision: "earlier-revision",
      effective_settings: %{"limit_bytes" => 500, "capacity_policy" => "reap_oldest"}
    }

    put(resumable: [%{seed(1) | archive_state: :deleting}], requested: requested)

    assert {:ok, %{status: :ok, overwritten: 1}} =
             ArchiveRetentionJob.run_pass(Keyword.put(ctx.opts, :capacity, NoLimit))

    assert objects() == %{}

    assert_received {:published, %{metadata: %{"decisions" => [decision]}}}
    assert %{"settings_revision" => "earlier-revision", "limit_bytes" => 500} = decision
    assert decision["capacity_policy"] == "reap_oldest"
  end

  test "logs an overwrite event that could not be published and keeps the pass", ctx do
    put(overwritable: [seed(1)])
    opts = Keyword.put(ctx.opts, :publish_event, fn _event -> {:error, :example_outage} end)

    assert capture_log([level: :error], fn ->
             assert {:ok, %{status: :ok, overwritten: 1}} = ArchiveRetentionJob.run_pass(opts)
           end) =~ "example_outage"
  end

  test "deletes nothing without a delete credential", ctx do
    put(due: [{seed(1), 30}])
    before = objects()
    opts = Keyword.put(ctx.opts, :settings, %{retention_credential_secret_id: nil})

    assert {:ok, %{status: :skipped, reason: :no_delete_credential}} = ArchiveRetentionJob.run_pass(opts)
    assert objects() == before
    assert events() == []
  end

  test "deletes nothing while database recovery is open", ctx do
    put(due: [{seed(1), 30}])
    before = objects()
    gate = %{generation: "00000000-0000-4000-8000-000000000021", path: Path.join(ctx.tmp_dir, "absent-state.json")}

    assert {:ok, %{status: :skipped}} = ArchiveRetentionJob.run_pass(Keyword.put(ctx.opts, :recovery_gate, gate))
    assert objects() == before
  end

  test "stops deleting as soon as the recovery gate closes during a pass", ctx do
    generation = "00000000-0000-4000-8000-000000000021"
    gate = %{generation: generation, path: Path.join(ctx.tmp_dir, "state.json")}
    opts = Keyword.put(ctx.opts, :recovery_gate, gate)

    # Closing on the first HEAD prevents the decision; closing on the first
    # DELETE leaves the committed entry for a later pass.
    for {closes_on, begun, remaining} <- [{"HEAD", 0, 3}, {"DELETE", 1, 2}] do
      File.write!(gate.path, ~s({"generation":"#{generation}","state":"ready"}))
      put(objects: %{}, events: [], close_gate: {closes_on, gate.path})
      put(due: [{seed(1), 30}])

      assert {:ok, %{deleted: 0, skipped: 1, failed: 0}} = ArchiveRetentionJob.run_pass(opts)
      assert map_size(objects()) == remaining
      assert Enum.count(events(), &match?({:begin, _, _}, &1)) == begun
      refute Enum.any?(events(), &(elem(&1, 0) in [:complete, :failed, :missing]))
    end
  end

  test "a request still open at the end of the pass is cut off and its entry left for the next one", ctx do
    entry = seed(1)
    put(due: [{entry, 30}], mode: {:hold_delete, self()})
    deadline = System.monotonic_time(:millisecond) + 2_000
    opts = Keyword.put(ctx.opts, :deadline, deadline)

    assert {:ok, %{status: :ok, deleted: 0, skipped: 1, failed: 0}} = ArchiveRetentionJob.run_pass(opts)
    # The fixture itself lets go of the connection only after 10 seconds.
    assert System.monotonic_time(:millisecond) < deadline + 4_000
    assert_received {:held_response, _}
    assert Enum.any?(events(), &match?({:begin, _, _}, &1))
    refute Enum.any?(events(), &(elem(&1, 0) in [:complete, :failed, :missing]))
  end

  test "leaves the copy alone when an object is gone or no longer matches its receipt", ctx do
    changes = [
      {&Map.put(&1, :etag, "\"other\""), "object_changed"},
      {&Map.put(&1, :length, 999), "object_changed"},
      {fn _object -> nil end, "object_absent"}
    ]

    for {change, class} <- changes do
      entry = seed(1)
      put(due: [{entry, 30}], events: [])
      update_object(entry, "descriptor.json", change)
      before = objects()

      assert {:ok, %{status: :ok, missing: 1, deleted: 0}} = ArchiveRetentionJob.run_pass(ctx.opts)
      assert objects() == before
      assert {:missing, entry.id, nil, class} in events()
      refute Enum.any?(events(), &match?({:begin, _, _}, &1))
    end
  end

  test "a batch of only missing copies does not hold back the rest", ctx do
    missing = for n <- 1..20, do: seed(n)
    for entry <- missing, do: update_object(entry, "init.mp4", fn _object -> nil end)
    put(due: for(entry <- missing ++ [seed(21)], do: {entry, 30}))

    assert {:ok, %{status: :ok, missing: 20, deleted: 1}} = ArchiveRetentionJob.run_pass(ctx.opts)
  end

  test "a batch that deleted nothing and had a failure ends the pass", ctx do
    missing = seed(1)
    locked = seed(2)
    update_object(missing, "init.mp4", fn _object -> nil end)
    update_object(locked, "init.mp4", &Map.put(&1, :locked, true))
    put(due: [{missing, 30}, {locked, 30}])

    capture_log(fn ->
      assert {:ok, %{status: :stalled, reason: :blocked_by_provider, missing: 1, refused: 1}} =
               ArchiveRetentionJob.run_pass(ctx.opts)
    end)
  end

  test "a decision the catalog cannot commit is a failure, not a skip", ctx do
    put(due: [{seed(1), 30}], begin: {:error, :database_unavailable})
    before = objects()

    capture_log(fn ->
      assert {:ok, %{status: :stalled, failed: 1, skipped: 0}} = ArchiveRetentionJob.run_pass(ctx.opts)
    end)

    assert objects() == before
  end

  test "deletes nothing when the entry is no longer due under its row lock", ctx do
    put(due: [{seed(1), 30}], begin: {:error, {:blocked_by_hold, %{pinned_copy: :archive}}})
    before = objects()

    assert {:ok, %{status: :ok, skipped: 1, deleted: 0}} = ArchiveRetentionJob.run_pass(ctx.opts)
    assert objects() == before
  end

  test "deletes the exact version on a versioned bucket", ctx do
    entry = seed(1, version: "example-version-7")
    put(due: [{entry, 30}])

    assert {:ok, %{deleted: 1}} = ArchiveRetentionJob.run_pass(ctx.opts)
    assert objects() == %{}
    assert MapSet.size(Agent.get(Catalog, & &1.markers)) == 0

    for path <- paths(entry) do
      assert [{"HEAD", nil}, {"DELETE", "example-version-7"}, {"HEAD", "example-version-7"}] ==
               for({:http, method, ^path, version} <- events(), do: {method, version})
    end
  end

  test "a delete marker is not deletion", ctx do
    entry = seed(1, version: "example-version-7")
    # This provider versions the bucket but does not report versions on HEAD.
    put(due: [{entry, 30}], mode: :unreported_versions)
    before = objects()

    assert capture_log(fn ->
             assert {:ok, %{status: :stalled, deleted: 0, failed: 1}} = ArchiveRetentionJob.run_pass(ctx.opts)
           end) =~ "object_hidden_by_delete_marker"

    assert objects() == before
    assert {:failed, entry.id, "object_hidden_by_delete_marker"} in events()
    refute {:complete, entry.id} in events()
  end

  test "a refused delete keeps the copy verified only while it is whole", ctx do
    [locked, partly_locked] = [seed(1), seed(2)]
    update_object(locked, "init.mp4", &Map.put(&1, :locked, true))
    update_object(partly_locked, "media.m4s", &Map.put(&1, :locked, true))
    put(due: [{locked, 30}, {partly_locked, 30}])

    capture_log(fn -> assert {:ok, %{refused: 2, deleted: 0}} = ArchiveRetentionJob.run_pass(ctx.opts) end)

    assert {:refused, locked.id, true} in events()
    assert {:refused, partly_locked.id, false} in events()
    assert Enum.count(paths(locked), &Map.has_key?(objects(), &1)) == 3
  end

  test "finishes a copy that an interrupted pass had partly deleted", ctx do
    entry = %{seed(1) | archive_state: :deleting}
    Agent.update(Catalog, &%{&1 | objects: Map.delete(&1.objects, path(entry, "init.mp4"))})
    put(resumable: [entry])

    assert {:ok, %{status: :ok, deleted: 1}} = ArchiveRetentionJob.run_pass(ctx.opts)
    assert objects() == %{}
    assert List.last(events()) == {:complete, entry.id}
  end

  test "does not record a copy deleted while its absence cannot be confirmed", ctx do
    entry = seed(1)
    put(due: [{entry, 30}], mode: :absence_denied)

    capture_log(fn -> assert {:ok, %{status: :stalled, deleted: 0}} = ArchiveRetentionJob.run_pass(ctx.opts) end)

    assert {:failed, entry.id, "provider_denied"} in events()
    refute {:complete, entry.id} in events()
  end

  test "records each outcome at the time it happened, not at the start of the pass", ctx do
    [expired, locked, missing] = for n <- 1..3, do: seed(n)
    update_object(locked, "init.mp4", &Map.put(&1, :locked, true))
    update_object(missing, "init.mp4", fn _object -> nil end)
    unreadable = %{seed(4) | archive_state: :deleting, nvr_archive_receipt_id: nil}
    put(due: for(entry <- [expired, locked, missing], do: {entry, 30}), resumable: [unreadable])

    started = DateTime.utc_now()

    assert {:ok, %{deleted: 1, refused: 1, missing: 1, failed: 1}} = ArchiveRetentionJob.run_pass(ctx.opts)

    finished = DateTime.utc_now()
    times = Agent.get(Catalog, & &1.times)
    assert times |> Keyword.keys() |> Enum.uniq() |> Enum.sort() == [:begin, :complete, :failed, :missing, :refused]

    for {_kind, time} <- times do
      assert DateTime.compare(time, started) != :lt
      assert DateTime.compare(time, finished) != :gt
    end
  end

  test "recognizes the quarantine prefix only below the binding namespace" do
    binding = %{namespace: "recordings/_quarantine/site-a"}
    receipt = fn key -> %{objects: [%{"key" => key, "etag" => "\"e\"", "length" => 1}]} end
    key = "recordings/_quarantine/site-a/block/init.mp4"

    assert {:ok, [%{key: ^key}]} = ArchiveObjects.from_receipt(receipt.(key), binding)

    assert {:error, :invalid_archive_receipt} =
             ArchiveObjects.from_receipt(receipt.("recordings/_quarantine/site-a/_quarantine/block/init.mp4"), binding)
  end

  test "refuses receipt keys outside the recording namespace", ctx do
    entry = seed(1)
    put(due: [{entry, 30}])

    for key <- ["other-data/report.csv", "recordings/v10/x", "recordings/v1/_quarantine/x"] do
      loader = fn [id] -> [%{receipt(id) | objects: [%{"key" => key, "etag" => "\"e\"", "length" => 1}]}] end
      put(events: [])

      capture_log(fn ->
        assert {:ok, %{status: :stalled, reason: :invalid_archive_receipt}} =
                 ArchiveRetentionJob.run_pass(Keyword.put(ctx.opts, :receipt_loader, loader))
      end)

      assert events() == []
    end
  end

  test "a provider outage ends the pass after one batch and fails the job", ctx do
    put(due: for(n <- 1..45, do: {seed(n), 30}), mode: :unavailable)

    capture_log(fn ->
      assert {:ok, %{status: :stalled, reason: :provider_unavailable, failed: failed}} =
               ArchiveRetentionJob.run_pass(ctx.opts)

      assert failed < 45
      assert length(events()) == failed
    end)
  end

  # An S3 bucket, as far as HEAD and DELETE go. Versioning follows the S3
  # documentation: DELETE without a version hides the object behind a marker, and
  # HEAD of a hidden object answers 404 with x-amz-delete-marker.
  defp provider(%{method: method, target: target, headers: headers}) do
    uri = URI.parse(target)
    version = URI.decode_query(uri.query || "")["versionId"]

    Agent.get_and_update(Catalog, fn state ->
      state = %{state | events: [{:http, method, uri.path, version} | state.events]}
      with {^method, path} <- state.close_gate, do: File.rm(path)

      if headers["authorization"] =~ "Credential=EXAMPLEDELETEKEY01/",
        do: respond(method, uri.path, version, state),
        else: {{403, %{}, ""}, state}
    end)
  end

  defp respond(_method, _path, _version, %{mode: :unavailable} = state), do: {{503, %{}, ""}, state}

  defp respond("DELETE", _path, _version, %{mode: {:hold_delete, parent}} = state),
    do: {{:hold, parent, {204, %{}, ""}}, state}

  defp respond("HEAD", path, version, state) do
    object = state.objects[path]

    cond do
      is_nil(object) and state.mode == :absence_denied ->
        {{403, %{}, ""}, state}

      is_nil(object) or version not in [nil, object.version] ->
        {{404, %{}, ""}, state}

      is_nil(version) and path in state.markers ->
        {{404, %{"x-amz-delete-marker" => "true"}, ""}, state}

      true ->
        {{200, object_headers(object, state.mode), ""}, state}
    end
  end

  defp respond("DELETE", path, version, state) do
    object = state.objects[path]

    cond do
      object[:locked] -> {{403, %{}, "<Error><Code>AccessDenied</Code></Error>"}, state}
      object[:version] && is_nil(version) -> {{204, %{}, ""}, update_in(state.markers, &MapSet.put(&1, path))}
      version == object[:version] -> {{204, %{}, ""}, update_in(state.objects, &Map.delete(&1, path))}
      true -> {{204, %{}, ""}, state}
    end
  end

  defp object_headers(object, mode) do
    headers = %{"etag" => object.etag, "content-length" => Integer.to_string(object.length)}

    if object.version && mode != :unreported_versions,
      do: Map.put(headers, "x-amz-version-id", object.version),
      else: headers
  end

  defp seed(number, opts \\ []) do
    id = "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(number), 12, "0")

    entry = %{
      id: id,
      archive_state: :verified,
      archive_binding_id: @binding_id,
      nvr_archive_receipt_id: id,
      media_bytes: 64
    }

    objects = Map.new(@names, &{path(entry, &1), %{etag: "\"etag-#{&1}\"", length: 64, version: opts[:version]}})
    Agent.update(Catalog, &%{&1 | objects: Map.merge(&1.objects, objects)})
    entry
  end

  defp receipt(id) do
    objects =
      Enum.map(@names, &%{"name" => &1, "key" => "recordings/v1/#{id}/#{&1}", "etag" => "\"etag-#{&1}\"", "length" => 64})

    %{id: id, archive_binding_id: @binding_id, objects: objects}
  end

  defp begun(%{id: id}), do: hd(for {:begin, ^id, attrs} <- events(), do: attrs)

  defp effective(days), do: %{"archive_retention_days" => days}
  defp path(entry, name), do: "/#{@bucket}/recordings/v1/#{entry.id}/#{name}"
  defp paths(entry), do: Enum.map(@names, &path(entry, &1))
  defp put(changes), do: Agent.update(Catalog, &Map.merge(&1, Map.new(changes)))
  defp objects, do: Agent.get(Catalog, & &1.objects)
  defp events, do: Catalog |> Agent.get(& &1.events) |> Enum.reverse()

  # A function that returns nil removes the object.
  defp update_object(entry, name, fun) do
    Agent.update(Catalog, fn state ->
      case fun.(state.objects[path(entry, name)]) do
        nil -> update_in(state.objects, &Map.delete(&1, path(entry, name)))
        object -> put_in(state.objects[path(entry, name)], object)
      end
    end)
  end
end
