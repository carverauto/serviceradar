defmodule ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner do
  @moduledoc """
  Block-leased core state owner for `STATE_FAMILY_TRIVY_REPORT`.

  Enforces the exact Trivy commit ordering invariant from Task 0.6 and
  `ServiceRadar.EventWriter.Processors.TrivyReports`:

    1. Upsert `trivy_reports` / `trivy_findings` **without** advancing
       `last_promoted_digest`.
    2. Compute the transition (`:new`, `:changed`, `:resolved`, or `:none`) from
       `promoted_digest = "s<severity_id>:n<finding_count>"` when `severity_id >= 4`
       else `nil`. If a transition exists, publish it to `events.trivy.transition`
       and wait for PubAck.
    3. For Critical (`severity_id >= 5`) transitions, create a priority `Alert`
       via `ServiceRadar.Monitoring.AlertGenerator.from_event/2`.
    4. Advance `last_promoted_digest` **ONLY AFTER** steps 2 and 3 both succeed.

  If publishing the transition event or creating the Critical alert fails,
  `last_promoted_digest` is left untouched so the next delivery recomputes and
  retries the exact same transition.
  """

  alias ServiceRadar.EventWriter.OCSF
  alias ServiceRadar.EventWriter.Processors.TrivyReports
  alias ServiceRadar.Monitoring.AlertGenerator
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner.ReportRows

  @transition_subject "events.trivy.transition"
  @high_severity_id 4
  @critical_severity_id 5

  @type transition_kind :: :new | :changed | :resolved | :none

  @doc "Returns the JetStream subject for Trivy transition events."
  @spec transition_subject() :: String.t()
  def transition_subject, do: @transition_subject

  @doc """
  Computes `promoted_digest = "s<sev>:n<count>"` when `severity_id >= 4`, else `nil`.
  """
  @spec promoted_digest(integer(), non_neg_integer()) :: String.t() | nil
  def promoted_digest(severity_id, finding_count)
      when is_integer(severity_id) and is_integer(finding_count) and finding_count >= 0 do
    if severity_id >= @high_severity_id, do: "s#{severity_id}:n#{finding_count}"
  end

  @doc "Classifies the state transition between previous and next promoted digests."
  @spec transition_kind(String.t() | nil, String.t() | nil) :: transition_kind()
  def transition_kind(digest, digest), do: :none
  def transition_kind(nil, _next), do: :new
  def transition_kind(_prev, nil), do: :resolved
  def transition_kind(_prev, _next), do: :changed

  @doc """
  Deterministic RFC 9562 UUIDv7 transition event ID derived from the observed
  timestamp in `observed_at_iso8601` and the SHA-256 of the transition identity.
  """
  @spec transition_event_id(String.t(), String.t() | nil, String.t()) :: String.t()
  def transition_event_id(report_key, digest, observed_at_iso8601)
      when is_binary(report_key) and is_binary(observed_at_iso8601) do
    ts_ms = iso8601_to_ts_ms(observed_at_iso8601)
    source = "#{report_key}:trivy:transition:#{digest || "resolved"}:#{observed_at_iso8601}"

    <<_high4::4, rand_a::12, _top2::2, rand_b::62, _rest::bitstring>> =
      :crypto.hash(:sha256, source)

    format_uuid(<<ts_ms::48-big, 7::4, rand_a::12, 2::2, rand_b::62>>)
  end

  @doc """
  Applies a `TrivyReportInput` payload while strictly preserving the 4-step
  commit ordering invariant.

  ## Options

    * `:upsert_report_fn` - `fn payload, next_digest -> {:ok, %{previous_promoted_digest: prev}} | {:error, reason} end`
    * `:publish_transition_fn` - `fn subject, event -> :ok | {:ok, :puback} | {:error, reason} end`
    * `:create_alert_fn` - `fn event, opts -> {:ok, alert} | {:ok, :skipped} | {:error, reason} end`
      (defaults to `&ServiceRadar.Monitoring.AlertGenerator.from_event/2`)
    * `:advance_digest_fn` - `fn report_key, next_digest -> :ok | {:error, reason} end`
  """
  @spec apply(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def apply(payload, opts \\ []) when is_map(payload) do
    upsert_report_fn = Keyword.get(opts, :upsert_report_fn, &default_upsert_report/2)
    subject = get_in(opts, [:envelope, :source_subject])

    publish_transition_fn =
      Keyword.get(opts, :publish_transition_fn, &default_publish_transition/2)

    advance_digest_fn = Keyword.get(opts, :advance_digest_fn, &default_advance_digest/2)

    with {:ok, report_key} <- fetch_required_string(payload, :report_key),
         {:ok, _} <- fetch_required_string(payload, :observation_id),
         severity_id = get_field(payload, :severity_id) || 0,
         finding_count = get_field(payload, :finding_count) || 0,
         next_digest = promoted_digest(severity_id, finding_count),
         # Step 1: upsert report/findings WITHOUT advancing last_promoted_digest.
         {:ok, %{previous_promoted_digest: prev_digest}} <-
           upsert_report_fn.(payload, next_digest) do
      kind = transition_kind(prev_digest, next_digest)

      if kind == :none do
        {:ok,
         %{
           report_key: report_key,
           transition: :none,
           previous_promoted_digest: prev_digest,
           promoted_digest: next_digest,
           digest_advanced?: false,
           alert_created?: false
         }}
      else
        event =
          build_transition_event(payload, report_key, kind, prev_digest, next_digest, subject)

        # Step 2: publish transition event and wait for PubAck.
        with :ok <- publish_with_ack(publish_transition_fn, @transition_subject, event),
             # Step 3: create priority Alert for Critical (sev >= 5) transitions.
             {:ok, alert_created?} <-
               maybe_create_critical_alert(opts, severity_id, event, payload),
             # Step 4: advance last_promoted_digest ONLY AFTER steps 2 and 3 succeed.
             :ok <- advance_digest_fn.(report_key, next_digest) do
          {:ok,
           %{
             report_key: report_key,
             transition: kind,
             transition_event_id: event.id,
             previous_promoted_digest: prev_digest,
             promoted_digest: next_digest,
             digest_advanced?: true,
             alert_created?: alert_created?
           }}
        end
      end
    end
  end

  defp publish_with_ack(publish_fn, subject, event) do
    case publish_fn.(subject, event) do
      :ok -> :ok
      {:ok, _ack} -> :ok
      {:error, reason} -> {:error, {:transition_publish_failed, reason}}
    end
  end

  defp maybe_create_critical_alert(options, severity_id, event, payload)
       when severity_id >= @critical_severity_id do
    target =
      non_empty_or_nil(get_field(payload, :resource_name)) ||
        non_empty_or_nil(get_field(payload, :report_key)) ||
        "resource"

    report_kind = non_empty_or_nil(get_field(payload, :report_kind)) || "Report"
    severity_label = non_empty_or_nil(get_field(payload, :max_severity)) || "Critical"

    alert = %{
      "title" => "Trivy #{severity_label}: #{report_kind} on #{target}",
      "description" => event.message
    }

    creator = Keyword.get(options, :create_alert_fn, &AlertGenerator.from_event/2)
    hint = get_field(payload, :device_uid)

    case ServiceRadar.TelemetryWriter.StateOwners.PromotionAlertOwner.create_once(event.id, hint, options, fn uid ->
           creator.(event, device_uid: uid, alert: alert, return_notifications?: true)
         end) do
      {:ok, outcome, _} -> {:ok, outcome == :created}
      {:error, {:alert_creation_failed, reason}} -> {:error, {:critical_alert_failed, reason}}
      {:error, reason} -> {:error, {:critical_alert_failed, reason}}
    end
  end

  defp maybe_create_critical_alert(_options, _severity_id, _event, _payload) do
    {:ok, false}
  end

  @doc """
  Builds the OCSF finding event for a Trivy transition.

  The base row comes from `TrivyReports.parse_message/1` on the raw report, so
  it carries every OCSF field the legacy processor wrote (`class_uid`,
  `category_uid`, `activity_id`, `type_uid`, `severity_id`, `status_id`, `time`,
  `metadata`, `device`, `observables`, ...). The transition overrides the id,
  activity, type, message and `metadata.service_radar` transition fields exactly
  as the legacy transition rows did. `:id` is a canonical UUID string.
  """
  @spec build_transition_event(
          map(),
          String.t(),
          transition_kind(),
          String.t() | nil,
          String.t() | nil,
          String.t() | nil
        ) ::
          map()
  def build_transition_event(payload, report_key, kind, prev_digest, next_digest, subject \\ nil) do
    base = base_event_row(payload, report_key, subject)
    activity_id = transition_activity(kind)
    time = base.time

    service_radar =
      base.metadata
      |> Map.get("service_radar", %{})
      |> Map.merge(%{
        "source_log_id" => ReportRows.log_uuid(get_field(payload, :observation_id), ns_to_datetime(get_field(payload, :observed_at_ns))),
        "transition" => Atom.to_string(kind),
        "promoted_digest" => next_digest,
        "previous_promoted_digest" => prev_digest
      })

    metadata =
      base.metadata
      |> Map.put("service_radar", service_radar)
      |> Map.merge(%{
        "report_key" => report_key,
        "report_kind" => non_empty_or_nil(get_field(payload, :report_kind)) || "TrivyReport",
        "resource" => non_empty_or_nil(get_field(payload, :resource_name)) || report_key
      })

    %{
      base
      | id: transition_event_id(report_key, next_digest, DateTime.to_iso8601(time)),
        activity_id: activity_id,
        activity_name: OCSF.finding_activity_name(activity_id),
        type_uid: OCSF.type_uid(base.class_uid, activity_id),
        message: transition_message(kind, base.message),
        metadata: metadata
    }
  end

  defp base_event_row(payload, report_key, subject) do
    message = %{
      data: get_field(payload, :report_json),
      metadata: %{subject: non_empty_or_nil(subject) || "trivy.report"}
    }

    case is_binary(message.data) && TrivyReports.parse_message(message) do
      %{} = row -> Map.put(row, :id, report_key)
      _ -> minimal_event_row(payload, report_key)
    end
  end

  defp minimal_event_row(payload, report_key) do
    severity_id = get_field(payload, :severity_id) || 0
    class_uid = OCSF.class_vulnerability_finding()
    report_kind = non_empty_or_nil(get_field(payload, :report_kind)) || "TrivyReport"
    resource = non_empty_or_nil(get_field(payload, :resource_name)) || report_key
    count = get_field(payload, :finding_count) || 0

    %{
      id: report_key,
      time: ns_to_datetime(get_field(payload, :observed_at_ns)),
      class_uid: class_uid,
      category_uid: OCSF.category_findings(),
      type_uid: OCSF.type_uid(class_uid, OCSF.activity_finding_create()),
      activity_id: OCSF.activity_finding_create(),
      activity_name: OCSF.finding_activity_name(OCSF.activity_finding_create()),
      severity_id: severity_id,
      severity: OCSF.severity_name(severity_id),
      status_id: if(count == 0, do: OCSF.status_success(), else: OCSF.status_failure()),
      status: OCSF.status_name(if(count == 0, do: 1, else: 2)),
      message:
        "#{report_kind} for #{resource}: #{count} findings (#{OCSF.severity_name(severity_id)})",
      log_name: "trivy.report",
      log_provider: "trivy",
      log_version: "1.0",
      device: device_map(get_field(payload, :device_uid)),
      metadata: %{
        "cluster_id" => non_empty_or_nil(get_field(payload, :cluster_id)),
        "namespace" => non_empty_or_nil(get_field(payload, :namespace)),
        "service_radar" => %{"source_type" => "trivy", "promotion" => "trivy_priority_auto"}
      },
      unmapped: %{}
    }
  end

  defp device_map(uid) do
    case non_empty_or_nil(uid) do
      nil -> %{}
      value -> %{"uid" => value}
    end
  end

  defp transition_activity(:new), do: OCSF.activity_finding_create()
  defp transition_activity(:changed), do: OCSF.activity_finding_update()
  defp transition_activity(:resolved), do: OCSF.activity_finding_close()

  defp transition_message(:resolved, message), do: "Resolved below High: #{message}"
  defp transition_message(_kind, message), do: message

  defp default_upsert_report(payload, _next_digest) do
    case ReportRows.upsert(payload) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, {:trivy_report_upsert_failed, reason}}
    end
  rescue
    error -> {:error, {:trivy_report_upsert_failed, Exception.message(error)}}
  end

  defp default_publish_transition(subject, event) do
    with {:ok, payload} <- Jason.encode(event) do
      opts = if is_binary(event[:id]), do: [msg_id: event.id], else: []
      JetStreamPublish.publish(subject, payload, opts)
    end
  end

  defp default_advance_digest(report_key, next_digest) do
    with {:ok, uuid} <- Ecto.UUID.dump(report_key),
         {:ok, %{num_rows: 1}} <-
           ServiceRadar.Repo.query(
             "UPDATE platform.trivy_reports SET last_promoted_digest = $2 WHERE event_uuid = $1",
             [uuid, next_digest]
           ) do
      :ok
    else
      :error -> {:error, {:digest_advance_failed, {:invalid_report_key, report_key}}}
      {:ok, %{num_rows: 0}} -> {:error, {:digest_advance_failed, :report_not_found}}
      {:error, reason} -> {:error, {:digest_advance_failed, reason}}
    end
  end

  defp fetch_required_string(map, key) do
    case get_field(map, key) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, {:missing_required_field, key}}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, {:missing_required_field, key}}
    end
  end

  defp get_field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp non_empty_or_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty_or_nil(_), do: nil

  defp ns_to_datetime(ns) when is_integer(ns) and ns > 0 do
    DateTime.from_unix!(ns, :nanosecond)
  end

  defp ns_to_datetime(_), do: DateTime.utc_now()

  defp iso8601_to_ts_ms(iso8601) do
    case DateTime.from_iso8601(iso8601) do
      {:ok, dt, _offset} -> dt |> DateTime.to_unix(:millisecond) |> clamp_ts_ms()
      _ -> 0
    end
  end

  defp clamp_ts_ms(ts) when ts < 0, do: 0
  defp clamp_ts_ms(ts) when ts > 0xFFFF_FFFF_FFFF, do: 0xFFFF_FFFF_FFFF
  defp clamp_ts_ms(ts), do: ts

  defp format_uuid(
         <<a::binary-size(4), b::binary-size(2), c::binary-size(2), d::binary-size(2),
           e::binary-size(6)>>
       ) do
    Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))
  end
end
