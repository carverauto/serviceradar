defmodule ServiceRadar.Camera.AccessDbTest do
  @moduledoc """
  Who may see a camera, against the real camera policies: a fleet-wide holder
  sees every camera, a device group grant shows the cameras of that group and its
  descendants, and nobody else sees any.
  """
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.Test.CameraAccessFixtures

  alias ServiceRadar.Camera.Access
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Camera.RelaySessionManager
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  @view "devices.cameras.view"
  @recordings "devices.cameras.recordings.view"
  @ptz "devices.cameras.ptz.control"

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    on_exit(&RBAC.invalidate_all_caches/0)

    region = group!()
    gate = group!(region)
    other = group!()

    %{
      region: region,
      gate: gate,
      other: other,
      in_gate: camera!([gate]),
      in_both: camera!([gate, other]),
      in_other: camera!([other]),
      ungrouped: camera!([]),
      # No camera permission, and no devices.view either.
      member: user!(["analytics.view"])
    }
  end

  test "a grant on a parent group shows its descendants' cameras and nothing else", ctx do
    assert visible(ctx, ctx.member) == []
    refute Access.any?(ctx.member, @view)

    grant!(ctx.member, ctx.region, [@view])

    assert Access.any?(ctx.member, @view)
    assert visible(ctx, ctx.member) == [:in_both, :in_gate]
    assert count(ctx, ctx.member) == 2
    assert {:ok, nil} = get(ctx.in_other.id, ctx.member)
    assert {:ok, nil} = get(Ecto.UUID.generate(), ctx.member)

    assert [profile] = profiles(ctx.in_gate, ctx.member)
    assert profile.id == ctx.in_gate.profile.id
    assert profiles(ctx.in_other, ctx.member) == []
  end

  test "viewing and recordings are granted separately", ctx do
    grant!(ctx.member, ctx.gate, [@view])
    grant!(ctx.member, ctx.other, [@recordings])

    assert visible(ctx, ctx.member) == [:in_both, :in_gate]
    assert visible(ctx, ctx.member, :recorded) == [:in_both, :in_other]

    assert Access.recordings_allowed?(ctx.member, ctx.in_other.id)
    refute Access.recordings_allowed?(ctx.member, ctx.in_gate.id)
    refute Access.recordings_allowed?(ctx.member, Ecto.UUID.generate())
    refute Access.allowed?(ctx.member, @view, ctx.in_other.id)

    ids = Enum.map([ctx.in_gate, ctx.in_both, ctx.in_other, ctx.ungrouped], & &1.id)

    assert Access.allowed_ids(ctx.member, @recordings, ids) ==
             MapSet.new([ctx.in_both.id, ctx.in_other.id])
  end

  test "moving cameras is granted separately from viewing them", ctx do
    grant!(ctx.member, ctx.region, [@ptz])

    assert Access.allowed?(ctx.member, @ptz, ctx.in_gate.id)
    refute Access.allowed?(ctx.member, @ptz, ctx.in_other.id)
    refute Access.allowed?(ctx.member, @view, ctx.in_gate.id)
  end

  test "fleet-wide access follows the user's current profile, not what an actor carries", ctx do
    viewer = user!([@view])
    grant!(viewer, ctx.gate, [@view])
    carried = %{id: viewer.id, role: viewer.role, permissions: MapSet.new([@view])}
    narrower = %{carried | permissions: MapSet.new(["analytics.view"])}

    assert Access.scope(carried, @view) == :all
    refute Access.scope(narrower, @view) == :all

    RoleProfile
    |> Ash.get!(viewer.role_profile_id, actor: system())
    |> Ash.Changeset.for_update(:update, %{permissions: ["analytics.view"]},
      actor: system(),
      context: %{privilege_boundary_owned: true}
    )
    |> Ash.update!()

    RBAC.invalidate_all_caches()

    refute Access.scope(carried, @view) == :all
    assert Access.allowed?(carried, @view, ctx.in_gate.id)
    refute Access.allowed?(carried, @view, ctx.ungrouped.id)
  end

  test "fleet-wide holders see every camera, grouped or not", ctx do
    viewer = user!([@view])
    everything = [:in_both, :in_gate, :in_other, :ungrouped]

    assert visible(ctx, viewer) == everything
    assert visible(ctx, viewer, :recorded) == []

    grant!(viewer, ctx.gate, [@view])
    assert visible(ctx, viewer) == everything
  end

  test "revoking a grant and moving a device out both apply to the next read", ctx do
    grant = grant!(ctx.member, ctx.region, [@view])
    assert visible(ctx, ctx.member) == [:in_both, :in_gate]

    assign!(ctx.in_gate.device_uid, [ctx.other], [ctx.gate])
    assert visible(ctx, ctx.member) == [:in_both]
    refute Access.allowed?(ctx.member, @view, ctx.in_gate.id)

    revoke!(ctx.member, grant)
    assert visible(ctx, ctx.member) == []
    refute Access.any?(ctx.member, @view)
  end

  test "a relay opens only for a granted camera, and stops being readable on revocation", ctx do
    assert {:error, :forbidden} = open(ctx.in_gate, ctx.member)

    grant = grant!(ctx.member, ctx.gate, [@view])

    assert {:error, :not_found} = open(ctx.in_other, ctx.member)

    assert {:error, :not_found} =
             open(%{ctx.in_other | id: Ecto.UUID.generate()}, ctx.member)

    assert {:ok, session} = open(ctx.in_gate, ctx.member)
    assert {:ok, %RelaySession{}} = RelaySession.get_by_id(session.id, actor: ctx.member)

    # Another viewer's session on a camera outside the grant is not joinable.
    assert {:ok, foreign} = open(ctx.in_other, system())
    assert session(foreign.id, ctx.member) == nil

    revoke!(ctx.member, grant)
    assert session(session.id, ctx.member) == nil
  end

  @tag timeout: 300_000
  test "a scoped page over 8,000 cameras never rescans a table per camera", ctx do
    insert_cameras!(8_000, ctx.gate, 20)
    grant!(ctx.member, ctx.region, [@view])

    page_query =
      Source
      |> Ash.Query.for_read(:viewable, %{}, actor: ctx.member)
      |> Ash.Query.filter(vendor == "synthetic-scale")
      |> Ash.Query.sort(display_name: :asc)

    {page, plans} =
      explained(fn ->
        Ash.read!(page_query, actor: ctx.member, page: [limit: 50, count: true])
      end)

    assert page.count == 400
    assert length(page.results) == 50
    assert plans != []

    for plan <- plans, node <- plan_nodes(plan), node["Node Type"] == "Seq Scan" do
      assert node["Actual Loops"] == 1, "#{node["Relation Name"]} is scanned once per camera"
    end
  end

  defp visible(ctx, actor, action \\ :viewable) do
    ids = ctx |> scoped_query(actor, action) |> Ash.read!(actor: actor) |> MapSet.new(& &1.id)

    for {name, %{id: id}} <- Enum.sort(cameras(ctx)), MapSet.member?(ids, id), do: name
  end

  defp count(ctx, actor), do: ctx |> scoped_query(actor, :viewable) |> Ash.count!(actor: actor)

  # Other rows may exist in the shared database, so reads name this test's cameras.
  defp scoped_query(ctx, actor, action) do
    ids = for {_name, %{id: id}} <- cameras(ctx), do: id

    Source
    |> Ash.Query.for_read(action, %{}, actor: actor)
    |> Ash.Query.filter(id in ^ids)
  end

  defp cameras(ctx), do: Map.take(ctx, [:in_gate, :in_both, :in_other, :ungrouped])

  defp get(id, actor), do: Source.get_by_id(id, actor: actor, not_found_error?: false)

  defp session(id, actor), do: RelaySession.get_by_id!(id, actor: actor, not_found_error?: false)

  defp profiles(camera, actor) do
    StreamProfile
    |> Ash.Query.filter(camera_source_id == ^camera.id)
    |> Ash.read!(actor: actor)
  end

  defp open(camera, actor) do
    RelaySessionManager.request_open(camera.id, camera.profile.id,
      actor: actor,
      control_gateway_resolver: fn _agent, gateway -> {:ok, gateway} end,
      dispatch_open: fn _agent, _payload, opts, _requester -> {:ok, opts[:command_id]} end
    )
  end

  # Invented rows in bulk: every `nth` camera's device is in `group`.
  defp insert_cameras!(count, group, nth) do
    Repo.query!(
      """
      INSERT INTO platform.ocsf_devices (uid, hostname)
      SELECT 'sr:camera-scale-' || n, 'camera-scale-' || n || '.example.com'
      FROM generate_series(1, $1::int) AS n
      """,
      [count],
      timeout: 60_000
    )

    Repo.query!(
      """
      INSERT INTO platform.device_group_memberships (id, device_uid, device_group_id)
      SELECT gen_random_uuid(), 'sr:camera-scale-' || n, $2::uuid
      FROM generate_series(1, $1::int) AS n
      WHERE n % $3::int = 0
      """,
      [count, Ecto.UUID.dump!(group.id), nth],
      timeout: 60_000
    )

    Repo.query!(
      """
      INSERT INTO platform.camera_sources (device_uid, vendor, vendor_camera_id, display_name)
      SELECT 'sr:camera-scale-' || n, 'synthetic-scale', 'scale-' || n, 'Scale camera ' || n
      FROM generate_series(1, $1::int) AS n
      """,
      [count],
      timeout: 60_000
    )
  end

  # Runs `fun` and returns its result with the executed plan of every camera
  # query it issued.
  defp explained(fun) do
    owner = self()
    handler = "camera-access-plans-#{System.unique_integer([:positive])}"

    event = Repo.config() |> Keyword.fetch!(:telemetry_prefix) |> Kernel.++([:query])

    :telemetry.attach(
      handler,
      event,
      fn _event, _measurements, metadata, _config ->
        if metadata.query =~ ~s("camera_sources"),
          do: send(owner, {handler, metadata.query, metadata.params})
      end,
      nil
    )

    result = fun.()
    :telemetry.detach(handler)
    {result, handler |> drain([]) |> Enum.map(&explain/1)}
  end

  defp drain(handler, acc) do
    receive do
      {^handler, sql, params} -> drain(handler, [{sql, params} | acc])
    after
      0 -> acc
    end
  end

  defp explain({sql, params}) do
    %{rows: [[[%{"Plan" => plan}]]]} =
      Repo.query!("EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) " <> sql, params, timeout: 60_000)

    plan
  end

  defp plan_nodes(plan), do: [plan | Enum.flat_map(plan["Plans"] || [], &plan_nodes/1)]
end
