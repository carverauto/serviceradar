defmodule ServiceRadar.EventWriter.Config.Flows do
  @moduledoc false

  alias ServiceRadar.EventWriter.Config.Options

  # Create-if-missing age for the dedicated `flows` stream (6h). Its size is the
  # EventWriter fallback below; flow-collector owns the shape once it claims it.
  @default_flows_stream_max_age_ns 21_600_000_000_000

  def default_max_age_ns, do: @default_flows_stream_max_age_ns

  @doc """
  Returns true when a stream config is raw NetFlow/sFlow persistence (`flows.raw.*`).

  `flow.host-slice.*` must **not** become EventWriter flow consumers (attribution
  joining is currently unsupported/out of scope and would dilute Broadway pull
  budget).
  """
  def flow_stream?(%{subject: subject}) when is_binary(subject),
    do: String.starts_with?(subject, "flows.raw.")

  def flow_stream?(%{name: name}) when name in ["NETFLOW_RAW", "SFLOW_RAW"], do: true
  def flow_stream?(_), do: false

  @attribution_observations_subject "flows.attribution.observations"

  @doc """
  Returns true for every EventWriter consumer bound to the dedicated `flows`
  stream: raw flows and flow process attribution observations.

  These share the flow demand domain and the `flows` stream's ownership rules
  (no fallback onto `events`, no shape reconciliation of a collector-owned
  stream). Only raw flows route to `Processors.Flows`; see `flow_stream?/1`.
  """
  def flows_stream_consumer?(%{subject: @attribution_observations_subject}), do: true
  def flows_stream_consumer?(stream), do: flow_stream?(stream)

  @doc """
  Default stream configurations for the dedicated raw-flow EventWriter pipeline.

  Publishes land on the dedicated JetStream stream `flows` (not shared `events`).
  """
  def default_flow_streams do
    # No per-stream pull/ack literals — load_flow/0 fills defaults via put_new.
    # The fallback size and the `event-writer` claim come from
    # apply_jetstream_sizes/2; once flow-collector claims `flows`, EventWriter
    # only merges subjects (design D6).
    base = flows_stream_base()

    [
      Map.merge(base, %{name: "SFLOW_RAW", subject: "flows.raw.sflow"}),
      Map.merge(base, %{name: "NETFLOW_RAW", subject: "flows.raw.netflow"})
    ]
  end

  defp flows_stream_base do
    %{
      stream_name: "flows",
      batch_size: 100,
      batch_timeout: 500,
      stream_retention: "limits",
      stream_storage: "file",
      stream_discard: "old",
      stream_max_age: @default_flows_stream_max_age_ns,
      allow_stream_fallback: false
    }
  end

  # Shared source of truth for extension raw-flow subjects (live only:
  # the events-stream residual drains are removed).
  # EVENT_WRITER_FLOW_EXTRA_SUBJECTS is preferred; legacy
  # EVENT_WRITER_FLOW_DRAIN_EXTRA_SUBJECTS is still accepted.
  @doc false
  def extra_flow_subjects do
    primary =
      System.get_env("EVENT_WRITER_FLOW_EXTRA_SUBJECTS") ||
        System.get_env("EVENT_WRITER_FLOW_DRAIN_EXTRA_SUBJECTS") ||
        ""

    subjects =
      primary
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    # Whole-token NATS wildcards (`*` / `>`) are stream-ownership filters only —
    # EventWriter requires concrete leaves so consumers do not double-ACK or
    # silently miss live coverage. Fail closed rather than drop them quietly.
    wildcards = Enum.filter(subjects, &nats_filter_overlaps_flow_namespace?/1)

    if wildcards != [] do
      raise ArgumentError,
            "EVENT_WRITER_FLOW_EXTRA_SUBJECTS / EVENT_WRITER_FLOW_DRAIN_EXTRA_SUBJECTS " <>
              "reject NATS wildcard filters that intersect " <>
              "flows.raw.> / flow.host-slice.>: #{inspect(wildcards)}. " <>
              "Use concrete subjects (embedded */> in a token are literals)."
    end

    host_slices =
      Enum.filter(subjects, &String.starts_with?(&1, "flow.host-slice."))

    if host_slices != [] do
      raise ArgumentError,
            "EVENT_WRITER_FLOW_EXTRA_SUBJECTS rejects flow.host-slice.* subjects " <>
              "(host-slice attribution joining is currently unsupported/out of scope; " <>
              "subjects would be stored without a ServiceRadar consumer): #{inspect(host_slices)}"
    end

    subjects
    |> Enum.filter(&exact_raw_flow_subject?/1)
    # Defaults already have dedicated live/drain entries.
    |> Enum.reject(&(&1 in ["flows.raw.netflow", "flows.raw.sflow"]))
    |> Enum.uniq()
  end

  @doc """
  True when subject is a concrete NATS subject under `flows.raw.*` (no whole-token
  wildcards). Embedded `*`/`>` in a token (e.g. `vendor*name`) are literals.
  """
  def exact_raw_flow_subject?(subject) when is_binary(subject) do
    String.starts_with?(subject, "flows.raw.") and exact_nats_subject?(subject)
  end

  @doc false
  def exact_nats_subject?(subject) when is_binary(subject) do
    protocol_valid_nats_subject?(subject) and
      subject
      |> String.split(".")
      |> Enum.all?(fn token -> token != "" and token != "*" and token != ">" end)
  end

  @doc false
  def protocol_valid_nats_subject?(subject) when is_binary(subject) do
    subject != "" and
      not String.starts_with?(subject, ".") and
      not String.ends_with?(subject, ".") and
      not String.contains?(subject, "..") and
      not String.contains?(subject, " ") and
      not String.contains?(subject, "\t") and
      not String.contains?(subject, "\r") and
      not String.contains?(subject, "\n")
  end

  @doc false
  def flow_subject_stream_name(subject) when is_binary(subject) do
    # Keep names short: final durable is "#{consumer}-#{downcase name}" and NATS
    # caps consumer names at 255 bytes. Hash disambiguates; readable prefix is budgeted.
    hash =
      :sha256
      |> :crypto.hash(subject)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 8)

    readable =
      subject
      |> String.replace_prefix("flows.raw.", "")
      |> String.upcase()
      |> String.replace(~r/[^A-Z0-9]+/, "_")
      |> String.trim("_")

    # "FLOW_" + readable + "_" + 8-char hash; total stream-name budget ~48 so
    # durable names stay well under the 255-byte JetStream limit.
    max_readable = 24

    readable =
      if byte_size(readable) > max_readable do
        binary_part(readable, 0, max_readable)
      else
        readable
      end

    "FLOW_#{readable}_#{hash}"
  end

  def extra_live_flow_streams(existing) do
    existing_subjects = MapSet.new(existing, & &1.subject)

    extras =
      extra_flow_subjects()
      |> Enum.reject(&MapSet.member?(existing_subjects, &1))
      |> Enum.map(fn subject ->
        name = flow_subject_stream_name(subject)

        %{
          name: name,
          stream_name: "flows",
          subject: subject,
          batch_size: 100,
          batch_timeout: 500,
          stream_retention: "limits",
          stream_storage: "file",
          stream_discard: "old",
          stream_max_age: @default_flows_stream_max_age_ns,
          allow_stream_fallback: false
        }
      end)

    extras
  end

  def put_flow_tuning(stream, key, value, true = _override?), do: Map.put(stream, key, value)
  def put_flow_tuning(stream, key, value, false), do: Map.put_new(stream, key, value)

  # Returns {value, override?} where override? is true when env is set OR the
  # application config keyword explicitly contains the key. Runtime must not
  # always inject default 64/1024 or those look like explicit overrides.
  def load_flow_int(env_name, config, app_key, default)
      when is_binary(env_name) and is_atom(app_key) do
    case System.get_env(env_name) do
      nil ->
        case Keyword.fetch(config, app_key) do
          {:ok, app_value} ->
            # Explicit app key — but treat release defaults as non-override when
            # they equal the hard-coded default AND no env is set. Operators who
            # set the same value explicitly still get override behavior only when
            # the key was intentionally different; for true "always override"
            # they set the env. Here: only mark override when app value differs
            # from the module default OR when a dedicated origin marker is set.
            # Simpler contract: env wins; app key only overrides when present AND
            # we use put for app-only when env absent — still overwrites custom
            # streams. Review wants: omit app keys when env absent.
            # So app key present => override (runtime must omit defaults).
            {Options.sanitize_non_neg_int(app_value, default), true}

          :error ->
            {Options.sanitize_non_neg_int(default, default), false}
        end

      value ->
        case Integer.parse(value) do
          {int, _} -> {Options.sanitize_non_neg_int(int, default), true}
          :error -> {Options.sanitize_non_neg_int(default, default), false}
        end
    end
  end

  # Flow process attribution observations share the flow demand domain and the
  # `flows` stream with raw flows (openspec move-flow-attribution-to-starrocks,
  # Decision 1) but are loaded by their own processor.
  def attribution_observations_stream do
    Map.merge(flows_stream_base(), %{
      name: "FLOW_ATTRIBUTION_OBSERVATIONS",
      subject: @attribution_observations_subject
    })
  end

  @doc """
  True when a NATS **wildcard** filter intersects `flows.raw.>` or
  `flow.host-slice.>` (token language: `*` one token, `>` rest).
  Concrete leaves return false.
  """
  def nats_filter_overlaps_flow_namespace?(filter) when is_binary(filter) do
    if exact_nats_subject?(filter) do
      false
    else
      nats_filters_intersect?(filter, "flows.raw.>") or
        nats_filters_intersect?(filter, "flow.host-slice.>")
    end
  end

  @doc false
  def nats_filters_intersect?(a, b) when is_binary(a) and is_binary(b) do
    filter_tokens_intersect?(String.split(a, "."), String.split(b, "."))
  end

  @doc false
  def nats_filter_covers?(broader, narrower) when is_binary(broader) and is_binary(narrower) do
    if broader == narrower do
      true
    else
      pattern_covers_tokens?(String.split(broader, "."), String.split(narrower, "."))
    end
  end

  defp filter_tokens_intersect?([], []), do: true
  defp filter_tokens_intersect?([], _), do: false
  defp filter_tokens_intersect?(_, []), do: false

  defp filter_tokens_intersect?([">"], b) when b != [], do: true
  defp filter_tokens_intersect?(a, [">"]) when a != [], do: true
  defp filter_tokens_intersect?([">" | _], _), do: false
  defp filter_tokens_intersect?(_, [">" | _]), do: false

  defp filter_tokens_intersect?(["*" | at], [_ | bt]), do: filter_tokens_intersect?(at, bt)
  defp filter_tokens_intersect?([_ | at], ["*" | bt]), do: filter_tokens_intersect?(at, bt)

  defp filter_tokens_intersect?([la | at], [lb | bt]) when la == lb,
    do: filter_tokens_intersect?(at, bt)

  defp filter_tokens_intersect?(_, _), do: false

  defp pattern_covers_tokens?(broader, narrower) do
    do_pattern_covers(broader, narrower)
  end

  defp do_pattern_covers([">"], narrower) when narrower != [], do: true
  defp do_pattern_covers([">"], []), do: false
  defp do_pattern_covers([], []), do: true
  defp do_pattern_covers([], _), do: false
  defp do_pattern_covers(_, []), do: false

  defp do_pattern_covers(["*" | bt], [nt | ntrest]) do
    if nt in ["*", ">"] do
      false
    else
      do_pattern_covers(bt, ntrest)
    end
  end

  defp do_pattern_covers([lit | bt], [nt | ntrest]) do
    cond do
      nt in ["*", ">"] -> false
      lit == nt -> do_pattern_covers(bt, ntrest)
      true -> false
    end
  end
end
