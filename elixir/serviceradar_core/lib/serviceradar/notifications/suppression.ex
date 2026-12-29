defmodule ServiceRadar.Notifications.Suppression do
  @moduledoc """
  Decides whether one candidate notification dispatch may leave the building,
  and if not, which enumerated reason explains it (design D5).

  This module is a **pure function over plain maps**. It performs no Ash reads,
  no Ecto queries, no `Repo` access, holds no process state, and never calls
  `DateTime.utc_now/0`: the evaluation instant is `context.now` and is supplied
  by the caller. The caller loads everything from the database, calls
  `evaluate/1`, and persists the result. That split - decide, then persist - is
  what makes the hardest semantics in the notification platform testable with
  `async: true` and no database.

  ## Re-evaluation at every dispatch is the rule

  Design D5 property 1: suppression is re-run immediately before **every**
  dispatch attempt - every escalation step, every policy repeat, every retry,
  and every failover hop - and is never evaluated once at routing time and
  cached. Nothing here caches, memoises, or reads a clock, so calling
  `evaluate/1` again fifteen minutes later with a freshly loaded context is both
  safe and required. An alert routed while its device was in service and
  escalated after the device was marked out of service MUST come back
  `{:suppress, :device_out_of_service, _}` on the later call, and it does,
  because the answer is a function of the arguments alone.

  ## Precedence: first match wins, so the order is the operator's answer

  A withheld dispatch records exactly one `suppression_reason` on its
  `NotificationDelivery` row, and that single value is what an operator reads
  when they ask "why was I not paged?". The order below is therefore fixed,
  documented, and part of the contract rather than an accident of how the
  conditionals happened to nest.

  It runs outward from the subject of the alert, through deliberate operator
  statements, through route configuration and cadence, to per-channel mechanics,
  and ends with "nothing was configured at all". Ties are broken toward the
  explanation that ends the investigation with the least further digging.

  | # | Reason | Why it sits here |
  | --- | --- | --- |
  | 1 | `:device_out_of_service` | A statement about the alert's subject, not about notification configuration. It withholds every notification for that device, from every route, channel, and step, until someone puts the device back in service. Reported first because an operator who reads any lower reason would go fix that instead - cancel the silence, widen the schedule - and still not be paged. |
  | 2 | `:silence` | A deliberate, time-bounded, individually attributed act with a required comment. "Alice silenced this until 14:00 while migrating the core switch" ends the investigation; standing configuration does not. |
  | 3 | `:schedule` | Standing route configuration. Broad and durable, but nobody decided it *for this incident*. |
  | 4 | `:snoozed` | A per-alert deferral. Below silence and schedule because it is the narrowest and most transient of the three deliberate mutes; if a silence also covers the alert, the silence outlives the snooze and is the durable cause. |
  | 5 | `:throttled` | Cadence, owned by the rule (`cooldown_seconds`) and only ever narrowed by the route (`throttle_seconds`). It says "you were paged recently", which is only interesting once nobody has muted the alert outright. Applies only to incident pages (`:fire`, `:renotify`, `:escalate`), never to `:resolve` close-outs. |
  | 6 | `:acknowledged` | A human already owns the incident, so an `:if_unacknowledged` rung of the ladder has nothing left to do. |
  | 7 | `:channel_disabled` | Mechanical and per-channel: the same dispatch to a sibling channel in the same fan-out set may go out normally. |
  | 8 | `:dependency` | RESERVED. Never returned by this change; see below. |
  | 9 | `:no_matching_route` | The residual. Last because every route-scoped reason above is vacuous when no route matched, while the alert-scoped ones are not: "the device is out of service" is a better answer than "you never wrote a route" for a device nobody wants paged about. |

  `precedence/0` returns that order as data, and `evaluate/1` walks it, so the
  documentation and the implementation cannot drift.

  ## `:device_out_of_service` is defence in depth, on purpose

  `openspec/changes/add-device-active-lifecycle` owns suppressing device-scoped
  event and alert **generation** for inactive devices, and this module does not
  duplicate that. Alerts can bypass the stateful engine, and a device can
  leave service after alert creation. Re-check its activity before routing
  even if the creator already checked it.

  ## `:snoozed` is derived, never a state

  `ServiceRadar.Monitoring.Alert` deliberately has no `:snoozed` status. The
  state machine's `state_attribute` is `:status` with
  pending/acknowledged/resolved/escalated/suppressed, and `update :snooze`
  only writes a `snooze_until` timestamp. "Snoozed" is therefore the derived
  condition `status in [:pending, :escalated] and snooze_until > now`, which is
  what `snoozed?/2` computes and what keeps snooze expiry a pure timestamp
  comparison with no transition to schedule.

  ## `:acknowledged` keys on `status`, never on `acknowledged_at`

  `update :reopen` clears `resolved_at`, `resolved_by`, and `suppressed_until`
  but does **not** clear `acknowledged_at`, and `transition :escalate` moves an
  acknowledged alert to `:escalated` while leaving `acknowledged_at` populated.
  Treating a non-nil `acknowledged_at` as "acknowledged" would therefore silence
  a reopened or escalated alert forever. The predicate is `status ==
  :acknowledged` and nothing else.

  ## Schedules: correct in UTC, explicit everywhere else

  `serviceradar_core` ships **no IANA time zone database** - there is no
  `tzdata` (or equivalent) dependency, so Elixir falls back to
  `Calendar.UTCOnlyTimeZoneDatabase` and `DateTime.shift_zone/2` fails for every
  zone that is not UTC. A schedule whose `timezone` is `America/New_York`
  therefore **cannot** be evaluated today.

  That is exactly the failure that must not be silent. A schedule that cannot be
  evaluated and is treated as "outside the window" suppresses every dispatch on
  every route that references it, reads as correctly configured, and produces
  precisely the pager silence design D5 exists to eliminate. So:

    * `schedule_active?/2` returns `{:error, {:unsupported_timezone, zone}}` -
      an explicit, typed, matchable error. Configuration and UI layers SHOULD
      call it at save time and refuse the schedule while the operator is looking
      at it.
    * `evaluate/1` treats **any** unevaluable schedule as active and returns
      `:allow`. Suppression never happens on ignorance. A false page is a
      nuisance; a false suppression is an outage nobody hears about.

  The same fail-open rule covers a schedule with no windows, a malformed window
  entry, and an unknown `mode`. When a real time zone database is configured
  later, `schedule_active?/2` starts resolving non-UTC zones correctly - across
  daylight-saving transitions included - with no change here, because the zone
  shift is delegated to `DateTime.shift_zone/2`.

  ## `:dependency` is reserved and never returned

  Topology-driven parent suppression ("do not page for fifty devices behind one
  downed switch") is a follow-on. The reason is in `precedence/0` and in the
  `NotificationDelivery.suppression_reason` enum so the later change needs no
  schema migration, and `evaluate/1` provably never emits it.

  ## What this module does not decide

  It does not evaluate `MatchExpression` documents. Matcher evaluation is one
  shared evaluator over the one shared grammar (see
  `ServiceRadar.Notifications.MatchExpression`); a second implementation here
  would have to be kept in semantic parity by hand, and a silence that quietly
  stops matching the route that created it is the exact failure that grammar was
  unified to prevent. Silence matchers are evaluated by calling
  `ServiceRadar.Notifications.MatchExpression.Evaluator.evaluate/3` - the one
  evaluator that `ServiceRadar.Notifications.Router` also calls - against the
  subject `%{"alert" => alert}`, or against `context.match_subject` when the
  caller has already assembled a richer one. A caller that pre-narrowed its
  silence list may override with `:silence_matcher`.

  The state and window halves are re-checked here regardless of how the list was
  narrowed, because the candidates may have been loaded at routing time and this
  evaluation may be happening minutes later.

  A matcher document that fails to evaluate does **not** match, so a broken
  silence stops muting rather than muting everything - the same
  never-suppress-on-ignorance rule the schedule check follows.

  It also does not decide retry, failover, escalation ladder advancement, or
  rendering. `ServiceRadar.Notifications.Escalation` owns the ladder.

  ## Context

  A plain map with atom keys. Values may be Ash structs or plain maps - every
  read goes through `Map.fetch/2`, so both work, which is what lets the tests
  run without a database while production passes loaded resources straight
  through.

    * `:now` - **required** `DateTime`. The evaluation instant.
    * `:alert` - the alert (`:id`, `:status`, `:snooze_until`, `:device_uid`).
    * `:device` - the subject device (`:is_active`). `nil` when the alert has no
      device subject **or** the device could not be loaded; both fail open.
    * `:route` - the matched route, or `nil` to mean *no enabled route matched*,
      which is what produces `:no_matching_route`.
    * `:schedule` - the route's schedule, or `nil`.
    * `:schedule_local_datetime` - optional wall-clock time already resolved in
      the schedule's IANA zone by the impure dispatcher. Supplying it keeps this
      decision core pure while allowing production to use PostgreSQL's IANA
      database.
    * `:silences` - list of candidate silences (`:id`, `:state`, `:starts_at`,
      `:ends_at`, `:matchers`).
    * `:match_subject` - the subject silence matchers are evaluated against.
      Defaults to `%{"alert" => alert}`, the routing subject shape.
    * `:silence_matcher` - optional `(matchers, subject -> boolean)` replacing
      the shared evaluator, for a caller that already narrowed its silence list.
    * `:channel` - the destination channel (`:id`, `:enabled`,
      `:execution_route`), or `nil` for a decision taken before a channel is
      chosen.
    * `:provider` - the channel's provider (`:status`). Falls back to
      `channel.provider`.
    * `:step` - the escalation step (`:step_number`, `:condition`). Absent means
      `:if_unacknowledged`, the resource default and the safe one.
    * `:policy` - the escalation policy (`:id`).
    * `:throttle` - `%{last_dispatch_at:, throttle_seconds:, cooldown_seconds:}`.
      When absent it is assembled from `context.last_dispatch_at`,
      `route.throttle_seconds`, and `rule.cooldown_seconds`.
    * `:rule` - the stateful alert rule (`:cooldown_seconds`).
    * `:last_dispatch_at` - when this dedupe key last produced a dispatch.
    * `:lifecycle_reason` - `:fire`, `:renotify`, `:escalate`, or `:resolve`.
      `:resolve` close-outs are exempt from `:throttled` cadence suppression.
    * `:dedupe_key`, `:alert_snapshot` - carried through to
      `to_delivery_attributes/2`; never inspected by a decision.

  See `openspec/changes/add-notification-platform/design.md` (D5) and the
  "Suppression is an enumerated, auditable decision", "Device out-of-service
  suppression at the notification layer", "Suppression is re-evaluated at every
  dispatch", and "Notification schedules" requirements.
  """

  alias ServiceRadar.Notifications.Suppression.Checks

  @reasons [
    :device_out_of_service,
    :silence,
    :schedule,
    :snoozed,
    :throttled,
    :acknowledged,
    :channel_disabled,
    :dependency,
    :no_matching_route
  ]

  # The order IS the precedence. See the moduledoc table for why each reason
  # sits where it does; `evaluate/1` walks this list and halts on the first
  # match, so the table and the behaviour cannot diverge.
  @precedence @reasons

  @type reason ::
          :device_out_of_service
          | :silence
          | :schedule
          | :snoozed
          | :throttled
          | :acknowledged
          | :channel_disabled
          | :dependency
          | :no_matching_route

  @type detail :: %{optional(atom()) => term()}
  @type outcome :: :allow | {:suppress, reason(), detail()}
  @type context :: %{optional(atom()) => term()}

  @type schedule_error ::
          {:unsupported_timezone, String.t()}
          | {:invalid_window, non_neg_integer(), String.t()}
          | {:invalid_mode, term()}
          | :no_windows

  @doc """
  The closed suppression reason vocabulary, in precedence order.

  Identical to `precedence/0`; both are exposed because callers ask two
  different questions - "what values may `suppression_reason` take?" and "in
  what order are they decided?" - and the answer happens to be one list.
  """
  @spec reasons() :: [reason()]
  def reasons, do: @reasons

  @doc """
  The evaluation order. The first reason that matches is the one recorded.
  """
  @spec precedence() :: [reason()]
  def precedence, do: @precedence

  @doc """
  Reasons this change may emit. `:dependency` is reserved and excluded.
  """
  @spec emittable_reasons() :: [reason()]
  def emittable_reasons, do: @reasons -- [:dependency]

  @doc """
  Evaluates one candidate dispatch.

  Returns `:allow`, or `{:suppress, reason, detail}` where `reason` is the
  first entry of `precedence/0` that matched and `detail` carries the specifics
  an operator needs. Requires `context.now`; a context without it raises, rather
  than quietly substituting the wall clock and making the decision
  irreproducible.
  """
  @spec evaluate(context()) :: outcome()
  def evaluate(context) when is_map(context) do
    _now = Checks.fetch_now!(context)

    Enum.reduce_while(@precedence, :allow, fn reason, :allow ->
      case Checks.check(reason, context) do
        :allow -> {:cont, :allow}
        {:suppress, detail} -> {:halt, {:suppress, reason, detail}}
      end
    end)
  end

  @doc """
  True when the alert is in the derived "snoozed" condition.

  `status in [:pending, :escalated] and snooze_until > now`. Shared with
  `ServiceRadar.Notifications.Escalation` so the two modules cannot drift.
  """
  @spec snoozed?(map() | nil, DateTime.t()) :: boolean()
  defdelegate snoozed?(alert, now), to: Checks

  @doc """
  True when the alert has been acknowledged.

  Keys on `status == :acknowledged` only. See the moduledoc for why
  `acknowledged_at` is not consulted.
  """
  @spec acknowledged?(map() | nil) :: boolean()
  defdelegate acknowledged?(alert), to: Checks

  @doc """
  True when the alert's subject device is marked out of service.
  """
  @spec device_out_of_service?(map() | nil) :: boolean()
  defdelegate device_out_of_service?(device), to: Checks

  @doc """
  Whether a schedule is inside its effective active period at `now`.

  Returns `{:ok, boolean}`, or `{:error, reason}` when the schedule cannot be
  evaluated at all. Callers that validate configuration SHOULD treat an error as
  a hard failure at save time; `evaluate/1` treats it as active, because a
  schedule nobody can evaluate must never be the thing that silences a
  deployment.

  A `nil` or disabled schedule is active - a route with no schedule is not gated
  by one. The impure dispatcher supplies `local_datetime: value` after resolving
  an IANA zone through PostgreSQL; database-free callers may omit it and use the
  configured `Calendar.TimeZoneDatabase` instead.
  """
  @spec schedule_active?(map() | nil, DateTime.t(), keyword()) ::
          {:ok, boolean()} | {:error, schedule_error()}
  defdelegate schedule_active?(schedule, now, opts \\ []), to: Checks

  @doc """
  Maps an outcome onto the attributes
  `ServiceRadar.Notifications.NotificationDelivery`'s `:record_suppression`
  action accepts.

  Returns `:allow` for an allowed dispatch - there is nothing to persist - and
  `{:ok, attrs}` for a suppression. The attribute set is exactly the identity
  tuple design D5 collapses on
  (`{alert_id, policy_id, step_number, channel_id, dedupe_key, suppression_reason}`)
  plus `route_id`, `alert_snapshot`, `execution_route`, and a JSON-encodable
  `result_summary`.

  `result_summary` carries only identifiers, timestamps, and the enumerated
  reason. No alert content, no channel configuration, and no operator free text
  reaches it, so it adds nothing for `ActionRedaction` to strip - the caller
  still runs the alert snapshot through redaction, which is where alert content
  actually lives.
  """
  @spec to_delivery_attributes(outcome(), context()) :: :allow | {:ok, map()}
  def to_delivery_attributes(:allow, _context), do: :allow

  def to_delivery_attributes({:suppress, reason, detail}, context)
      when reason in @reasons and is_map(detail) and is_map(context) do
    now = Checks.fetch_now!(context)

    {:ok,
     %{
       alert_id: Checks.field(Map.get(context, :alert), :id),
       alert_snapshot: Map.get(context, :alert_snapshot) || %{},
       route_id: Checks.field(Map.get(context, :route), :id),
       policy_id: Checks.field(Map.get(context, :policy), :id),
       step_number: Checks.field(Map.get(context, :step), :step_number),
       channel_id: Checks.field(Map.get(context, :channel), :id),
       dedupe_key: Map.get(context, :dedupe_key),
       suppression_reason: reason,
       execution_route: Checks.field(Map.get(context, :channel), :execution_route),
       result_summary: %{
         "suppression" => %{
           "reason" => Atom.to_string(reason),
           "evaluated_at" => DateTime.to_iso8601(now),
           "detail" => jsonable(detail)
         }
       }
     }}
  end

  # Detail maps are persisted into a jsonb column, so they are flattened to
  # JSON-encodable values here. Atoms become strings; nothing becomes an atom.
  defp jsonable(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp jsonable(%Date{} = value), do: Date.to_iso8601(value)
  defp jsonable(%Time{} = value), do: Time.to_iso8601(value)
  defp jsonable(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp jsonable(value) when is_nil(value) or is_binary(value) or is_number(value), do: value
  defp jsonable(value) when is_boolean(value), do: value
  defp jsonable(value) when is_atom(value), do: Atom.to_string(value)
  defp jsonable(value) when is_list(value), do: Enum.map(value, &jsonable/1)

  defp jsonable(%_struct{} = value), do: inspect(value)

  defp jsonable(value) when is_map(value) do
    Map.new(value, fn {key, inner} -> {to_string(key), jsonable(inner)} end)
  end

  defp jsonable(value), do: inspect(value)
end
