defmodule ServiceRadar.Inventory.PassiveChangeDetector do
  @moduledoc """
  Asynchronous passive posture drift and new-protocol detector.

  Compares normalized DPI protocols (`metadata["dpi"]`) and passive fingerprints
  (`metadata["passive_fingerprint"]`: `tls.ja4`, `ssh.hassh`, `os.family`/`os.name`,
  `tcp.os_family`/`tcp.os_name`, and `recog` OS fallback) against the device's
  `ServiceRadar.Inventory.DevicePassiveBaseline` keyed by `(partition_id, device_uid)`.

  Runs strictly outside device-upsert transactions via a bounded
  `Task.Supervisor`. Publishes OCSF Detection Finding (`class_uid: 2004`) JSON
  events to NATS JetStream subject `events.security.passive_visibility` so the
  existing `EventWriter` (`events.>` stream), Alerts, Causal, and Security
  pipelines consume them without direct database writes.

  Noise controls:
    * First observation for a `(partition_id, device_uid)` seeds the baseline
      silently (zero events emitted) and sets `warmup_until`.
    * Observations arriving before `warmup_until` merge into the baseline
      silently without emitting drift or unexpected-protocol events.
    * After warmup, per-device/change-kind cooldowns deduplicate repeated
      `passive.new_protocol`, `passive.fingerprint_changed`, and
      `passive.unexpected_protocol` events. Expired cooldowns are pruned and
      retained cooldown keys are strictly bounded.
    * Publisher errors or exceptions are logged with telemetry and never crash
      or block inventory ingestion.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.OCSF
  alias ServiceRadar.Inventory.DeviceEnrichmentRules
  alias ServiceRadar.Inventory.DevicePassiveBaseline
  alias ServiceRadar.Inventory.DpiProtocolCatalog
  alias ServiceRadar.Inventory.PassiveVisibility
  alias ServiceRadar.NATS.JetStreamPublish

  require Logger

  @subject "events.security.passive_visibility"
  @log_provider "passive_visibility"
  @task_supervisor ServiceRadar.Inventory.PassiveChangeDetector.TaskSupervisor

  @event_new_protocol "passive.new_protocol"
  @event_fingerprint_changed "passive.fingerprint_changed"
  @event_unexpected_protocol "passive.unexpected_protocol"

  @default_warmup_seconds 900
  @default_cooldown_seconds 21_600
  @max_cooldown_entries 256
  @max_recog_summary_entries 9

  @default_disallowed_categories ["ot_ics"]
  @default_tag_policy %{
    "segment_role" => %{
      "ot" => ["ot_ics"],
      "ics" => ["ot_ics"],
      "management" => ["management"],
      "mgmt" => ["management"],
      "user" => [],
      "guest" => []
    }
  }

  @type evaluation ::
          {:seed, map(), []}
          | {:update, map(), [map()]}
          | :noop

  @doc "JetStream subject for passive visibility change events."
  @spec subject() :: String.t()
  def subject, do: @subject

  @doc "TaskSupervisor name used to bound asynchronous detection work."
  @spec task_supervisor() :: module()
  def task_supervisor, do: @task_supervisor

  @doc "Default warmup duration in seconds (15 minutes)."
  @spec default_warmup_seconds() :: pos_integer()
  def default_warmup_seconds, do: @default_warmup_seconds

  @doc "Default cooldown duration in seconds (6 hours)."
  @spec default_cooldown_seconds() :: pos_integer()
  def default_cooldown_seconds, do: @default_cooldown_seconds

  @doc "Maximum number of cooldown entries retained per baseline."
  @spec max_cooldown_entries() :: pos_integer()
  def max_cooldown_entries, do: @max_cooldown_entries

  @doc "Returns true when asynchronous passive change detection is enabled."
  @spec enabled?() :: boolean()
  def enabled? do
    Application.get_env(:serviceradar_core, :passive_change_detector_enabled, true) != false
  end

  @doc "Returns true when JetStream emission is enabled (false = seed/update silently)."
  @spec emit_events?(keyword()) :: boolean()
  def emit_events?(opts \\ []) do
    case Keyword.fetch(opts, :emit_events) do
      {:ok, value} when is_boolean(value) ->
        value

      :error ->
        Application.get_env(:serviceradar_core, :passive_change_detector_emit_events, true) !=
          false
    end
  end

  @doc """
  Enqueues a committed batch of device upsert records for asynchronous passive
  change detection.

  Filters synchronously to records that carry passive visibility observations
  and applies `remap` so baselines are keyed under the canonical survivor UID.
  Always returns `:ok` without blocking or raising.
  """
  @spec enqueue_batch([map()], map(), keyword()) :: :ok
  def enqueue_batch(device_records, remap \\ %{}, opts \\ [])

  def enqueue_batch(device_records, remap, opts) when is_list(device_records) and is_map(remap) do
    if enabled?() do
      observations = extract_observations(device_records, remap)
      dispatch_observations(observations, opts)
    else
      :ok
    end
  rescue
    error ->
      Logger.warning("PassiveChangeDetector enqueue failed: #{Exception.message(error)}")
      :ok
  end

  def enqueue_batch(_device_records, _remap, _opts), do: :ok

  @doc """
  Processes a list of extracted passive observations against
  `platform.device_passive_baselines` and publishes any emitted OCSF events.
  """
  @spec process_batch([map()], keyword()) :: :ok
  def process_batch(observations, opts \\ []) when is_list(observations) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:passive_change_detector))

    Enum.each(observations, fn observation ->
      process_observation(observation, actor, opts)
    end)

    :ok
  end

  @doc """
  Pure baseline evaluation against one normalized passive observation.

  Accepts an existing `%DevicePassiveBaseline{}` (or map with baseline fields)
  or `nil` for the first observation. Returns:
    * `{:seed, baseline_attrs, []}` when no baseline exists yet (silent seeding)
    * `{:update, baseline_attrs, events}` when updating an existing baseline
    * `:noop` when the observation carries no passive visibility signals
  """
  @spec evaluate(DevicePassiveBaseline.t() | map() | nil, map(), keyword()) :: evaluation()
  def evaluate(baseline, record, opts \\ [])

  def evaluate(baseline, record, opts) when is_map(record) do
    case extract_observation(record) do
      nil -> :noop
      observation -> evaluate_observation(baseline, observation, opts)
    end
  end

  def evaluate(_baseline, _record, _opts), do: :noop

  @doc """
  Publishes OCSF passive visibility change events to JetStream.

  Respects `:emit_events` (default `true`) and uses `:publisher` (or the
  `:passive_visibility_event_publisher` app env, defaulting to
  `ServiceRadar.NATS.JetStreamPublish.publish/3`). Errors, raises, and exits are
  logged with telemetry and never propagate.
  """
  @spec publish_events([map()], keyword()) :: :ok
  def publish_events([], _opts), do: :ok

  def publish_events(events, opts) when is_list(events) do
    if emit_events?(opts) do
      publisher = resolve_publisher(opts)

      Enum.each(events, fn event ->
        publish_one(event, publisher)
      end)
    else
      emit_telemetry(:event_suppressed, %{count: length(events)}, %{reason: :emit_disabled})
    end

    :ok
  end

  @doc """
  Evaluates segment policy for a protocol category (`"ot_ics"` or `"management"`)
  against a device observation.

  Returns `{:allowed, reason}` or `{:disallowed, reason}`.
  """
  @spec evaluate_segment_policy(String.t(), map(), map()) ::
          {:allowed | :disallowed, String.t()}
  def evaluate_segment_policy(category, observation, raw_policy \\ %{})
      when is_binary(category) and is_map(observation) do
    policy = normalize_segment_policy(raw_policy)
    partition = Map.get(observation, :partition_id) || "default"
    ip = Map.get(observation, :ip)
    tags = Map.get(observation, :tags) || %{}

    cond do
      (match = match_cidr_policy(ip, policy.cidrs)) != nil ->
        {cidr_str, allowed} = match
        verdict(category in allowed, "cidr:#{cidr_str}")

      Map.has_key?(policy.partitions, partition) ->
        allowed = Map.fetch!(policy.partitions, partition)
        verdict(category in allowed, "partition:#{partition}")

      (tag_match = match_tag_policy(tags, policy.tags)) != nil ->
        {tag_key, tag_val, allowed} = tag_match
        verdict(category in allowed, "tag:#{tag_key}=#{tag_val}")

      true ->
        verdict(category not in policy.default_disallowed_categories, "default_policy")
    end
  end

  @doc false
  @spec extract_observation(map()) :: map() | nil
  def extract_observation(record) when is_map(record) do
    uid = clean_string(field(record, :uid))

    if is_nil(uid) do
      nil
    else
      metadata = map_field(record, :metadata)
      os = map_field(record, :os)
      dpi = map_field(metadata, "dpi")
      pf = map_field(metadata, "passive_fingerprint")

      protocols = extract_protocols(dpi)
      ja4 = nested_string(pf, ["tls", "ja4"])
      hassh = nested_string(pf, ["ssh", "hassh"])
      recog_summary = extract_recog_summary(map_field(pf, "recog"))

      passive_os_family =
        nested_string(pf, ["os", "family"]) ||
          nested_string(os, ["passive_fingerprint", "family"]) ||
          nested_string(pf, ["tcp", "os_family"]) ||
          first_recog_os_family(recog_summary)

      passive_os_name =
        nested_string(pf, ["os", "name"]) ||
          nested_string(os, ["passive_fingerprint", "name"]) ||
          nested_string(pf, ["tcp", "os_name"])

      if protocols == [] and is_nil(ja4) and is_nil(hassh) and
           is_nil(passive_os_family) and is_nil(passive_os_name) do
        nil
      else
        %{
          partition_id:
            clean_string(field(record, :partition_id) || field(record, :partition)) || "default",
          device_uid: uid,
          ip: clean_string(field(record, :ip)),
          hostname: clean_string(field(record, :hostname)),
          tags: normalize_tags(field(record, :tags)),
          protocols: protocols,
          protocol_meta: extract_protocol_meta(dpi, metadata),
          ja4: ja4,
          hassh: hassh,
          passive_os_family: passive_os_family,
          passive_os_name: passive_os_name,
          recog_summary: recog_summary,
          source_agent_id: extract_source_agent_id(record, metadata, dpi, pf),
          interface: extract_interface(metadata, dpi, pf),
          observed_at:
            parse_datetime(field(record, :observed_at) || field(record, :last_seen_time))
        }
      end
    end
  end

  def extract_observation(_record), do: nil

  # -- Private: evaluation -----------------------------------------------------

  defp evaluate_observation(nil, observation, opts) do
    now = resolve_now(opts, observation)
    warmup_seconds = resolve_warmup_seconds(opts)
    warmup_until = DateTime.shift(now, second: warmup_seconds)

    attrs = %{
      partition_id: observation.partition_id,
      device_uid: observation.device_uid,
      observed_protocols:
        DevicePassiveBaseline.normalize_observed_protocols(observation.protocols),
      last_ja4: observation.ja4,
      last_hassh: observation.hassh,
      last_passive_os_family: observation.passive_os_family,
      last_passive_os_name: observation.passive_os_name,
      seeded_at: now,
      warmup_until: warmup_until,
      cooldowns: %{},
      last_seen_at: now
    }

    {:seed, attrs, []}
  end

  defp evaluate_observation(baseline, observation, opts) when is_map(baseline) do
    now = resolve_now(opts, observation)
    warmup_seconds = resolve_warmup_seconds(opts)
    cooldown_seconds = resolve_cooldown_seconds(opts)
    segment_policy = resolve_segment_policy(opts)
    rule_pack_version = resolve_rule_pack_version(opts)

    existing_protocols =
      baseline
      |> field(:observed_protocols)
      |> DevicePassiveBaseline.normalize_observed_protocols()

    merged_protocols =
      DevicePassiveBaseline.normalize_observed_protocols(
        existing_protocols ++ observation.protocols
      )

    seeded_at = parse_datetime_or_nil(field(baseline, :seeded_at))
    warmup_until = resolve_warmup_until(baseline, seeded_at, warmup_seconds)
    in_warmup? = not is_nil(warmup_until) and DateTime.before?(now, warmup_until)

    pruned_cooldowns = prune_cooldowns(map_field(baseline, :cooldowns), now)

    {events, next_cooldowns} =
      if in_warmup? do
        emit_telemetry(:event_suppressed, %{count: 1}, %{reason: :warmup})
        {[], pruned_cooldowns}
      else
        detect_changes(
          baseline,
          observation,
          existing_protocols,
          pruned_cooldowns,
          now,
          cooldown_seconds,
          segment_policy,
          rule_pack_version
        )
      end

    attrs = %{
      partition_id: observation.partition_id,
      device_uid: observation.device_uid,
      observed_protocols: merged_protocols,
      last_ja4: observation.ja4 || clean_string(field(baseline, :last_ja4)),
      last_hassh: observation.hassh || clean_string(field(baseline, :last_hassh)),
      last_passive_os_family:
        observation.passive_os_family || clean_string(field(baseline, :last_passive_os_family)),
      last_passive_os_name:
        observation.passive_os_name || clean_string(field(baseline, :last_passive_os_name)),
      seeded_at: seeded_at || now,
      warmup_until: warmup_until,
      cooldowns: bound_cooldowns(next_cooldowns),
      last_seen_at: now
    }

    {:update, attrs, events}
  end

  defp detect_changes(
         baseline,
         observation,
         existing_protocols,
         cooldowns,
         now,
         cooldown_seconds,
         segment_policy,
         rule_pack_version
       ) do
    existing_set = MapSet.new(existing_protocols)

    context = %{
      now: now,
      cooldown_seconds: cooldown_seconds,
      rule_pack_version: rule_pack_version
    }

    {events, cooldowns} =
      detect_new_protocols(observation, existing_set, cooldowns, [], context)

    {events, cooldowns} =
      detect_unexpected_protocols(observation, segment_policy, cooldowns, events, context)

    {events, cooldowns} =
      detect_fingerprint_changes(baseline, observation, cooldowns, events, context)

    {Enum.reverse(events), cooldowns}
  end

  defp detect_new_protocols(observation, existing_set, cooldowns, events, ctx) do
    new_protocols = Enum.reject(observation.protocols, &MapSet.member?(existing_set, &1))

    Enum.reduce(new_protocols, {events, cooldowns}, fn protocol, {ev_acc, cd_acc} ->
      cd_key = "new_protocol:#{protocol}"

      if Map.has_key?(cd_acc, cd_key) do
        emit_telemetry(:event_suppressed, %{count: 1}, %{
          reason: :cooldown,
          event_code: @event_new_protocol
        })

        {ev_acc, cd_acc}
      else
        event = build_new_protocol_event(observation, protocol, ctx)
        {[event | ev_acc], put_cooldown(cd_acc, cd_key, ctx.now, ctx.cooldown_seconds)}
      end
    end)
  end

  defp detect_unexpected_protocols(observation, segment_policy, cooldowns, events, ctx) do
    Enum.reduce(observation.protocols, {events, cooldowns}, fn protocol, {ev_acc, cd_acc} ->
      case unexpected_protocol_verdict(protocol, observation, segment_policy) do
        {:unexpected, entry, policy_reason} ->
          cd_key = "unexpected_protocol:#{protocol}"

          if Map.has_key?(cd_acc, cd_key) do
            emit_telemetry(:event_suppressed, %{count: 1}, %{
              reason: :cooldown,
              event_code: @event_unexpected_protocol
            })

            {ev_acc, cd_acc}
          else
            event = build_unexpected_protocol_event(observation, entry, policy_reason, ctx)
            {[event | ev_acc], put_cooldown(cd_acc, cd_key, ctx.now, ctx.cooldown_seconds)}
          end

        :ok ->
          {ev_acc, cd_acc}
      end
    end)
  end

  defp unexpected_protocol_verdict(protocol, observation, segment_policy) do
    cond do
      DpiProtocolCatalog.ot_ics?(protocol) ->
        case evaluate_segment_policy("ot_ics", observation, segment_policy) do
          {:disallowed, reason} -> {:unexpected, DpiProtocolCatalog.lookup(protocol), reason}
          {:allowed, _reason} -> :ok
        end

      DpiProtocolCatalog.sensitive_management?(protocol) ->
        case evaluate_segment_policy("management", observation, segment_policy) do
          {:disallowed, reason} -> {:unexpected, DpiProtocolCatalog.lookup(protocol), reason}
          {:allowed, _reason} -> :ok
        end

      true ->
        :ok
    end
  end

  defp detect_fingerprint_changes(baseline, observation, cooldowns, events, ctx) do
    checks = [
      {"ja4", clean_string(field(baseline, :last_ja4)), observation.ja4},
      {"hassh", clean_string(field(baseline, :last_hassh)), observation.hassh},
      {"passive_os_family", clean_string(field(baseline, :last_passive_os_family)),
       observation.passive_os_family},
      {"passive_os_name", clean_string(field(baseline, :last_passive_os_name)),
       observation.passive_os_name}
    ]

    Enum.reduce(checks, {events, cooldowns}, fn {kind, previous, current}, {ev_acc, cd_acc} ->
      if is_binary(previous) and is_binary(current) and previous != current do
        cd_key = "fingerprint_changed:#{kind}"

        if Map.has_key?(cd_acc, cd_key) do
          emit_telemetry(:event_suppressed, %{count: 1}, %{
            reason: :cooldown,
            event_code: @event_fingerprint_changed
          })

          {ev_acc, cd_acc}
        else
          event = build_fingerprint_changed_event(observation, kind, previous, current, ctx)
          {[event | ev_acc], put_cooldown(cd_acc, cd_key, ctx.now, ctx.cooldown_seconds)}
        end
      else
        {ev_acc, cd_acc}
      end
    end)
  end

  # -- Private: OCSF event builders --------------------------------------------

  defp build_new_protocol_event(observation, protocol, ctx) do
    entry = DpiProtocolCatalog.lookup(protocol)
    proto_meta = Map.get(observation.protocol_meta, protocol, %{})

    {severity_id, severity} =
      case entry.category do
        "ot_ics" -> {OCSF.severity_medium(), "Medium"}
        "management" -> {OCSF.severity_low(), "Low"}
        _ -> {OCSF.severity_low(), "Low"}
      end

    details =
      "new_protocol"
      |> base_change_details(@event_new_protocol, observation, ctx, proto_meta)
      |> Map.merge(%{
        "protocol" => entry.key,
        "category" => entry.category,
        "sensitivity" => entry.sensitivity
      })

    message =
      "New passive protocol #{entry.key} (#{entry.category}) observed on device #{observation.device_uid}"

    build_ocsf_event(
      @event_new_protocol,
      severity_id,
      severity,
      message,
      observation,
      details,
      ctx
    )
  end

  defp build_unexpected_protocol_event(observation, entry, policy_reason, ctx) do
    proto_meta = Map.get(observation.protocol_meta, entry.key, %{})

    {severity_id, severity} =
      if entry.category == "ot_ics" do
        {OCSF.severity_high(), "High"}
      else
        {OCSF.severity_medium(), "Medium"}
      end

    details =
      "unexpected_protocol"
      |> base_change_details(
        @event_unexpected_protocol,
        observation,
        ctx,
        proto_meta
      )
      |> Map.merge(%{
        "protocol" => entry.key,
        "category" => entry.category,
        "sensitivity" => entry.sensitivity,
        "segment_policy" => policy_reason
      })

    message =
      "Unexpected #{entry.category} protocol #{entry.key} observed on device #{observation.device_uid} (#{policy_reason})"

    build_ocsf_event(
      @event_unexpected_protocol,
      severity_id,
      severity,
      message,
      observation,
      details,
      ctx
    )
  end

  defp build_fingerprint_changed_event(observation, kind, previous, current, ctx) do
    details =
      "fingerprint_changed"
      |> base_change_details(@event_fingerprint_changed, observation, ctx, %{})
      |> Map.merge(%{
        "fingerprint_kind" => kind,
        "previous_value" => previous,
        "new_value" => current
      })
      |> maybe_put_non_empty("recog_summary", observation.recog_summary)

    message =
      "Passive fingerprint #{kind} changed on device #{observation.device_uid}"

    build_ocsf_event(
      @event_fingerprint_changed,
      OCSF.severity_medium(),
      "Medium",
      message,
      observation,
      details,
      ctx
    )
  end

  defp base_change_details(change_kind, event_code, observation, ctx, proto_meta) do
    %{
      "change_kind" => change_kind,
      "event_code" => event_code,
      "partition_id" => observation.partition_id,
      "observed_at" => DateTime.to_iso8601(ctx.now)
    }
    |> maybe_put(
      "source_agent_id",
      clean_string(proto_meta["source"]) || observation.source_agent_id
    )
    |> maybe_put(
      "interface",
      clean_string(proto_meta["interface"]) || observation.interface
    )
    |> maybe_put("rule_pack_version", ctx.rule_pack_version)
  end

  defp build_ocsf_event(event_code, severity_id, severity, message, observation, details, ctx) do
    iso_time = DateTime.to_iso8601(ctx.now)
    class_uid = OCSF.class_detection_finding()
    activity_id = OCSF.activity_finding_create()

    metadata =
      [product_name: "ServiceRadar", original_time: iso_time]
      |> OCSF.build_metadata()
      |> stringify_keys()
      |> Map.put("event_code", event_code)
      |> Map.put(
        "service_radar",
        maybe_put(
          %{
            "device_uid" => observation.device_uid,
            "partition_id" => observation.partition_id,
            "source" => @log_provider
          },
          "rule_pack_version",
          ctx.rule_pack_version
        )
      )

    device =
      %{"uid" => observation.device_uid}
      |> maybe_put("ip", observation.ip)
      |> maybe_put("hostname", observation.hostname)

    %{
      "id" => Ash.UUIDv7.generate(ctx.now),
      "time" => iso_time,
      "class_uid" => class_uid,
      "category_uid" => OCSF.category_findings(),
      "type_uid" => OCSF.type_uid(class_uid, activity_id),
      "activity_id" => activity_id,
      "activity_name" => OCSF.finding_activity_name(activity_id),
      "severity_id" => severity_id,
      "severity" => severity,
      "status_id" => OCSF.status_success(),
      "status" => OCSF.status_name(OCSF.status_success()),
      "status_code" => event_code,
      "log_name" => event_code,
      "log_provider" => @log_provider,
      "message" => message,
      "device" => device,
      "metadata" => metadata,
      "unmapped" => %{
        "passive_change" => PassiveVisibility.redact_map(details)
      }
    }
  end

  # -- Private: async dispatch & persistence -----------------------------------

  defp dispatch_observations([], _opts), do: :ok

  defp dispatch_observations(observations, opts) do
    case Process.whereis(@task_supervisor) do
      nil ->
        emit_telemetry(:task_dropped, %{count: length(observations)}, %{
          reason: :supervisor_not_running
        })

        :ok

      _pid ->
        case Task.Supervisor.start_child(@task_supervisor, fn ->
               process_batch(observations, opts)
             end) do
          {:ok, _pid} ->
            :ok

          {:error, :max_children} ->
            emit_telemetry(:task_dropped, %{count: length(observations)}, %{
              reason: :max_children
            })

            Logger.debug(
              "PassiveChangeDetector dropped #{length(observations)} observation(s): max_children reached"
            )

            :ok

          {:error, reason} ->
            emit_telemetry(:task_dropped, %{count: length(observations)}, %{reason: reason})

            Logger.warning("PassiveChangeDetector failed to start task: #{inspect(reason)}")

            :ok
        end
    end
  end

  defp process_observation(observation, actor, opts) do
    existing = fetch_baseline(observation.partition_id, observation.device_uid, actor)

    case evaluate_observation(existing, observation, opts) do
      {:seed, attrs, []} ->
        case seed_baseline(attrs, actor) do
          :ok ->
            emit_telemetry(:baseline_seeded, %{count: 1}, %{
              partition_id: observation.partition_id
            })

          {:error, reason} ->
            Logger.warning(
              "PassiveChangeDetector failed to seed baseline for #{observation.device_uid}: #{inspect(reason)}"
            )
        end

      {:update, attrs, events} ->
        case persist_update(existing, attrs, actor) do
          :ok ->
            publish_events(events, opts)

          {:error, reason} ->
            Logger.warning(
              "PassiveChangeDetector failed to update baseline for #{observation.device_uid}: #{inspect(reason)}"
            )
        end
    end
  rescue
    error ->
      Logger.warning(
        "PassiveChangeDetector failed processing #{observation.device_uid}: #{Exception.message(error)}"
      )

      :ok
  catch
    kind, reason ->
      Logger.warning(
        "PassiveChangeDetector exited processing #{observation.device_uid}: #{inspect({kind, reason})}"
      )

      :ok
  end

  defp fetch_baseline(partition_id, device_uid, actor) do
    DevicePassiveBaseline
    |> Ash.Query.for_read(
      :get_by_key,
      %{partition_id: partition_id, device_uid: device_uid},
      actor: actor
    )
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %DevicePassiveBaseline{} = baseline} -> baseline
      _ -> nil
    end
  end

  defp seed_baseline(attrs, actor) do
    DevicePassiveBaseline
    |> Ash.Changeset.for_create(:seed, attrs, actor: actor)
    |> Ash.create(actor: actor)
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp persist_update(%DevicePassiveBaseline{} = existing, attrs, actor) do
    update_attrs = Map.drop(attrs, [:partition_id, :device_uid])

    existing
    |> Ash.Changeset.for_update(:update_state, update_attrs, actor: actor)
    |> Ash.update(actor: actor)
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # -- Private: publishing -----------------------------------------------------

  defp resolve_publisher(opts) do
    case Keyword.fetch(opts, :publisher) do
      {:ok, fun} when is_function(fun, 3) ->
        fun

      _ ->
        Application.get_env(
          :serviceradar_core,
          :passive_visibility_event_publisher,
          &default_publish/3
        )
    end
  end

  defp default_publish(subject, body, publish_opts) do
    JetStreamPublish.publish(subject, body, publish_opts)
  end

  defp publish_one(event, publisher) do
    event_id = Map.get(event, "id")
    event_code = Map.get(event, "log_name")

    with {:ok, body} <- Jason.encode(event),
         :ok <- publisher.(@subject, body, msg_id: event_id) do
      emit_telemetry(:event_published, %{count: 1}, %{
        event_code: event_code,
        subject: @subject
      })

      :ok
    else
      {:error, reason} ->
        emit_telemetry(:publish_failed, %{count: 1}, %{
          event_code: event_code,
          reason: inspect(reason)
        })

        Logger.warning(
          "PassiveChangeDetector publish failed for #{event_code} (#{event_id}): #{inspect(reason)}"
        )

        :ok

      other ->
        emit_telemetry(:publish_failed, %{count: 1}, %{
          event_code: event_code,
          reason: inspect(other)
        })

        Logger.warning(
          "PassiveChangeDetector unexpected publish result for #{event_code} (#{event_id}): #{inspect(other)}"
        )

        :ok
    end
  rescue
    error ->
      event_code = Map.get(event, "log_name")

      emit_telemetry(:publish_failed, %{count: 1}, %{
        event_code: event_code,
        reason: Exception.message(error)
      })

      Logger.warning(
        "PassiveChangeDetector publisher raised for #{event_code}: #{Exception.message(error)}"
      )

      :ok
  catch
    kind, reason ->
      event_code = Map.get(event, "log_name")

      emit_telemetry(:publish_failed, %{count: 1}, %{
        event_code: event_code,
        reason: inspect({kind, reason})
      })

      Logger.warning(
        "PassiveChangeDetector publisher exited for #{event_code}: #{inspect({kind, reason})}"
      )

      :ok
  end

  # -- Private: cooldown helpers -----------------------------------------------

  defp resolve_warmup_until(baseline, seeded_at, warmup_seconds) do
    case parse_datetime_or_nil(field(baseline, :warmup_until)) do
      %DateTime{} = dt ->
        dt

      nil ->
        case seeded_at do
          %DateTime{} = dt -> DateTime.shift(dt, second: warmup_seconds)
          nil -> nil
        end
    end
  end

  defp prune_cooldowns(cooldowns, now) do
    Enum.reduce(cooldowns, %{}, fn {key, raw_ts}, acc ->
      with true <- is_binary(key),
           %DateTime{} = expires_at <- parse_datetime_or_nil(raw_ts),
           :gt <- DateTime.compare(expires_at, now) do
        Map.put(acc, key, DateTime.to_iso8601(expires_at))
      else
        _ -> acc
      end
    end)
  end

  defp put_cooldown(cooldowns, key, now, cooldown_seconds) do
    expires_at = DateTime.shift(now, second: cooldown_seconds)
    Map.put(cooldowns, key, DateTime.to_iso8601(expires_at))
  end

  defp bound_cooldowns(cooldowns) when map_size(cooldowns) <= @max_cooldown_entries, do: cooldowns

  defp bound_cooldowns(cooldowns) do
    cooldowns
    |> Enum.sort_by(
      fn {_key, iso} ->
        case DateTime.from_iso8601(iso) do
          {:ok, dt, _} -> DateTime.to_unix(dt, :microsecond)
          _ -> 0
        end
      end,
      :desc
    )
    |> Enum.take(@max_cooldown_entries)
    |> Map.new()
  end

  # -- Private: segment policy & CIDR matching ---------------------------------

  defp normalize_segment_policy(raw) when is_map(raw) do
    partitions =
      raw
      |> get_opt_map(:partitions)
      |> Map.new(fn {partition, rule} ->
        {to_string(partition), extract_allowed_categories(rule)}
      end)

    cidrs =
      raw
      |> get_opt_list(:cidrs)
      |> Enum.flat_map(&parse_cidr_rule/1)

    custom_tags =
      raw
      |> get_opt_map(:tags)
      |> Map.new(fn {tag_key, value_map} ->
        normalized_values =
          if is_map(value_map) do
            Map.new(value_map, fn {val, rule} ->
              {val |> to_string() |> String.trim() |> String.downcase(),
               extract_allowed_categories(rule)}
            end)
          else
            %{}
          end

        {tag_key |> to_string() |> String.trim() |> String.downcase(), normalized_values}
      end)

    tags =
      Map.merge(@default_tag_policy, custom_tags, fn _k, default_vals, custom_vals ->
        Map.merge(default_vals, custom_vals)
      end)

    default_disallowed =
      case Map.get(
             raw,
             :default_disallowed_categories,
             Map.get(raw, "default_disallowed_categories")
           ) do
        list when is_list(list) -> normalize_string_list(list)
        nil -> @default_disallowed_categories
        _ -> @default_disallowed_categories
      end

    %{
      partitions: partitions,
      cidrs: cidrs,
      tags: tags,
      default_disallowed_categories: default_disallowed
    }
  end

  defp normalize_segment_policy(_raw), do: normalize_segment_policy(%{})

  defp extract_allowed_categories(list) when is_list(list), do: normalize_string_list(list)

  defp extract_allowed_categories(rule) when is_map(rule) do
    rule
    |> Map.get(:allowed_categories, Map.get(rule, "allowed_categories", []))
    |> normalize_string_list()
  end

  defp extract_allowed_categories(_), do: []

  defp parse_cidr_rule({cidr_str, rule}) when is_binary(cidr_str) do
    case parse_cidr(cidr_str) do
      nil -> []
      parsed -> [{cidr_str, parsed, extract_allowed_categories(rule)}]
    end
  end

  defp parse_cidr_rule(%{"cidr" => cidr_str} = rule), do: parse_cidr_rule({cidr_str, rule})
  defp parse_cidr_rule(%{cidr: cidr_str} = rule), do: parse_cidr_rule({cidr_str, rule})
  defp parse_cidr_rule(_), do: []

  defp match_cidr_policy(nil, _cidrs), do: nil
  defp match_cidr_policy(_ip, []), do: nil

  defp match_cidr_policy(ip_str, cidrs) when is_binary(ip_str) do
    case ip_str |> String.trim() |> String.to_charlist() |> :inet.parse_address() do
      {:ok, addr} ->
        addr_bits = ip_bit_size(addr)
        addr_int = ip_to_int(addr)

        cidrs
        |> Enum.filter(fn {_cidr_str, {cidr_addr, prefix_len, cidr_int}, _allowed} ->
          ip_bit_size(cidr_addr) == addr_bits and
            cidr_contains?(addr_int, cidr_int, addr_bits, prefix_len)
        end)
        |> Enum.max_by(
          fn {_cidr_str, {_cidr_addr, prefix_len, _cidr_int}, _allowed} ->
            prefix_len
          end,
          fn -> nil end
        )
        |> case do
          {cidr_str, _parsed, allowed} -> {cidr_str, allowed}
          nil -> nil
        end

      {:error, _} ->
        nil
    end
  end

  defp parse_cidr(cidr_str) do
    with [addr_str, prefix_str] <- String.split(String.trim(cidr_str), "/", parts: 2),
         {prefix_len, ""} <- Integer.parse(prefix_str),
         {:ok, addr} <- addr_str |> String.trim() |> String.to_charlist() |> :inet.parse_address(),
         max_bits = ip_bit_size(addr),
         true <- prefix_len >= 0 and prefix_len <= max_bits do
      {addr, prefix_len, ip_to_int(addr)}
    else
      _ -> nil
    end
  end

  defp cidr_contains?(_addr_int, _cidr_int, _total_bits, 0), do: true

  defp cidr_contains?(addr_int, cidr_int, total_bits, prefix_len) do
    shift = total_bits - prefix_len
    Bitwise.bsr(addr_int, shift) == Bitwise.bsr(cidr_int, shift)
  end

  defp ip_bit_size({_, _, _, _}), do: 32
  defp ip_bit_size({_, _, _, _, _, _, _, _}), do: 128

  defp ip_to_int({a, b, c, d}) do
    Bitwise.bsl(a, 24) + Bitwise.bsl(b, 16) + Bitwise.bsl(c, 8) + d
  end

  defp ip_to_int({a, b, c, d, e, f, g, h}) do
    Bitwise.bsl(a, 112) + Bitwise.bsl(b, 96) + Bitwise.bsl(c, 80) + Bitwise.bsl(d, 64) +
      Bitwise.bsl(e, 48) + Bitwise.bsl(f, 32) + Bitwise.bsl(g, 16) + h
  end

  defp match_tag_policy(tags, _tag_policy) when map_size(tags) == 0, do: nil

  defp match_tag_policy(tags, tag_policy) do
    Enum.find_value(tag_policy, fn {tag_key, value_map} ->
      with val when is_binary(val) <- Map.get(tags, tag_key),
           {:ok, allowed} <- Map.fetch(value_map, val) do
        {tag_key, val, allowed}
      else
        _ -> nil
      end
    end)
  end

  defp verdict(true, reason), do: {:allowed, reason}
  defp verdict(false, reason), do: {:disallowed, reason}

  # -- Private: extraction & normalization -------------------------------------

  defp extract_observations(device_records, remap) do
    Enum.flat_map(device_records, fn record ->
      if is_map(record) do
        uid = field(record, :uid)
        final_uid = if is_binary(uid), do: Map.get(remap, uid, uid), else: uid
        remapped = Map.put(record, :uid, final_uid)

        case extract_observation(remapped) do
          nil -> []
          observation -> [observation]
        end
      else
        []
      end
    end)
  end

  defp extract_protocols(dpi) when map_size(dpi) == 0, do: []

  defp extract_protocols(dpi) do
    dpi
    |> Map.keys()
    |> DevicePassiveBaseline.normalize_observed_protocols()
  end

  defp extract_protocol_meta(dpi, metadata) do
    Enum.reduce(dpi, %{}, fn {raw_key, value}, acc ->
      with {:ok, key} <- DpiProtocolCatalog.normalize_key(raw_key),
           true <- is_map(value) do
        entry =
          %{}
          |> maybe_put("source", clean_string(value["source"] || metadata["dpi.source"]))
          |> maybe_put(
            "interface",
            clean_string(value["interface"] || metadata["dpi.interface"])
          )

        Map.put(acc, key, entry)
      else
        _ -> acc
      end
    end)
  end

  defp extract_recog_summary(recog) when map_size(recog) == 0, do: %{}

  defp extract_recog_summary(recog) do
    recog
    |> Enum.sort_by(fn {key, _val} -> to_string(key) end)
    |> Enum.take(@max_recog_summary_entries)
    |> Enum.reduce(%{}, fn {protocol, entry}, acc ->
      if is_map(entry) do
        summary =
          %{}
          |> maybe_put("product", clean_string(field(entry, :product)))
          |> maybe_put("version", clean_string(field(entry, :version)))
          |> maybe_put("os_family", clean_string(field(entry, :os_family)))

        if map_size(summary) > 0 do
          Map.put(acc, to_string(protocol), summary)
        else
          acc
        end
      else
        acc
      end
    end)
  end

  defp first_recog_os_family(recog_summary) when map_size(recog_summary) == 0, do: nil

  defp first_recog_os_family(recog_summary) do
    recog_summary
    |> Enum.sort_by(fn {protocol, _val} -> protocol end)
    |> Enum.find_value(fn {_protocol, summary} -> clean_string(summary["os_family"]) end)
  end

  defp extract_source_agent_id(record, metadata, dpi, pf) do
    clean_string(field(record, :agent_id)) ||
      clean_string(metadata["agent_id"]) ||
      clean_string(metadata["dpi.source"]) ||
      clean_string(metadata["passive_fingerprint.source"]) ||
      first_nested_string(dpi, "source") ||
      first_nested_string(pf, "source")
  end

  defp extract_interface(metadata, dpi, pf) do
    clean_string(metadata["dpi.interface"]) ||
      clean_string(metadata["passive_fingerprint.interface"]) ||
      first_nested_string(dpi, "interface") ||
      first_nested_string(pf, "interface")
  end

  defp first_nested_string(map, key) when is_map(map) do
    Enum.find_value(map, fn
      {_k, v} when is_map(v) -> clean_string(Map.get(v, key))
      _ -> nil
    end)
  end

  defp normalize_tags(tags) when is_map(tags) do
    Map.new(tags, fn {k, v} ->
      {k |> to_string() |> String.trim() |> String.downcase(),
       v |> to_string() |> String.trim() |> String.downcase()}
    end)
  end

  defp normalize_tags(_tags), do: %{}

  defp normalize_string_list(list) when is_list(list) do
    list
    |> Enum.map(&(&1 |> to_string() |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_string_list(_), do: []

  defp resolve_now(opts, observation) do
    case Keyword.fetch(opts, :now) do
      {:ok, %DateTime{} = dt} -> dt
      _ -> observation.observed_at
    end
  end

  defp resolve_warmup_seconds(opts) do
    value =
      Keyword.get_lazy(opts, :warmup_seconds, fn ->
        Application.get_env(
          :serviceradar_core,
          :passive_change_detector_warmup_seconds,
          @default_warmup_seconds
        )
      end)

    if is_integer(value) and value >= 0, do: value, else: @default_warmup_seconds
  end

  defp resolve_cooldown_seconds(opts) do
    value =
      Keyword.get_lazy(opts, :cooldown_seconds, fn ->
        Application.get_env(
          :serviceradar_core,
          :passive_change_detector_cooldown_seconds,
          @default_cooldown_seconds
        )
      end)

    if is_integer(value) and value >= 0, do: value, else: @default_cooldown_seconds
  end

  defp resolve_segment_policy(opts) do
    Keyword.get_lazy(opts, :segment_policy, fn ->
      Application.get_env(:serviceradar_core, :passive_segment_policy, %{})
    end)
  end

  defp resolve_rule_pack_version(opts) do
    case Keyword.fetch(opts, :rule_pack_version) do
      {:ok, version} ->
        clean_string(version)

      :error ->
        case DeviceEnrichmentRules.rule_pack_info() do
          %{pack_version: version} -> clean_string(version)
          _ -> nil
        end
    end
  end

  defp emit_telemetry(event, measurements, metadata) do
    :telemetry.execute(
      [:serviceradar, :inventory, :passive_change_detector, event],
      measurements,
      metadata
    )
  end

  defp field(map, key) when is_map(map) and is_atom(key) do
    Map.get(map, key, Map.get(map, Atom.to_string(key)))
  end

  defp field(map, key) when is_map(map), do: Map.get(map, key)
  defp field(_map, _key), do: nil

  defp map_field(map, key) do
    case field(map, key) do
      value when is_map(value) -> value
      _ -> %{}
    end
  end

  defp get_opt_map(map, key) do
    case Map.get(map, key, Map.get(map, Atom.to_string(key))) do
      value when is_map(value) -> value
      _ -> %{}
    end
  end

  defp get_opt_list(map, key) do
    case Map.get(map, key, Map.get(map, Atom.to_string(key))) do
      value when is_list(value) -> value
      value when is_map(value) -> Map.to_list(value)
      _ -> []
    end
  end

  defp nested_string(map, keys) do
    keys
    |> Enum.reduce(map, fn key, acc ->
      if is_map(acc) do
        Map.get(acc, key)
      end
    end)
    |> clean_string()
  end

  defp clean_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp clean_string(_value), do: nil

  defp parse_datetime(%DateTime{} = dt), do: dt

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _ -> DateTime.utc_now()
    end
  end

  defp parse_datetime(_value), do: DateTime.utc_now()

  defp parse_datetime_or_nil(%DateTime{} = dt), do: dt

  defp parse_datetime_or_nil(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_datetime_or_nil(_value), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_non_empty(map, _key, value) when value == %{} or value == [], do: map
  defp maybe_put_non_empty(map, key, value), do: Map.put(map, key, value)

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), stringify_keys(v)} end)
  end

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(value), do: value
end
