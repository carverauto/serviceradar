defmodule ServiceRadar.Logging.SecretPatterns do
  @moduledoc false

  alias ServiceRadar.Logging.RefusedCommunity

  @sensitive_keys ~w(
    api_key apikey authorization bearer cookie credential credentials integrity jwt nkey
    nkey_seed passphrase passwd password private_key pwd secret secret_key seed signing_key
    snmp_community token
  )

  # The shortest names every redacted key contains: `sensitive_keys/0`, `key` and `community`,
  # without those that contain another. `community` finds `snmp.community`, which is looked up
  # before its separator is folded to the one in `snmp_community`. Most text and most keys hold
  # none of them, and finding that out costs far less than the patterns, which run on every
  # string of every stored log.
  @key_fragments Enum.reject(["key", "community" | @sensitive_keys], fn name ->
                   Enum.any?(
                     ["key", "community" | @sensitive_keys],
                     &(&1 != name and String.contains?(name, &1))
                   )
                 end)

  # Every pattern needs one of these between a key and its value, or in front of the pair.
  @text_separators ["=", ":", "{"]
  # The patterns are built from the key lists, so they are compiled once and
  # cached rather than recompiled for every log line.
  def sensitive_keys, do: @sensitive_keys

  def patterns do
    case :persistent_term.get({__MODULE__, :patterns}, nil) do
      nil ->
        patterns = compile_patterns()
        :persistent_term.put({__MODULE__, :patterns}, patterns)
        patterns

      patterns ->
        patterns
    end
  end

  # In text, the words of `snmp_community` are joined by one `_`, `.`, `-` or space.
  defp key_name_pattern("snmp_community"), do: ~S/snmp[._ -]community/

  defp key_name_pattern(name), do: Regex.escape(name)

  defp compile_patterns do
    # Erlang binary string, optionally depth-truncated: <<"abc">>, <<"ab"...>>
    binary_string = ~S/<<"(?:[^"\\]|\\.)*"(?:\.\.\.)?>>/
    # Erlang or Elixir byte list, possibly across lines: <<1,2,...>>, <<1, 2,\n 3>>
    byte_list = ~S/<<[\d\s,.]*>>/
    double_quoted = ~S/"(?:[^"\\]|\\.)*"(?:\.\.\.)?/
    single_quoted = ~S/'(?:[^'\\]|\\.)*'/
    charlist_sigil = ~S/~c"(?:[^"\\]|\\.)*"/
    # A flat tuple, map or list, possibly across lines: {true, <<1, 2>>},
    # %{a: 1}, %Mod{a: 1}, #{a => 1}, [1, 2]
    braced = ~S/(?:%[A-Za-z0-9_.]*|#)?\{[^{}]*\}|\[[^\[\]]*\]/
    # An existing marker, plus the binary that a pre-fix redaction left behind it.
    already_redacted = ~S/\[REDACTED\]\]*(?:\s+(?:/ <> binary_string <> "|" <> byte_list <> "))?"

    bare =
      ~S/(?:(?:Bearer|Basic|Digest|Token)\s+)?(?!%[A-Za-z0-9_.]*\{)[^\s,;&"'}\])>#{\[][^\s,;&"'}\])>]*/

    value =
      Enum.join(
        [
          already_redacted,
          binary_string,
          byte_list,
          braced,
          charlist_sigil,
          double_quoted,
          single_quoted,
          bare
        ],
        "|"
      )

    names =
      @sensitive_keys
      |> Enum.sort_by(&byte_size/1, :desc)
      |> Enum.map_join("|", &key_name_pattern/1)
      |> then(&(~S/(?:[a-z0-9]+_)*?(?:/ <> &1 <> ")"))

    quoted_name = ~S/["']?/ <> names <> ~S/["']?/

    snmp_community_name =
      ~S/["']?(?:[a-z0-9]+_)*?/ <> key_name_pattern("snmp_community") <> ~S/["']?/

    separator = ~S/\s*(?:=>|:|=)\s*/
    word_start = ~S/(?<![A-Za-z0-9_])/

    # password: "x" / password => <<"x">> / "password":"x" / password=x
    assignment = fn name ->
      Regex.compile!("(" <> word_start <> name <> separator <> ")(" <> value <> ")", "i")
    end

    # {password,<<"x">>} / {:password, "x"}
    pair = fn name ->
      Regex.compile!(~S/(\{\s*:?/ <> name <> ~S/\s*,\s*)(/ <> value <> ")", "i")
    end

    # Bare communities can start with # or contain an apostrophe between
    # characters. Match them before the general patterns cut the value short.
    embedded_quote = ~S/(?!#\{)[^\s,;&"'}\])>{\[<][^\s,;&"'}\])>]*(?:'[^\s,;&"'}\])>]+)+/

    snmp_community_bare =
      Regex.compile!(
        "(" <>
          word_start <>
          snmp_community_name <>
          separator <>
          ~S/|\{\s*:?/ <>
          snmp_community_name <>
          ~S/\s*,\s*)(/ <>
          embedded_quote <>
          ~S/|#(?!\{)[^\s,;&"'}\])>]*)/,
        "i"
      )

    # key: <<241, 159, ...>> / key => <<241,159,...>>: raw key material only
    raw_key =
      Regex.compile!(
        "(" <> word_start <> ~S/["']?key["']?/ <> separator <> ")(" <> byte_list <> ")",
        "i"
      )

    community = [
      snmp_community_bare,
      assignment.(snmp_community_name),
      pair.(snmp_community_name)
    ]

    %{
      text_separator: :binary.compile_pattern(@text_separators),
      key_fragment: :binary.compile_pattern(@key_fragments),
      snmp_word: :binary.compile_pattern("snmp"),
      community_word: :binary.compile_pattern("community"),
      refused_label: :binary.compile_pattern(["community name", "community string"]),
      all: [
        snmp_community_bare,
        assignment.(quoted_name),
        pair.(quoted_name),
        raw_key,
        RefusedCommunity
      ],
      snmp: community ++ [RefusedCommunity],
      refused: [RefusedCommunity],
      community: community
    }
  end
end
