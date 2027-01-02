defmodule ServiceRadar.Logging.SecretRedaction do
  @moduledoc """
  Removes credential values from log records before they are exported, stored
  or displayed.

  Log records carry secrets in three shapes, and each needs its own pass:

    * **Terms.** A crash report's `crash_reason`, `reason`, `state` and
      `last_message` hold the crashing process's data as Erlang terms. A
      third-party struct such as `ExTURN.Client` keeps a TURN password and its
      derived HMAC key, and its `Inspect` implementation cannot be changed from
      here. `redact_term/1` walks maps, structs, tuples and lists and replaces
      the value of every sensitive key, so the exporter never renders it.
    * **Rendered text.** The same terms arrive pre-rendered: Elixir's crash
      translation (`password: "..."`, `key: <<1, 2, ...>>`), Erlang `~p`
      output (`password => <<"...">>`, `{password,<<"...">>}`), JSON
      (`"password":"..."`) and `key=value` pairs. `redact_text/1` replaces the
      whole value in each rendering, including binaries that span lines.
    * **Decoded attributes.** Stored log attributes are JSON maps.
      `redact_value/1` replaces the value of each sensitive key and redacts
      the text of every other string. For SNMP varbinds (maps with an
      `"oid"` key and string `"value"` and `"raw"` fields), changing
      `"value"` also removes `"raw"` so the hex copy cannot reveal the text.

  Every pass is idempotent: a value that already reads `[REDACTED]` is left as
  it is. Text that an earlier version of this redaction mangled, where the
  marker was inserted in front of an Erlang binary instead of replacing it
  (`password =[REDACTED] <<"...">>`), is repaired by dropping that binary.

  `filter/2` is a `:logger` filter that applies the term and text passes to a
  whole log event. `ServiceRadar.Telemetry.OtelSetup` attaches it to the OTLP
  log handler, and `ServiceRadar.Logging.ConsoleFormatter` redacts the text it
  prints.

  ## Sensitive keys

  A key is sensitive when, after lowercasing and folding non-alphanumerics to
  `_`, it is one of `sensitive_keys/0` or ends in `_` followed by one of them
  (`local_pwd`, `client_secret`, `message_integrity`). `integrity` is listed
  because ExSTUN carries the TURN HMAC key in it. `key` is sensitive only by the
  shape of its value: raw bytes, such as that HMAC key, are redacted, and a
  printable `key` (an object key, a cache key) is kept. U+FFFD counts as a raw
  byte: the log collector and telemetry writer store it in place of NUL.

  An SNMP community is a device credential. A device that refuses one can send it
  back in a trap, behind `community name` or `community string`, so the value
  behind those words is redacted as well. Keep `snmp_community` scoped to
  SNMP because masking a bare `community` key would also erase BGP attributes
  in historical rows. See `ServiceRadar.Logging.SnmpTrapRedaction` for decoded SNMP
  maps, forwarded varbinds and copies in older trap records.
  """

  alias ServiceRadar.Logging.RefusedCommunity
  alias ServiceRadar.Logging.SecretPatterns
  alias ServiceRadar.Logging.SnmpTrapRedaction

  @redacted "[REDACTED]"

  @sensitive_keys SecretPatterns.sensitive_keys()
  @sensitive_key_set MapSet.new(@sensitive_keys)
  @sensitive_key_suffixes Enum.map(@sensitive_keys, &("_" <> &1))

  # Terms larger than this are not walked. The OTLP exporter renders any value
  # this large as `<truncated>` (see `otel_exporter_logs_otlp.erl`,
  # MAX_TERM_WORDS), so nothing in it can be exported, and walking a
  # multi-megabyte report in the logging process would stall the caller.
  @max_term_words 4096

  @withheld_message "[log event withheld: secret redaction failed]"
  @withheld_text "[text withheld: too large for secret redaction]"

  @doc "The marker that replaces a redacted value."
  @spec redacted() :: String.t()
  def redacted, do: @redacted

  @doc "What replaces a whole text that no pattern could be applied to."
  @spec withheld_text() :: String.t()
  def withheld_text, do: @withheld_text

  @doc false
  # A pattern gives up on a very large text of an unusual shape. Such a text can hold a secret,
  # so it is hidden.
  @spec withhold_at_limit((-> String.t())) :: String.t()
  def withhold_at_limit(redact) do
    redact.()
  rescue
    SystemLimitError -> @withheld_text
  end

  @doc "Key names (and `_`-suffixes) whose values are always redacted."
  @spec sensitive_keys() :: [String.t()]
  def sensitive_keys, do: @sensitive_keys

  @doc """
  Returns true when `key` names a credential. Atoms, strings and charlists are
  accepted; any other key is not sensitive.
  """
  @spec sensitive_key?(term()) :: boolean()
  def sensitive_key?(key) do
    case normalize_key(key) do
      nil ->
        false

      normalized ->
        MapSet.member?(@sensitive_key_set, normalized) or
          String.ends_with?(normalized, @sensitive_key_suffixes)
    end
  end

  @doc """
  Redacts decoded log data: maps with string or atom keys, lists and strings.
  """
  @spec redact_value(term()) :: term()
  def redact_value(value), do: redact_value(value, :all, true)

  defp redact_value(value, scope, serialized?) when is_map(value) and not is_struct(value) do
    redacted =
      value
      |> SnmpTrapRedaction.redact_varbind()
      |> SnmpTrapRedaction.redact_map_trap_texts()
      |> Map.new(fn {key, nested} ->
        if sensitive_entry?(key, nested, scope),
          do: {key, @redacted},
          else: {key, key |> redact_snmp_community(nested) |> redact_value(scope, serialized?)}
      end)

    case {value, redacted} do
      {%{"oid" => _oid, "value" => text, "raw" => raw}, %{"value" => redacted_text}}
      when is_binary(text) and is_binary(raw) and redacted_text != text ->
        Map.delete(redacted, "raw")

      _unchanged ->
        redacted
    end
  end

  defp redact_value(value, scope, serialized?) when is_list(value) do
    if printable_charlist?(value) do
      text = List.to_string(value)
      redacted = redact_text(text, scope)
      if redacted == text, do: value, else: redacted
    else
      Enum.map(value, &redact_value(&1, scope, serialized?))
    end
  end

  defp redact_value(value, scope, true) when is_binary(value), do: redact_body(value, scope)
  defp redact_value(value, scope, false) when is_binary(value), do: redact_text(value, scope)
  defp redact_value(value, _scope, _serialized?), do: value

  @doc """
  Redacts decoded maps and lists with `redact_value/1`. For strings, applies
  `ServiceRadar.Logging.SnmpTrapRedaction` to serialized traps embedded in
  the text before calling `redact_text/1`.
  """
  @spec redact_body(term()) :: term()
  def redact_body(body), do: redact_body(body, :all)

  @doc """
  Redacts only the SNMP communities and refused names that `redact_body/1` redacts, and
  no other credential.
  """
  @spec redact_snmp_body(term()) :: term()
  def redact_snmp_body(body), do: redact_body(body, :snmp)

  @doc false
  @spec redact_snmp_value(term()) :: term()
  def redact_snmp_value(value), do: redact_value(value, :snmp, false)

  defp redact_body(body, scope) when is_binary(body),
    do:
      body
      |> SnmpTrapRedaction.redact_serialized(&redact_value(&1, scope, true))
      |> redact_text(scope)

  defp redact_body(body, scope), do: redact_value(body, scope, true)

  @doc """
  Masks SNMP trap communities in logs, promoted events, refused-community
  messages and alert grouping fields. Document fields retain their original
  representation as decoded values or JSON text. Call this before
  `redact_body/1`, which can remove only part of a community.
  """
  @spec redact_snmp_trap(term()) :: term()
  def redact_snmp_trap(record), do: SnmpTrapRedaction.redact_record(record)

  @doc """
  Redacts `text`, the text of a stored log row, for a page that shows no more of the
  row: as `redact_snmp_trap/1` with the row's attributes, and as `redact_body/1`.
  """
  @spec redact_log_text(map(), String.t()) :: String.t()
  def redact_log_text(log, text), do: SnmpTrapRedaction.redact_log_text(log, text)

  @doc """
  Redacts an arbitrary Erlang term: maps and structs by key, `{key, value}`
  pairs, nested tuples and lists, and the text of every string. Chardata that
  contains a secret is returned as a redacted binary.
  """
  @spec redact_term(term()) :: term()
  def redact_term(term) when is_binary(term) do
    if String.valid?(term), do: redact_text(term), else: term
  end

  def redact_term(term) when is_map(term) do
    :maps.map(
      fn key, nested ->
        if sensitive_entry?(key, nested), do: @redacted, else: redact_term(nested)
      end,
      term
    )
  end

  def redact_term({key, nested} = pair) when is_atom(key) or is_binary(key) do
    if sensitive_entry?(key, nested), do: {key, @redacted}, else: redact_tuple(pair)
  end

  def redact_term(term) when is_tuple(term), do: redact_tuple(term)
  def redact_term(term) when is_list(term), do: redact_list(term)
  def redact_term(term), do: term

  @doc """
  Redacts chardata, returning it unchanged when it carries no secret and as a
  redacted binary when it does.
  """
  @spec redact_chardata(IO.chardata()) :: IO.chardata()
  def redact_chardata(chardata) when is_binary(chardata), do: redact_term(chardata)

  def redact_chardata(chardata) when is_list(chardata) do
    case chardata_to_binary(chardata) do
      {:ok, text} ->
        redacted = redact_text(text)
        if redacted == text, do: chardata, else: redacted

      :error ->
        redact_list(chardata)
    end
  end

  @doc """
  Replaces the value of every sensitive key in rendered text: Elixir inspect,
  Erlang `~p`, JSON, tuple and `key=value` renderings.
  """
  @spec redact_text(String.t()) :: String.t()
  def redact_text(text) when is_binary(text), do: redact_text(text, :all)
  def redact_text(text), do: text

  defp redact_text(text, scope) do
    patterns = SecretPatterns.patterns()

    with true <- :binary.match(text, patterns.text_separator) != :nomatch,
         lower = String.downcase(text, :ascii),
         [_ | _] = selected <- select_patterns(lower, scope, patterns) do
      withhold_at_limit(fn ->
        Enum.reduce(selected, text, &replace_values(&2, &1))
      end)
    else
      _ -> text
    end
  end

  @doc "Redacts only the community that a device reports as refused."
  @spec redact_refused_community(String.t()) :: String.t()
  def redact_refused_community(text), do: redact_text(text, :refused)

  @doc """
  Whether a marker in `text` can stand for the community of a trap: behind the name of a
  community, or behind words that name no credential. One behind `password=` or behind a
  refused name says nothing about the community.
  """
  @spec community_marker?(String.t()) :: boolean()
  def community_marker?(text) do
    [first | rest] = String.split(text, @redacted)
    marks = for index <- 1..length(rest)//1, do: "mark#{index}mark"
    # A word in the place of each marker is redacted again when the text names it.
    marked = IO.iodata_to_binary([first | Enum.zip_with(marks, rest, &[&1, &2])])
    redacted = redact_text(marked)
    named = redact_text(marked, :community)

    @withheld_text not in [redacted, named] and
      Enum.any?(marks, &(String.contains?(redacted, &1) or not String.contains?(named, &1)))
  end

  @doc """
  `:logger` filter (arity-2 filter fun contract). Returns the event with its
  message and metadata redacted; never `:stop` or `:ignore`. If redaction
  itself raises, the event is kept but its message and payload metadata are
  withheld, because `:logger` removes a filter that crashes and every later
  event would then pass unredacted.
  """
  @spec filter(:logger.log_event(), term()) :: :logger.log_event()
  def filter(log_event, _arg), do: redact_log_event(log_event)

  @doc "Redacts a `:logger` event's message and metadata."
  @spec redact_log_event(:logger.log_event()) :: :logger.log_event()
  def redact_log_event(%{msg: msg, meta: meta} = log_event) when is_map(meta) do
    %{log_event | msg: redact_message(msg), meta: Map.new(meta, &redact_meta_entry/1)}
  rescue
    _error -> withhold(log_event)
  end

  def redact_log_event(log_event), do: log_event

  defp redact_message({:string, chardata}), do: {:string, redact_chardata(chardata)}

  defp redact_message({:report, report}) when is_map(report) do
    {:report, :maps.map(fn key, value -> redact_report_value(key, value) end, report)}
  end

  defp redact_message({:report, report}) when is_list(report) do
    {:report, Enum.map(report, &redact_report_pair/1)}
  end

  defp redact_message({format, args}) when is_list(args) do
    {format, Enum.map(args, &redact_bounded/1)}
  end

  defp redact_message(msg), do: redact_bounded(msg)

  defp redact_report_pair({key, value}), do: {key, redact_report_value(key, value)}
  defp redact_report_pair(other), do: redact_bounded(other)

  # Elixir's translator stores the rendered crash text here as chardata.
  defp redact_report_value(:elixir_translation, value) when is_list(value) or is_binary(value),
    do: redact_chardata(value)

  defp redact_report_value(key, value) do
    if sensitive_entry?(key, value), do: @redacted, else: redact_bounded(value)
  end

  defp redact_meta_entry({key, value}) do
    if sensitive_entry?(key, value), do: {key, @redacted}, else: {key, redact_bounded(value)}
  end

  defp redact_bounded(value) when is_binary(value), do: redact_term(value)

  defp redact_bounded(value) do
    if :erts_debug.flat_size(value) > @max_term_words, do: value, else: redact_term(value)
  end

  defp withhold(%{meta: meta} = log_event) when is_map(meta) do
    kept = Map.take(meta, [:time, :gl, :pid, :mfa, :file, :line, :domain])
    %{log_event | msg: {:string, @withheld_message}, meta: kept}
  end

  defp redact_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.map(&redact_term/1) |> List.to_tuple()
  end

  defp redact_list(list) do
    case chardata_to_binary(list) do
      {:ok, text} ->
        redacted = redact_text(text)
        if redacted == text, do: list, else: redacted

      :error ->
        redact_elements(list)
    end
  end

  # Walks an improper list without losing its tail.
  defp redact_elements([head | tail]), do: [redact_term(head) | redact_elements(tail)]
  defp redact_elements([]), do: []
  defp redact_elements(tail), do: redact_term(tail)

  defp redact_snmp_community("snmp", snmp) when is_map(snmp),
    do: SnmpTrapRedaction.redact_snmp_map(snmp)

  defp redact_snmp_community(_key, nested), do: nested

  defp sensitive_entry?(key, value) do
    sensitive_key?(key) or raw_key_material?(key, value)
  end

  defp sensitive_entry?(key, value, :all), do: sensitive_entry?(key, value)

  defp sensitive_entry?(key, _value, :snmp) do
    normalized = normalize_key(key)
    normalized != nil and String.ends_with?("_" <> normalized, "_snmp_community")
  end

  defp raw_key_material?(key, value) when is_binary(value) do
    normalize_key(key) == "key" and
      (not String.printable?(value) or String.contains?(value, "\uFFFD"))
  end

  defp raw_key_material?(_key, _value), do: false

  # Patterns ignore ASCII case only; gate each scope with its own cheap pre-filter.
  defp select_patterns(lower, :all, patterns) do
    if holds_key_fragment?(lower, patterns), do: patterns.all, else: []
  end

  defp select_patterns(lower, :community, patterns) do
    if holds_snmp_community?(lower, patterns), do: patterns.community, else: []
  end

  defp select_patterns(lower, :refused, patterns) do
    if holds_refused_label?(lower, patterns), do: patterns.refused, else: []
  end

  defp select_patterns(lower, :snmp, patterns) do
    community = if holds_snmp_community?(lower, patterns), do: patterns.community, else: []
    refused = if holds_refused_label?(lower, patterns), do: patterns.refused, else: []
    community ++ refused
  end

  defp holds_key_fragment?(text, patterns),
    do: :binary.match(text, patterns.key_fragment) != :nomatch

  defp holds_snmp_community?(text, patterns),
    do:
      :binary.match(text, patterns.snmp_word) != :nomatch and
        :binary.match(text, patterns.community_word) != :nomatch

  defp holds_refused_label?(text, patterns),
    do: :binary.match(text, patterns.refused_label) != :nomatch

  # The folded name of a key that may be sensitive, or `nil` for one that cannot be.
  defp normalize_key(key) when is_atom(key), do: key |> Atom.to_string() |> fold_key()
  defp normalize_key(key) when is_binary(key), do: fold_key(key)

  defp normalize_key(key) when is_list(key) do
    case chardata_to_binary(key) do
      {:ok, text} -> fold_key(text)
      :error -> nil
    end
  end

  defp normalize_key(_key), do: nil

  defp fold_key(key) do
    key = String.downcase(key)

    if holds_key_fragment?(key, SecretPatterns.patterns()),
      do: String.replace(key, ~r/[^a-z0-9_]+/, "_")
  end

  defp chardata_to_binary(chardata) do
    case :unicode.characters_to_binary(chardata) do
      text when is_binary(text) -> {:ok, text}
      _invalid_or_incomplete -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp printable_charlist?([_ | _] = value) do
    Enum.all?(value, &is_integer/1) and List.ascii_printable?(value)
  end

  defp printable_charlist?(_value), do: false

  defp replace_values(text, RefusedCommunity), do: RefusedCommunity.redact(text, @redacted)

  defp replace_values(text, regex) do
    Regex.replace(regex, text, fn _match, prefix, value -> prefix <> replacement(value) end)
  end

  # Keep the rendering's own quoting so JSON stays JSON and an Erlang binary
  # still reads as one.
  defp replacement(~s(<<") <> _rest), do: ~s(<<"#{@redacted}">>)
  defp replacement(~s(") <> _rest), do: ~s("#{@redacted}")
  # A template can have changed the letters of a key that is redacted already.
  defp replacement("[redacted]"), do: "[redacted]"
  defp replacement(_value), do: @redacted
end
