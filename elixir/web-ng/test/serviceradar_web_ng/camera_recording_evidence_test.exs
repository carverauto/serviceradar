defmodule ServiceRadarWebNG.CameraRecordingEvidenceTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.CameraRecordingEvidence, as: Evidence
  alias ServiceRadarWebNGWeb.CameraLive.Recordings

  @moduletag :db_free
  @schema "integrity.evidence.coverage.v1"

  defp block(n, a, b) do
    %{
      id: "entry-#{n}",
      camera_source_id: "camera-1",
      stream_profile_id: "profile-1",
      recording_block_id: "recording-#{n}",
      descriptor_sha256: String.duplicate("a", 64),
      timeline_start_us: a,
      timeline_end_us: b,
      copy_state: :local_only,
      storage_id: "unused",
      block_key: "private"
    }
  end

  defp window(blocks, gaps \\ []) do
    Evidence.window(%{from_us: 0, to_us: 100, blocks: blocks, gaps: gaps})
  end

  defp reply(body, indices, profile \\ "production") do
    hash = :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)
    {:ok, Jason.encode!(%{schema: @schema, profile: profile, request_sha256: hash, covered: indices})}
  end

  test "only an explicit matching test profile can display test receipts" do
    active = window([block(1, 0, 50), block(2, 50, 100)])

    test_request = fn body ->
      assert %{"profile" => "test"} = Jason.decode!(body)
      reply(body, [0, 1], "test")
    end

    assert %Evidence{profile: "test", state: :test, covered: 2, total: 2} =
             Evidence.fetch(active, [], nil, profile: "test", request: test_request)

    for {profile, response} <- [{"production", "test"}, {"test", "production"}, {"test", nil}, {"other", "other"}] do
      assert %Evidence{state: :unavailable, bands: []} =
               Evidence.fetch(active, [], nil, profile: profile, request: &reply(&1, [0, 1], response))
    end
  end

  test "requests only catalog identities and clips receipt marks to the selected window" do
    active = window([block(1, -10, 10), block(2, 10, 50), block(3, 75, 120)])

    request = fn body ->
      assert %{"schema" => @schema, "blocks" => [first | _] = blocks} = Jason.decode!(body)
      assert map_size(first) == 6
      assert first["descriptor_sha256"] == String.duplicate("a", 64)
      assert Enum.map(blocks, & &1["recording_block_id"]) == Enum.map(1..3, &"recording-#{&1}")
      refute body =~ "private"
      reply(body, [0, 1, 2])
    end

    result = Evidence.fetch(active, [], nil, request: request)
    assert %{state: :secured, total: 3, covered: 3} = result
    assert result.entries == MapSet.new(["entry-1", "entry-2", "entry-3"])
    assert result.bands == [%{top: 0.0, height: 25.0}, %{top: 50.0, height: 50.0}]
  end

  test "marks neither gaps nor overlapping unconfirmed profiles" do
    view =
      window(
        [block(1, 0, 100), %{block(2, 25, 50) | stream_profile_id: "profile-2"}],
        [%{start_us: 10, effective_end_us: 20}, %{start_us: 80, effective_end_us: 120}]
      )

    result = Evidence.fetch(view, [], nil, request: &reply(&1, [0]))
    assert %{state: :partial, total: 2, covered: 1} = result
    assert result.bands == [%{top: 20.0, height: 30.0}, %{top: 75.0, height: 5.0}, %{top: 90.0, height: 10.0}]
  end

  test "missing descriptors, unavailable copies and empty windows cannot imply a receipt" do
    opts = [request: fn _ -> flunk("no identities should leave the process") end]
    assert %{state: :empty} = Evidence.fetch(window([]), [], nil, opts)

    rows = [
      %{block(1, 0, 10) | descriptor_sha256: nil},
      %{block(2, 10, 20) | copy_state: :deleted_by_retention},
      %{block(3, 20, 30) | stream_profile_id: ""},
      %{block(4, 30, 40) | copy_state: :unavailable},
      Map.delete(block(5, 40, 50), :copy_state),
      %{block(6, 50, 60) | copy_state: :quarantined}
    ]

    assert %{state: :none, bands: [], covered: 0} = Evidence.fetch(window(rows), [], nil, opts)
    assert %{state: :too_large} = Evidence.fetch(window(List.duplicate(block(1, 0, 1), 8193)), [], nil, opts)
  end

  test "an old provider, corrupt or mismatched responses and timeouts fail closed" do
    view = window([block(1, 0, 10)])

    for request <- [
          fn _ -> {:ok, ~s({"paired":true,"ready":true})} end,
          fn _ -> {:error, :timeout} end,
          fn _ -> {:ok, "{"} end,
          fn _ -> {:ok, String.duplicate("x", 8193)} end,
          fn _ -> reply("stale", [0]) end,
          &reply(&1, [1]),
          &reply(&1, [-1]),
          &reply(&1, [0, 0]),
          &reply(&1, [0.0])
        ] do
      assert %Evidence{state: :unavailable, covered: 0, bands: []} = Evidence.fetch(view, [], nil, request: request)
    end

    assert %{state: :none} = Evidence.fetch(view, [], nil, request: &reply(&1, []))
  end

  test "batch indices are local and a failed batch invalidates the whole reply" do
    view = window(Enum.map(1..513, &block(&1, 0, 50)))
    result = Evidence.fetch(view, [], nil, request: &reply(&1, [0]))
    assert result.entries == MapSet.new(["entry-1", "entry-513"])

    response = fn body ->
      if length(Jason.decode!(body)["blocks"]) == 512, do: reply(body, [0]), else: {:error, :timeout}
    end

    assert %Evidence{state: :unavailable, covered: 0} = Evidence.fetch(view, [], nil, request: response)
  end

  test "late replies never apply to another window or after leaving the timeline" do
    result = %Evidence{state: :secured, total: 1, covered: 1}
    token = make_ref()
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, mode: :timeline, recording_evidence_token: token}}
    assert {:noreply, ^socket} = Recordings.handle_async(:recording_evidence, {:ok, {make_ref(), result}}, socket)
    published = put_in(socket.assigns.mode, :published)
    assert {:noreply, ^published} = Recordings.handle_async(:recording_evidence, {:ok, {token, result}}, published)
    assert {:noreply, updated} = Recordings.handle_async(:recording_evidence, {:ok, {token, result}}, socket)
    assert updated.assigns.recording_evidence == result
    assert is_nil(updated.assigns.recording_evidence_token)
  end

  test "covered?/1 and clip_covered?/2 reflect confirmed receipts without false positives" do
    secured = %Evidence{state: :secured, covered: 1, total: 1, entries: MapSet.new(["entry-1"])}
    partial = %Evidence{state: :partial, covered: 1, total: 2, entries: MapSet.new(["entry-1"])}
    trial = %Evidence{state: :test, profile: "test", covered: 1, total: 1, entries: MapSet.new(["entry-1"])}
    empty = %Evidence{state: :none, covered: 0, total: 2, entries: MapSet.new()}

    assert Evidence.covered?(secured)
    assert Evidence.covered?(partial)
    assert Evidence.covered?(trial)
    refute Evidence.covered?(empty)
    refute Evidence.covered?(%Evidence{state: :checking, covered: 0})
    refute Evidence.covered?(nil)

    assert Evidence.clip_covered?(secured, %{catalog_entry_id: "entry-1"})
    assert Evidence.clip_covered?(trial, %{catalog_entry_id: "entry-1"})
    refute Evidence.clip_covered?(secured, %{catalog_entry_id: "entry-2"})
    refute Evidence.clip_covered?(secured, %{catalog_entry_id: nil})
    refute Evidence.clip_covered?(nil, %{catalog_entry_id: "entry-1"})
  end
end
