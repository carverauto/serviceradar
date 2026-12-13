defmodule ServiceRadarCoreElx.CameraRecording.ArchiveRetentionJobTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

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

    def begin(entry, attrs, _now) do
      case get(:begin) do
        :ok ->
          log({:begin, entry.id, attrs})
          {:ok, %{entry: %{entry | archive_state: :deleting}, disposition: %{entry_id: entry.id}}}

        {:error, _} = error ->
          error
      end
    end

    def requested_disposition(entry), do: {:ok, %{entry_id: entry.id}}
    def complete(entry, _disposition, _now), do: record({:complete, entry.id})
    def refused(entry, _disposition, opts), do: record({:refused, entry.id, opts[:intact?]})
    def changed(entry, disposition, _now), do: record({:changed, entry.id, disposition})
    def failed(entry, class, _now), do: record({:failed, entry.id, class})

    defp record(event) do
      log(event)
      {:ok, event}
    end

    defp log(event), do: Agent.update(__MODULE__, &%{&1 | events: [event | &1.events]})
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
           fn -> %{due: [], resumable: [], begin: :ok, events: [], objects: %{}, markers: MapSet.new(), mode: nil} end,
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

    # The decision is committed before the first DELETE, and every object is
    # looked up again after its own DELETE.
    assert Enum.find_index(events, &match?({:begin, _, _}, &1)) <
             Enum.find_index(events, &match?({:http, "DELETE", _, _}, &1))

    for path <- paths(expired) do
      assert [{"HEAD", _}, {"DELETE", _}, {"HEAD", _}] = for({:http, m, ^path, s} <- events, do: {m, s})
    end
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

  test "leaves the copy alone when one object no longer matches its receipt", ctx do
    for change <- [%{etag: "\"other\""}, %{length: 999}] do
      entry = seed(1)
      put(due: [{entry, 30}], events: [])
      update_object(entry, "descriptor.json", &Map.merge(&1, change))
      before = objects()

      assert {:ok, %{status: :ok, changed: 1, deleted: 0}} = ArchiveRetentionJob.run_pass(ctx.opts)
      assert objects() == before
      assert {:changed, entry.id, nil} in events()
      refute Enum.any?(events(), &match?({:begin, _, _}, &1))
    end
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

      if headers["authorization"] =~ "Credential=EXAMPLEDELETEKEY01/",
        do: respond(method, uri.path, version, state),
        else: {{403, %{}, ""}, state}
    end)
  end

  defp respond(_method, _path, _version, %{mode: :unavailable} = state), do: {{503, %{}, ""}, state}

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
      true -> {{204, %{}, ""}, update_in(state.objects, &Map.delete(&1, path))}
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
      nvr_archive_receipt_id: id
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

  defp effective(days), do: %{"archive_retention_days" => days}
  defp path(entry, name), do: "/#{@bucket}/recordings/v1/#{entry.id}/#{name}"
  defp paths(entry), do: Enum.map(@names, &path(entry, &1))
  defp put(changes), do: Agent.update(Catalog, &Map.merge(&1, Map.new(changes)))
  defp objects, do: Agent.get(Catalog, & &1.objects)
  defp events, do: Catalog |> Agent.get(& &1.events) |> Enum.reverse()

  defp update_object(entry, name, fun), do: Agent.update(Catalog, &update_in(&1, [:objects, path(entry, name)], fun))
end
