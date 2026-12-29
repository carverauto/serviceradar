defmodule ServiceRadar.Notifications.Suppression.Checks do
  @moduledoc false

  alias ServiceRadar.Notifications.MatchExpression.Evaluator
  alias ServiceRadar.Notifications.Suppression

  # Statuses in which a snooze is meaningful. A resolved, suppressed, or
  # acknowledged alert is not "snoozed" however far in the future its timestamp
  # sits - design "Alert Lifecycle Changes".
  @snoozable_statuses [:pending, :escalated]

  @days {"mon", "tue", "wed", "thu", "fri", "sat", "sun"}
  @day_tokens ~w(mon tue wed thu fri sat sun)

  # Zone names this module resolves without a time zone database. Everything
  # else is delegated to DateTime.shift_zone/2 and reported as unsupported when
  # that fails.
  @utc_zones ~w(UTC ETC/UTC GMT ETC/GMT Z ZULU ETC/ZULU)

  def snoozed?(alert, %DateTime{} = now) do
    status = field(alert, :status)
    snooze_until = field(alert, :snooze_until)

    status in @snoozable_statuses and match?(%DateTime{}, snooze_until) and
      DateTime.after?(snooze_until, now)
  end

  def acknowledged?(alert), do: field(alert, :status) == :acknowledged

  def device_out_of_service?(device), do: field(device, :is_active) == false

  def schedule_active?(schedule, now, opts \\ [])

  def schedule_active?(nil, %DateTime{}, _opts), do: {:ok, true}

  def schedule_active?(schedule, %DateTime{} = now, opts)
      when is_map(schedule) and is_list(opts) do
    if field(schedule, :enabled) == false do
      {:ok, true}
    else
      evaluate_schedule(schedule, now, opts)
    end
  end

  # --- Checks, one per reason, in precedence order --------------------------

  @spec check(Suppression.reason(), Suppression.context()) ::
          :allow | {:suppress, Suppression.detail()}
  def check(:device_out_of_service, context) do
    device = Map.get(context, :device)

    if device_out_of_service?(device) do
      {:suppress,
       %{
         device_uid: field(device, :device_uid) || field(Map.get(context, :alert), :device_uid)
       }}
    else
      :allow
    end
  end

  def check(:silence, context) do
    now = fetch_now!(context)
    subject = match_subject(context)
    matcher = Map.get(context, :silence_matcher)

    context
    |> Map.get(:silences)
    |> List.wrap()
    |> Enum.find(&silencing?(&1, now, subject, matcher))
    |> case do
      nil ->
        :allow

      silence ->
        {:suppress, %{silence_id: field(silence, :id), ends_at: field(silence, :ends_at)}}
    end
  end

  def check(:schedule, context) do
    schedule = Map.get(context, :schedule)

    opts =
      case Map.get(context, :schedule_local_datetime) do
        %NaiveDateTime{} = local -> [local_datetime: local]
        %DateTime{} = local -> [local_datetime: local]
        _other -> []
      end

    case schedule_active?(schedule, fetch_now!(context), opts) do
      {:ok, true} ->
        :allow

      {:ok, false} ->
        {:suppress,
         %{
           schedule_id: field(schedule, :id),
           timezone: field(schedule, :timezone),
           mode: field(schedule, :mode)
         }}

      # Never suppress on ignorance. schedule_active?/2 is the surface that
      # reports the defect; a dispatch decision must not be the place a broken
      # schedule is discovered.
      {:error, _reason} ->
        :allow
    end
  end

  def check(:snoozed, context) do
    alert = Map.get(context, :alert)

    if snoozed?(alert, fetch_now!(context)) do
      {:suppress, %{snooze_until: field(alert, :snooze_until), status: field(alert, :status)}}
    else
      :allow
    end
  end

  # Resolution close-outs close an open incident notification and must not be
  # suppressed by the cadence window of the fire/renotify page they close.
  def check(:throttled, %{lifecycle_reason: reason}) when reason in [:resolve, "resolve"],
    do: :allow

  def check(:throttled, context) do
    now = fetch_now!(context)
    throttle = throttle_spec(context)
    last = Map.get(throttle, :last_dispatch_at)
    window = Map.get(throttle, :effective_seconds)

    if match?(%DateTime{}, last) and window > 0 and DateTime.diff(now, last, :second) < window do
      {:suppress,
       %{
         throttle_seconds: Map.get(throttle, :throttle_seconds),
         cooldown_seconds: Map.get(throttle, :cooldown_seconds),
         effective_seconds: window,
         last_dispatch_at: last,
         next_eligible_at: DateTime.shift(last, second: window)
       }}
    else
      :allow
    end
  end

  def check(:acknowledged, context) do
    alert = Map.get(context, :alert)
    condition = step_condition(context)

    if condition == :if_unacknowledged and acknowledged?(alert) do
      {:suppress,
       %{
         condition: condition,
         acknowledged_at: field(alert, :acknowledged_at),
         step_number: field(Map.get(context, :step), :step_number)
       }}
    else
      :allow
    end
  end

  def check(:channel_disabled, context) do
    channel = Map.get(context, :channel)
    provider = Map.get(context, :provider) || field(channel, :provider)

    cond do
      is_nil(channel) ->
        :allow

      field(channel, :enabled) == false ->
        {:suppress, %{channel_id: field(channel, :id), channel_enabled: false}}

      provider_deactivated?(provider) ->
        {:suppress, %{channel_id: field(channel, :id), provider_status: field(provider, :status)}}

      true ->
        :allow
    end
  end

  # RESERVED (design "Future Directions"). Topology-driven parent suppression is
  # a follow-on change; this clause exists so the reason keeps its documented
  # place in the precedence order and provably never fires today.
  def check(:dependency, _context), do: :allow

  def check(:no_matching_route, context) do
    if is_nil(Map.get(context, :route)) do
      {:suppress, %{}}
    else
      :allow
    end
  end

  # --- Silences -------------------------------------------------------------

  defp silencing?(silence, now, subject, matcher) when is_map(silence) do
    active_state?(silence) and inside_silence_window?(silence, now) and
      silence_matches?(silence, subject, matcher)
  end

  defp silencing?(_silence, _now, _subject, _matcher), do: false

  # `:cancelled` stops suppressing immediately and `:expired` never resumes, so
  # the state is checked as well as the window: a lagging sweeper must not
  # extend a silence, and a cancelled one must not keep muting until `ends_at`.
  defp active_state?(silence), do: field(silence, :state) == :active

  defp inside_silence_window?(silence, now) do
    starts_at = field(silence, :starts_at)
    ends_at = field(silence, :ends_at)

    started? = not match?(%DateTime{}, starts_at) or DateTime.compare(starts_at, now) != :gt
    ending? = match?(%DateTime{}, ends_at) and DateTime.compare(ends_at, now) != :gt

    started? and not ending?
  end

  # The shared evaluator, not a second implementation: `Router` asks the same
  # question of the same grammar and gets the same answer. A document that fails
  # to evaluate does not match, so a broken silence stops muting rather than
  # muting everything.
  defp silence_matches?(silence, subject, nil) do
    case Evaluator.evaluate(field(silence, :matchers) || %{}, subject) do
      {:ok, matches?} -> matches?
      {:error, _reason} -> false
    end
  end

  defp silence_matches?(silence, subject, matcher) when is_function(matcher, 2) do
    matcher.(field(silence, :matchers) || %{}, subject) == true
  end

  defp match_subject(context) do
    case Map.get(context, :match_subject) do
      subject when is_map(subject) -> subject
      _other -> %{"alert" => Map.get(context, :alert) || %{}}
    end
  end

  # --- Throttling -----------------------------------------------------------

  # The rule owns cadence and the route may only narrow it (design D6), so the
  # effective window is the LONGER of the two. Taking the route's value alone
  # would let notification configuration page more often than the rule
  # authorises, which the spec forbids in both directions.
  defp throttle_spec(context) do
    supplied = Map.get(context, :throttle) || %{}

    throttle_seconds =
      fetch_first([
        {supplied, :throttle_seconds},
        {Map.get(context, :route), :throttle_seconds}
      ])

    cooldown_seconds =
      fetch_first([
        {supplied, :cooldown_seconds},
        {Map.get(context, :rule), :cooldown_seconds}
      ])

    last_dispatch_at =
      fetch_first([
        {supplied, :last_dispatch_at},
        {context, :last_dispatch_at}
      ])

    %{
      throttle_seconds: throttle_seconds,
      cooldown_seconds: cooldown_seconds,
      last_dispatch_at: last_dispatch_at,
      effective_seconds: max(seconds(throttle_seconds), seconds(cooldown_seconds))
    }
  end

  defp seconds(value) when is_integer(value) and value > 0, do: value
  defp seconds(_value), do: 0

  # --- Schedules ------------------------------------------------------------

  defp evaluate_schedule(schedule, now, opts) do
    with {:ok, local} <- local_datetime(now, field(schedule, :timezone), opts),
         {:ok, windows} <- parse_windows(field(schedule, :windows)) do
      apply_mode(field(schedule, :mode), Enum.any?(windows, &window_contains?(&1, local)))
    end
  end

  defp apply_mode(:active_within, inside?), do: {:ok, inside?}
  defp apply_mode(:active_outside, inside?), do: {:ok, not inside?}
  defp apply_mode(mode, _inside?), do: {:error, {:invalid_mode, mode}}

  defp local_datetime(%DateTime{}, _timezone, local_datetime: %NaiveDateTime{} = local),
    do: {:ok, local}

  defp local_datetime(%DateTime{}, _timezone, local_datetime: %DateTime{} = local),
    do: {:ok, local}

  defp local_datetime(%DateTime{} = now, timezone, _opts) when is_binary(timezone) do
    zone = if utc_zone?(timezone), do: "Etc/UTC", else: timezone

    case DateTime.shift_zone(now, zone) do
      {:ok, local} -> {:ok, local}
      {:error, _reason} -> {:error, {:unsupported_timezone, timezone}}
    end
  end

  defp local_datetime(%DateTime{} = now, nil, opts), do: local_datetime(now, "Etc/UTC", opts)

  defp local_datetime(%DateTime{}, timezone, _opts),
    do: {:error, {:unsupported_timezone, timezone}}

  defp utc_zone?(timezone), do: String.upcase(timezone) in @utc_zones

  defp parse_windows(windows) when is_list(windows) and windows != [] do
    windows
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {window, index}, {:ok, acc} ->
      case parse_window(window, index) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      {:error, error} -> {:error, error}
    end
  end

  defp parse_windows(_windows), do: {:error, :no_windows}

  defp parse_window(window, index) when is_map(window) do
    with {:ok, raw_days} <- fetch_window_key(window, :days),
         {:ok, days} <- parse_days(raw_days),
         {:ok, raw_start} <- fetch_window_key(window, :start_time),
         {:ok, raw_end} <- fetch_window_key(window, :end_time),
         {:ok, start_time} <- parse_time(raw_start, "start_time"),
         {:ok, end_time} <- parse_time(raw_end, "end_time") do
      {:ok, %{days: days, start_time: start_time, end_time: end_time}}
    else
      {:error, message} -> {:error, {:invalid_window, index, message}}
    end
  end

  defp parse_window(_window, index), do: {:error, {:invalid_window, index, "must be a map"}}

  # Windows arrive as JSONB maps with string keys from the API and with atom
  # keys from seeds and tests. Both are read; neither is turned into an atom.
  defp fetch_window_key(window, key) do
    with :error <- Map.fetch(window, Atom.to_string(key)),
         :error <- Map.fetch(window, key) do
      {:error, "missing #{key}"}
    end
  end

  defp parse_days(days) when is_list(days) and days != [] do
    days
    |> Enum.reduce_while({:ok, []}, fn day, {:ok, acc} ->
      case day_token(day) do
        nil -> {:halt, {:error, "unknown day #{inspect(day)}"}}
        token -> {:cont, {:ok, [token | acc]}}
      end
    end)
    |> case do
      {:ok, tokens} -> {:ok, MapSet.new(tokens)}
      {:error, message} -> {:error, message}
    end
  end

  defp parse_days(_days), do: {:error, "days must be a non-empty list of day-of-week tokens"}

  defp day_token(day) when is_binary(day) do
    downcased = String.downcase(day)
    if downcased in @day_tokens, do: downcased
  end

  defp day_token(day) when is_atom(day) and not is_nil(day), do: day_token(Atom.to_string(day))
  defp day_token(_day), do: nil

  defp parse_time(%Time{} = time, _field), do: {:ok, time}

  defp parse_time(value, field) when is_binary(value) do
    value
    |> pad_seconds()
    |> Time.from_iso8601()
    |> case do
      {:ok, time} -> {:ok, time}
      {:error, _reason} -> {:error, "#{field} must be a HH:MM or HH:MM:SS wall-clock time"}
    end
  end

  defp parse_time(_value, field),
    do: {:error, "#{field} must be a HH:MM or HH:MM:SS wall-clock time"}

  defp pad_seconds(value) do
    if Regex.match?(~r/^\d{2}:\d{2}$/, value), do: value <> ":00", else: value
  end

  # Start inclusive, end exclusive. `end_time > start_time` is enforced by the
  # resource validator, so no window wraps midnight and containment stays a
  # plain comparison; exclusive ends also keep two adjacent windows from both
  # claiming their shared boundary instant.
  defp window_contains?(window, %DateTime{} = local) do
    window_contains?(window, DateTime.to_date(local), DateTime.to_time(local))
  end

  defp window_contains?(window, %NaiveDateTime{} = local) do
    window_contains?(window, NaiveDateTime.to_date(local), NaiveDateTime.to_time(local))
  end

  defp window_contains?(window, date, time) do
    day = elem(@days, Date.day_of_week(date) - 1)

    MapSet.member?(window.days, day) and
      Time.compare(time, window.start_time) != :lt and
      Time.before?(time, window.end_time)
  end

  # --- Small shared helpers -------------------------------------------------

  def fetch_now!(context) do
    case Map.fetch(context, :now) do
      {:ok, %DateTime{} = now} ->
        now

      _other ->
        raise ArgumentError,
              "#{inspect(Suppression)} requires `:now` in the context as a DateTime; " <>
                "the evaluation instant is an input so a decision is reproducible"
    end
  end

  defp step_condition(context) do
    case field(Map.get(context, :step), :condition) do
      :always -> :always
      _other -> :if_unacknowledged
    end
  end

  defp provider_deactivated?(nil), do: false
  defp provider_deactivated?(provider), do: field(provider, :status) not in [nil, :active]

  def field(nil, _key), do: nil

  def field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  def field(_other, _key), do: nil

  defp fetch_first(sources) do
    Enum.find_value(sources, fn {source, key} -> field(source, key) end)
  end
end
