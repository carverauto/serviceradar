defmodule ServiceRadar.Camera.PosterDbTest do
  @moduledoc """
  The still shown for a camera that is not live, and the per-camera request
  claim (OpenSpec `add-camera-walls-and-dashboard-catalog`, camera-walls
  "Cameras provide snapshot posters").
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.Test.CameraLifecycleFixtures

  alias ServiceRadar.Camera.Poster
  alias ServiceRadar.Camera.Snapshot
  alias ServiceRadar.TestSupport

  @moduletag :integration

  @now ~U[2026-12-01 12:00:00.000000Z]
  @jpeg <<0xFF, 0xD8, 0xFF, 0xE0, "synthetic-still", 0xFF, 0xD9>>

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    uid = "sr:camera-poster-#{unique()}"
    create_device!(uid)
    %{source: create_source!(uid)}
  end

  test "a cached still is served with its capture time for a day, then not at all", %{
    source: source
  } do
    assert {:none, _reason} = Poster.fetch(source, now: @now)

    captured_at = DateTime.shift(@now, hour: -23)
    source |> claim!(@now) |> store!(@jpeg, captured_at)

    assert {:ok, %{image: @jpeg, captured_at: ^captured_at, source: :cache}} =
             Poster.fetch(source, now: @now)

    assert {:none, _reason} = Poster.fetch(source, now: DateTime.shift(@now, hour: 2))
  end

  test "a still dated after now is not served", %{source: source} do
    source |> claim!(@now) |> store!(@jpeg, DateTime.shift(@now, minute: 10))

    assert {:none, _reason} = Poster.fetch(source, now: @now)
  end

  test "a camera's next request can be claimed once until it is due", %{source: source} do
    first = claim!(source, @now)
    refused = claim!(source, DateTime.shift(@now, second: 59))
    assert refused.request_id == first.request_id

    due = DateTime.shift(@now, minute: 1)
    assert %{requested_at: ^due} = second = claim!(source, due)
    refute second.request_id == first.request_id
  end

  test "only a bounded JPEG is stored", %{source: source} do
    row = claim!(source, @now)
    oversize = <<0xFF, 0xD8, 0xFF>> <> :binary.copy(<<0>>, Snapshot.max_bytes()) <> <<0xFF, 0xD9>>

    for bad <- [oversize, "<html>login</html>", <<0xFF, 0xD8, 0xFF, 0xE0, "truncated">>] do
      assert_raise Ash.Error.Invalid, fn -> store!(row, bad, @now) end
    end

    assert {:none, _reason} = Poster.fetch(source, now: @now)
  end

  defp claim!(source, at) do
    Snapshot
    |> Ash.Changeset.for_create(
      :claim,
      %{
        camera_source_id: source.id,
        request_id: Ecto.UUID.generate(),
        requested_at: at,
        next_request_at: DateTime.shift(at, minute: 1)
      },
      actor: system_actor()
    )
    |> Ash.create!()
  end

  defp store!(row, image, captured_at) do
    row
    |> Ash.Changeset.for_update(
      :store,
      %{image: image, captured_at: captured_at, next_request_at: DateTime.shift(@now, hour: 1)},
      actor: system_actor()
    )
    |> Ash.update!()
  end
end
