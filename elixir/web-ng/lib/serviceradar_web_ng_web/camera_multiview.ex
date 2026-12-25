defmodule ServiceRadarWebNGWeb.CameraMultiview do
  @moduledoc false

  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Camera.RelaySourceFailure
  alias ServiceRadar.Camera.Source, as: CameraSource
  alias ServiceRadarWebNGWeb.CameraLifecycleView
  alias ServiceRadarWebNGWeb.CameraRelayRetry

  require Ash.Query

  @source_limit 96
  @quality_options ["auto", "low", "medium", "high"]
  # Tiles follow relay state broadcasts; this timer is only a fallback for a
  # missed broadcast and for a session that never leaves `opening`, which
  # stale_pending_session?/1 times out after 45s. Tiles used to re-read their
  # session from the database every second, per tile, per viewer.
  @default_fallback_refresh_ms 15_000
  # Opening a relay reads the source, reserves the relay and dispatches an
  # agent command; that has no bound of its own.
  @open_timeout_ms 30_000
  @terminal_statuses [:closing, :closed, :failed, "closing", "closed", "failed"]
  # Answers to an open that asking again cannot change.
  @final_open_errors [:forbidden, :camera_retired, :not_found, :invalid_uuid]

  def quality_options, do: @quality_options

  def normalize_quality(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()
    if normalized in @quality_options, do: normalized, else: "auto"
  end

  def normalize_quality(value) when is_atom(value), do: value |> Atom.to_string() |> normalize_quality()
  def normalize_quality(_), do: "auto"

  def open_preview_tiles(scope, count, opts \\ [])

  @doc """
  Opens up to `count` viewports at once, one relay per slot. A slot whose
  camera fails to open is retried with the next unused candidate and keeps its
  failure tile when none is left. `:on_tile` is called with `{slot, tile}` as
  each viewport opens, or fails with no candidate left, so a caller can show it
  before the rest are ready.
  Each open fails after `:open_timeout_ms` (30 s). Returns the tiles in slot order.
  `:on_candidates` is called once with every loaded candidate, in the order they
  are tried, before the first relay opens; `:on_spare` with `{slot, candidate}`
  before a spare is opened for a slot whose camera failed.
  """
  def open_preview_tiles(scope, count, opts) when is_integer(count) and count > 0 and is_list(opts) do
    {on_tile, opts} = Keyword.pop(opts, :on_tile, fn _slot_tile -> :ok end)
    {on_candidates, opts} = Keyword.pop(opts, :on_candidates, fn _candidates -> :ok end)
    {on_spare, opts} = Keyword.pop(opts, :on_spare, fn _slot_candidate -> :ok end)
    {timeout_ms, opts} = Keyword.pop(opts, :open_timeout_ms, @open_timeout_ms)
    quality = opts |> Keyword.get(:quality, "auto") |> normalize_quality()
    loader_opts = Keyword.merge(opts, quality: quality, layout_count: count)

    scope
    |> load_relay_candidates(@source_limit, loader_opts)
    |> open_preview_candidates(count, %{
      scope: scope,
      on_tile: on_tile,
      on_candidates: on_candidates,
      on_spare: on_spare,
      timeout_ms: timeout_ms
    })
  end

  def open_preview_tiles(_scope, _count, _opts), do: []

  @doc """
  A tile without a session for each of `camera_source_ids` the caller may view,
  in the order given. A camera that cannot be streamed has no
  `:stream_profile_id` and says why in `:error`.
  """
  def camera_tiles(scope, camera_source_ids, opts \\ []) do
    opts = Keyword.put(opts, :camera_source_ids, camera_source_ids)
    tiles = Map.new(load_relay_candidates(scope, length(camera_source_ids), opts), &{&1.camera_source_id, &1})
    Enum.flat_map(camera_source_ids, &List.wrap(Map.get(tiles, &1)))
  end

  @doc """
  Opens a relay for each of `tiles` at once, as `open_preview_tiles/3` does but
  without spares: a camera that fails keeps its own tile. `on_tile` is called
  with each tile once its open has finished. Returns the tiles in order.
  """
  def open_camera_tiles(scope, tiles, on_tile) when is_list(tiles) and is_function(on_tile, 1) do
    open_preview_candidates(tiles, length(tiles), %{
      scope: scope,
      on_tile: fn {_slot, tile} -> on_tile.(tile) end,
      on_candidates: fn _tiles -> :ok end,
      on_spare: fn _slot_candidate -> :ok end,
      timeout_ms: @open_timeout_ms
    })
  end

  def open_source_preview(scope, camera_source_id, opts \\ [])

  @doc """
  Opens one camera's relay as the caller. `:on_source` is called with the
  camera's tile once its source is read, before its relay is requested.
  """
  def open_source_preview(scope, camera_source_id, opts) when is_binary(camera_source_id) and is_list(opts) do
    quality = opts |> Keyword.get(:quality, "high") |> normalize_quality()
    profile_id = Keyword.get(opts, :stream_profile_id)
    on_source = Keyword.get(opts, :on_source, fn _tile -> :ok end)

    case CameraSource.get_by_id(camera_source_id, load: [:stream_profiles], scope: scope) do
      # A retired camera is never streamed; its page shows the removed state.
      {:ok, %{retired_at: %DateTime{}} = source} ->
        lifecycle_tile(source)

      {:ok, source} ->
        case candidate_from_source(source, quality: quality, stream_profile_id: profile_id, layout_count: 1) do
          nil ->
            unavailable_tile(source)

          candidate ->
            on_source.(candidate)
            open_tile(candidate, scope)
        end

      {:error, reason} ->
        %{label: "Camera", detail: "Primary stream", session: nil, error: format_error(reason)}
    end
  end

  def open_source_preview(_scope, _camera_source_id, _opts),
    do: %{label: "Camera", detail: "Primary stream", session: nil, error: "Invalid camera source"}

  def load_relay_candidates(scope, limit \\ @source_limit, opts \\ []) do
    case Application.get_env(:serviceradar_web_ng, :camera_relay_candidate_loader) do
      loader when is_function(loader, 3) ->
        loader.(scope, limit, opts)

      loader when is_function(loader, 2) ->
        loader.(scope, limit)

      _other ->
        load_relay_candidates_from_db(scope, limit, opts)
    end
  end

  # Named cameras (`:camera_source_ids`) all get a tile; otherwise only the
  # cameras that can be streamed are candidates.
  defp load_relay_candidates_from_db(scope, limit, opts) do
    ids = Keyword.get(opts, :camera_source_ids)

    query =
      CameraSource
      |> Ash.Query.for_read(:viewable)
      |> filter_camera_ids(ids)
      |> Ash.Query.load(:stream_profiles)
      |> Ash.Query.sort(inserted_at: :asc)
      |> Ash.Query.limit(limit)

    case Ash.read(query, scope: scope) do
      {:ok, results} ->
        results
        |> page_results()
        |> Enum.map(&(candidate_from_source(&1, opts) || if(ids, do: unavailable_tile(&1))))
        |> Enum.reject(&is_nil/1)

      {:error, _reason} ->
        []
    end
  end

  defp filter_camera_ids(query, nil), do: query
  defp filter_camera_ids(query, ids), do: Ash.Query.filter(query, id in ^ids)

  defp open_preview_candidates(candidates, count, ctx) when is_list(candidates) do
    ctx.on_candidates.(candidates)
    {first, rest} = Enum.split(candidates, count)

    running =
      first
      |> Enum.with_index()
      |> Map.new(fn {candidate, slot} -> start_open(candidate, slot, ctx) end)

    running
    |> collect_opens(rest, ctx, %{})
    |> Enum.sort_by(fn {slot, _tile} -> slot end)
    |> Enum.map(fn {_slot, tile} -> tile end)
  end

  defp open_preview_candidates(_candidates, _count, _ctx), do: []

  # Linked to the caller; an open that raises returns a failure tile instead.
  defp start_open(candidate, slot, ctx) do
    task = Task.async(fn -> safe_open_tile(candidate, ctx.scope) end)
    deadline = System.monotonic_time(:millisecond) + ctx.timeout_ms
    {task.ref, %{task: task, slot: slot, candidate: candidate, deadline: deadline}}
  end

  defp safe_open_tile(candidate, scope) do
    open_tile(candidate, scope)
  rescue
    error -> refused_tile(candidate, Exception.message(error))
  catch
    kind, reason -> refused_tile(candidate, "#{kind}: #{inspect(reason)}")
  end

  defp collect_opens(running, _rest, _ctx, done) when map_size(running) == 0, do: done

  defp collect_opens(running, rest, ctx, done) do
    wait = running |> Map.values() |> Enum.map(& &1.deadline) |> Enum.min()
    wait = max(wait - System.monotonic_time(:millisecond), 0)

    {running, rest, done} =
      receive do
        {ref, tile} when is_map_key(running, ref) ->
          Process.demonitor(ref, [:flush])
          {open, running} = Map.pop!(running, ref)
          place(open.slot, tile, {running, rest, done}, ctx)
      after
        wait -> expire_opens(running, rest, ctx, done)
      end

    collect_opens(running, rest, ctx, done)
  end

  defp expire_opens(running, rest, ctx, done) do
    now = System.monotonic_time(:millisecond)
    {expired, live} = Enum.split_with(running, fn {_ref, open} -> open.deadline <= now end)

    Enum.reduce(expired, {Map.new(live), rest, done}, fn {_ref, open}, acc ->
      tile =
        case Task.shutdown(open.task, :brutal_kill) do
          {:ok, tile} -> tile
          _timed_out -> refused_tile(open.candidate, "Relay open timed out")
        end

      place(open.slot, tile, acc, ctx)
    end)
  end

  defp place(slot, tile, {running, rest, done}, ctx) do
    if session_id(tile) || rest == [] do
      ctx.on_tile.({slot, tile})
      {running, rest, Map.put(done, slot, tile)}
    else
      [next | rest] = rest
      ctx.on_spare.({slot, next})
      {ref, open} = start_open(next, slot, ctx)
      {Map.put(running, ref, open), rest, done}
    end
  end

  # A tile is often asked for again, so each answer replaces the whole answer
  # before it: a reason left on a tile that plays would show once it stops.
  defp playing_tile(candidate, session), do: Map.merge(candidate, %{session: session, error: nil})
  defp failed_tile(candidate, error), do: Map.merge(candidate, %{session: nil, error: error, relay_retry: nil})

  # A passing refusal is tried again. A tile with an ended session keeps it, and
  # so its last picture, meanwhile.
  defp refused_tile(candidate, reason) when reason in @final_open_errors, do: failed_tile(candidate, format_error(reason))

  defp refused_tile(candidate, {:camera_unavailable, _status} = reason), do: failed_tile(candidate, format_error(reason))

  defp refused_tile(candidate, reason) do
    session = Map.get(candidate, :session)

    Map.merge(candidate, %{
      session: session,
      error: if(is_nil(session), do: format_error(reason)),
      relay_retry: Map.get(candidate, :relay_retry) || CameraRelayRetry.refused(monotonic_seconds())
    })
  end

  defp monotonic_seconds, do: System.monotonic_time(:second)

  @doc """
  Subscribes the calling LiveView to relay state for the tile's session, once.
  `subscribed` is the set of session ids already subscribed; returns it updated.
  """
  def subscribe_relay_state(subscribed, tile) do
    case session_id(tile) do
      session_id when is_binary(session_id) ->
        if MapSet.member?(subscribed, session_id) do
          subscribed
        else
          :ok = RelayPubSub.subscribe(session_id)
          MapSet.put(subscribed, session_id)
        end

      _ ->
        subscribed
    end
  end

  @doc "Fallback refresh interval for camera tiles (`:camera_relay_poll_interval_ms`)."
  def fallback_refresh_ms do
    case Application.get_env(:serviceradar_web_ng, :camera_relay_poll_interval_ms, @default_fallback_refresh_ms) do
      value when is_integer(value) and value > 0 -> value
      _other -> @default_fallback_refresh_ms
    end
  end

  @doc """
  Re-reads the tile's relay session as the caller. Returns `nil` when the
  session, or the camera behind it, is no longer readable by the caller: the
  tile, its label and links must leave the page. Any other failed read keeps the
  tile until the next refresh.

  A relay that ended for a passing reason (`CameraRelayRetry`) is asked for again.
  Until a new one opens the tile keeps the ended session, whose player still
  shows the last picture. `CameraRelayRecovery` asks again for a tile without a
  session.
  """
  def refresh_tile_session(scope, tile) when is_map(tile) do
    case session_id(tile) do
      session_id when is_binary(session_id) ->
        case fetch_relay_session(scope, session_id) do
          :unreadable -> nil
          {:ok, session} -> refresh_or_retry_session(scope, tile, session)
          {:error, reason} -> Map.put(tile, :error, format_error(reason))
        end

      _ ->
        tile
    end
  end

  def refresh_tile_session(_scope, tile), do: tile

  @doc "The tile a single-camera page shows once its camera is no longer readable."
  def unreadable_tile, do: %{label: "Camera", detail: "Primary stream", session: nil, error: "Camera not found"}

  @doc """
  Reads a relay session as the caller. `:unreadable` when the caller may no
  longer read it (gone, filtered out by camera access, or forbidden);
  `{:error, reason}` for a failure that says nothing about access.
  """
  def fetch_relay_session(scope, session_id) do
    case fetch_session(scope, session_id) do
      {:ok, nil} -> :unreadable
      {:ok, session} -> {:ok, session}
      {:error, reason} -> if unreadable_error?(reason), do: :unreadable, else: {:error, reason}
    end
  end

  defp unreadable_error?(%Ash.Error.Forbidden{}), do: true
  defp unreadable_error?(%Ash.Error.Query.NotFound{}), do: true
  defp unreadable_error?(%Ash.Error.Invalid{errors: errors}), do: Enum.any?(errors, &unreadable_error?/1)
  defp unreadable_error?(reason), do: reason in [:forbidden, :not_found]

  def session_id(%{session: %{id: session_id}}) when is_binary(session_id), do: session_id
  def session_id(_tile), do: nil

  @doc "Whether a relay session can still deliver media: it is not closing, closed or failed."
  def live_session?(%{status: status}) when status in @terminal_statuses, do: false
  def live_session?(%{}), do: true
  def live_session?(_session), do: false

  def format_error({:agent_offline, agent_id}) when is_binary(agent_id), do: "Assigned agent #{agent_id} is offline"

  def format_error({:agent_offline, _agent_id}), do: "Assigned agent is offline"
  def format_error(:forbidden), do: "Not authorized for camera relay access"
  def format_error(:camera_retired), do: CameraLifecycleView.relay_refused_message()
  def format_error({:camera_unavailable, status}), do: CameraLifecycleView.unavailable_message(status)
  def format_error(:invalid_uuid), do: "Invalid camera relay request"
  def format_error(reason) when is_binary(reason), do: RelaySourceFailure.describe(reason) || reason
  def format_error(reason), do: inspect(reason)

  defp open_tile(%{missing: %{}} = tile, _scope), do: tile

  defp open_tile(candidate, scope) do
    opts = maybe_put_insecure_skip_verify([scope: scope], candidate)

    case relay_session_manager().request_open(
           candidate.camera_source_id,
           candidate.stream_profile_id,
           opts
         ) do
      {:ok, session} ->
        playing_tile(candidate, session)

      {:error, reason} ->
        refused_tile(candidate, reason)
    end
  end

  defp refresh_or_retry_session(scope, tile, session) do
    cond do
      stale_pending_session?(session) and not Map.get(tile, :relay_retry_attempted, false) ->
        tile
        |> Map.put(:session, nil)
        |> Map.put(:relay_retry_attempted, true)
        |> open_tile(scope)

      stale_pending_session?(session) ->
        tile |> Map.put(:session, nil) |> refused_tile("Relay opening timed out")

      CameraRelayRetry.retryable?(session) ->
        reopen_ended_relay(scope, tile, session)

      true ->
        playing_tile(tile, session)
    end
  end

  defp reopen_ended_relay(scope, tile, session) do
    case tile |> playing_tile(session) |> start_retry() do
      {:open, tile} -> open_tile(tile, scope)
      {_waiting_or_stopped, tile} -> tile
    end
  end

  @doc "Whether the tile has no relay and is to ask for one at `relay_retry.due_at`."
  def waiting_for_relay?(%{session: nil, relay_retry: %CameraRelayRetry{due_at: due_at}}), do: is_integer(due_at)
  def waiting_for_relay?(_tile), do: false

  @doc """
  Starts the tile's next attempt when it is due. `{:open, tile}` is for
  `open_camera_tiles/3`; the others are what the tile shows until then.
  """
  @spec start_retry(map()) :: {:open | :wait | :stopped, map()}
  def start_retry(tile) do
    case CameraRelayRetry.next(Map.get(tile, :relay_retry), tile.session, monotonic_seconds()) do
      # A relay that opens late gets its own reopening.
      {:open, retry} ->
        {:open, tile |> Map.put(:relay_retry, retry) |> Map.delete(:relay_retry_attempted)}

      {:wait, retry} ->
        {:wait, Map.put(tile, :relay_retry, retry)}

      :give_up ->
        {:stopped, tile |> failed_tile(stopped_reason(tile)) |> Map.put(:relay_retry, CameraRelayRetry.stopped())}
    end
  end

  @doc """
  The tile with a fresh, immediate attempt when it is served by `agent_id` and
  lost or was refused its relay for a passing reason; `nil` otherwise.
  """
  @spec renew_retry(map(), String.t()) :: map() | nil
  def renew_retry(%{agent_id: agent_id, session: session} = tile, agent_id) do
    lost? = if session, do: CameraRelayRetry.retryable?(session), else: is_struct(tile[:relay_retry], CameraRelayRetry)
    if lost?, do: Map.put(tile, :relay_retry, CameraRelayRetry.renew(session, monotonic_seconds()))
  end

  def renew_retry(_tile, _agent_id), do: nil

  defp stopped_reason(%{session: nil, error: error}), do: error

  defp stopped_reason(%{session: session}) do
    RelaySourceFailure.describe(Map.get(session, :failure_reason)) || "Live video stopped and could not be reopened"
  end

  defp candidate_from_source(%{id: source_id, stream_profiles: profiles} = source, opts) when is_list(profiles) do
    quality = opts |> Keyword.get(:quality, "auto") |> normalize_quality()
    layout_count = Keyword.get(opts, :layout_count)
    requested_profile_id = Keyword.get(opts, :stream_profile_id)
    profile = select_profile_for_quality(profiles, quality, layout_count, requested_profile_id)

    cond do
      CameraLifecycleView.missing?(source) ->
        lifecycle_tile(source)

      is_nil(profile) ->
        nil

      not assigned_for_relay?(source) ->
        nil

      unavailable?(source) ->
        nil

      true ->
        %{
          camera_source_id: source_id,
          stream_profile_id: profile.id,
          agent_id: Map.get(source, :assigned_agent_id),
          device_uid: Map.get(source, :device_uid),
          vendor: Map.get(source, :vendor),
          event_ingestion: event_ingestion_summary(source),
          sensor_kind: Map.get(source, :sensor_kind),
          label: camera_label(source),
          detail: profile_label(profile),
          source_status: Map.get(source, :availability_status),
          insecure_skip_verify: insecure_skip_verify?(profile) or insecure_skip_verify?(source),
          session: nil,
          error: nil
        }
    end
  end

  defp candidate_from_source(_source, _opts), do: nil

  @doc """
  The tile for a retired or missing camera source, carrying its `device_uid`,
  `vendor` and `event_ingestion` summary, or `nil` for a camera that is neither.
  """
  @spec lifecycle_tile(map()) :: map() | nil
  def lifecycle_tile(source) do
    cond do
      CameraLifecycleView.retired?(source) ->
        source |> CameraLifecycleView.retired_tile() |> put_event_metadata(source)

      CameraLifecycleView.missing?(source) ->
        source |> CameraLifecycleView.missing_tile() |> put_event_metadata(source)

      true ->
        nil
    end
  end

  defp put_event_metadata(tile, source) do
    Map.merge(tile, %{
      device_uid: Map.get(source, :device_uid),
      vendor: Map.get(source, :vendor),
      event_ingestion: event_ingestion_summary(source)
    })
  end

  @doc """
  Selects the best relay-eligible stream profile for the requested `quality`
  (`"auto" | "low" | "medium" | "high"`) and optional `layout_count` /
  explicit `requested_profile_id`.
  """
  def select_profile_for_quality(profiles, quality \\ "auto", layout_count \\ nil, requested_profile_id \\ nil)

  def select_profile_for_quality(profiles, quality, layout_count, requested_profile_id) when is_list(profiles) do
    eligible = Enum.filter(profiles, &relay_eligible?/1)

    explicit =
      if is_binary(requested_profile_id) and String.trim(requested_profile_id) != "" do
        Enum.find(eligible, &(to_string(Map.get(&1, :id)) == String.trim(requested_profile_id)))
      end

    explicit ||
      eligible
      |> Enum.sort_by(&profile_preference(&1, effective_quality(quality, layout_count)))
      |> List.first()
  end

  def select_profile_for_quality(_profiles, _quality, _layout_count, _requested_profile_id), do: nil

  defp effective_quality("auto", layout_count) when is_integer(layout_count) and layout_count <= 4, do: "medium"
  defp effective_quality("auto", _layout_count), do: "low"
  defp effective_quality(quality, _layout_count), do: normalize_quality(quality)

  defp relay_eligible?(%{relay_eligible: false}), do: false
  defp relay_eligible?(_profile), do: true

  defp profile_preference(profile, quality) do
    label =
      [
        Map.get(profile, :profile_name),
        Map.get(profile, :vendor_profile_id)
      ]
      |> first_present()
      |> to_string()
      |> String.downcase()

    tier =
      cond do
        String.contains?(label, "high") -> :high
        String.contains?(label, "main") -> :main
        # A camera without stream profiles of its own reports its full picture as "default".
        label == "default" -> :main
        String.contains?(label, "medium") or String.contains?(label, "med") -> :medium
        String.contains?(label, "low") or String.contains?(label, "sub") -> :low
        String.contains?(label, "package") -> :package
        true -> :other
      end

    case quality do
      "high" ->
        Map.get(%{high: 0, main: 1, medium: 2, low: 3, package: 4, other: 5}, tier, 5)

      "medium" ->
        Map.get(%{medium: 0, main: 1, high: 2, low: 3, package: 4, other: 5}, tier, 5)

      _low ->
        Map.get(%{low: 0, medium: 1, main: 2, high: 3, package: 4, other: 5}, tier, 5)
    end
  end

  # Only the agent is required: the stored gateway is a hint, and core resolves
  # the agent's live control-session gateway when it opens the relay.
  defp assigned_for_relay?(source), do: present?(Map.get(source, :assigned_agent_id))

  defp unavailable_tile(source) do
    put_event_metadata(
      %{
        camera_source_id: source.id,
        sensor_kind: Map.get(source, :sensor_kind),
        label: camera_label(source),
        detail: "Primary stream",
        session: nil,
        error: preview_unavailable_reason(source)
      },
      source
    )
  end

  defp preview_unavailable_reason(source) do
    cond do
      not assigned_for_relay?(source) -> "Camera source has no assigned agent"
      unavailable?(source) -> "Camera is #{String.downcase(to_string(source.availability_status))}"
      true -> "No relay-capable stream profile"
    end
  end

  defp unavailable?(source) do
    status =
      source
      |> Map.get(:availability_status)
      |> to_string()
      |> String.downcase()

    status in ["offline", "unavailable", "disabled"]
  end

  defp camera_label(source) do
    first_present([
      Map.get(source, :display_name),
      Map.get(source, :vendor_camera_id),
      Map.get(source, :device_uid),
      "Camera"
    ])
  end

  defp profile_label(profile) do
    first_present([
      Map.get(profile, :profile_name),
      Map.get(profile, :vendor_profile_id),
      "Primary stream"
    ])
  end

  defp fetch_session(scope, session_id) do
    fetcher =
      Application.get_env(
        :serviceradar_web_ng,
        :camera_relay_session_fetcher,
        fn id, opts -> RelaySession.get_by_id(id, opts) end
      )

    fetcher.(session_id, scope: scope)
  end

  defp relay_session_manager do
    Application.get_env(
      :serviceradar_web_ng,
      :camera_relay_session_manager,
      ServiceRadar.Camera.RelaySessionManager
    )
  end

  defp page_results(%Ash.Page.Keyset{results: results}), do: results
  defp page_results(%Ash.Page.Offset{results: results}), do: results
  defp page_results(results) when is_list(results), do: results
  defp page_results(_), do: []

  defp first_present(values) do
    Enum.find_value(values, fn value ->
      if present?(value), do: to_string(value)
    end)
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(nil), do: false
  defp present?(_value), do: true

  defp maybe_put_insecure_skip_verify(opts, %{insecure_skip_verify: true}) do
    Keyword.put(opts, :insecure_skip_verify, true)
  end

  defp maybe_put_insecure_skip_verify(opts, _candidate), do: opts

  defp stale_pending_session?(%{status: status, media_ingest_id: media_ingest_id} = session)
       when status in [:requested, :opening, "requested", "opening"] do
    not present?(media_ingest_id) and older_than?(Map.get(session, :updated_at), 45)
  end

  defp stale_pending_session?(_session), do: false

  defp older_than?(%NaiveDateTime{} = value, seconds) do
    NaiveDateTime.diff(NaiveDateTime.utc_now(), value, :second) > seconds
  end

  defp older_than?(%DateTime{} = value, seconds) do
    DateTime.diff(DateTime.utc_now(), value, :second) > seconds
  end

  defp older_than?(_value, _seconds), do: false

  defp insecure_skip_verify?(value) do
    truthy?(Map.get(value, :insecure_skip_verify)) or
      truthy?(metadata_value(value, "insecure_skip_verify"))
  end

  defp metadata_value(value, key) do
    value
    |> Map.get(:metadata)
    |> case do
      metadata when is_map(metadata) -> Map.get(metadata, key) || Map.get(metadata, :insecure_skip_verify)
      _metadata -> nil
    end
  end

  @doc """
  Normalizes camera event-ingestion metadata (`event_mode`,
  `mqtt_connection_status`, `mqtt_api_supported`, `mqtt_warning`,
  `event_listener`, `event_listener_warning`) into a compact display map for Vantage camera detail views, or `nil` when absent.
  """
  @spec event_ingestion_summary(map() | nil) :: map() | nil
  def event_ingestion_summary(%{metadata: metadata}) when is_map(metadata) do
    mode =
      metadata
      |> metadata_string("event_mode")
      |> case do
        nil -> nil
        value -> String.downcase(value)
      end

    case mode do
      "mqtt_push" ->
        mqtt_event_ingestion_summary(metadata)

      "pull_websocket" ->
        %{
          mode: "pull_websocket",
          label: "VAPIX WebSocket",
          variant: "info",
          detail: "Collecting events via VAPIX WebSocket polling"
        }

      "listen_websocket" ->
        live_event_ingestion_summary(metadata)

      "disabled" ->
        %{
          mode: "disabled",
          label: "Events Disabled",
          variant: "ghost",
          detail: "Camera event ingestion is disabled"
        }

      _other ->
        nil
    end
  end

  def event_ingestion_summary(_source), do: nil

  defp live_event_ingestion_summary(metadata) do
    {label, variant, detail} =
      case metadata_string(metadata, "event_listener") do
        "connected" ->
          {"Live Events", "success", "The agent has an open event connection to this device"}

        "disconnected" ->
          {"Live Events Disconnected", "warning",
           metadata_string(metadata, "event_listener_warning") ||
             "The agent has no event connection to this device"}

        "connecting" ->
          {"Live Events Connecting", "info", "The agent is connecting to this device"}

        _unknown ->
          {"Live Events", "info", "The state of the event connection is not known"}
      end

    %{mode: "listen_websocket", label: label, variant: variant, detail: detail}
  end

  defp mqtt_event_ingestion_summary(metadata) do
    status = metadata |> metadata_string("mqtt_connection_status") |> normalize_lower()
    api_supported = Map.get(metadata, "mqtt_api_supported")
    warning = metadata_string(metadata, "mqtt_warning")

    cond do
      api_supported == false ->
        %{
          mode: "mqtt_push",
          label: "MQTT Unsupported",
          variant: "warning",
          detail: warning || "Camera firmware does not expose the VAPIX MQTT API"
        }

      status == "connected" ->
        %{
          mode: "mqtt_push",
          label: "MQTT Connected",
          variant: "success",
          detail: "Pushing events to NATS MQTT broker"
        }

      status in ["disconnected", "error", "connecting"] or present?(warning) ->
        %{
          mode: "mqtt_push",
          label: "MQTT Disconnected",
          variant: "warning",
          detail: warning || "Camera MQTT client is not connected"
        }

      true ->
        %{
          mode: "mqtt_push",
          label: "MQTT Push",
          variant: "info",
          detail: "Configured for native NATS MQTT event ingestion"
        }
    end
  end

  defp metadata_string(metadata, key) when is_map(metadata) do
    case Map.get(metadata, key) do
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed == "", do: nil, else: trimmed

      _other ->
        nil
    end
  end

  defp normalize_lower(nil), do: nil
  defp normalize_lower(value) when is_binary(value), do: String.downcase(value)

  defp truthy?(true), do: true
  defp truthy?("true"), do: true
  defp truthy?("1"), do: true
  defp truthy?(1), do: true
  defp truthy?(_value), do: false
end
