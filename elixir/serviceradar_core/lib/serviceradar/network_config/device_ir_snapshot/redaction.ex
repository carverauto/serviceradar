defmodule ServiceRadar.NetworkConfig.DeviceIrSnapshot.Redaction do
  @moduledoc """
  Secret scrubbing and fail-closed redaction validation for canonical
  `#DeviceConfig` IR payloads and `unmodeled_stanzas`.
  """

  @forbidden_raw_secret_keys MapSet.new(~w(
    password secret shared_secret community community_string private_key private_key_pem
    auth_password priv_password client_secret plaintext passphrase psk psksecret pre_shared_key
    preshared_key key secret_key token api_key passwd phash enable_secret enable_password
    auth_key priv_key encryption_key admin_password admin_password_hashed
    encrypted_password plaintext_password plain_text_password authentication_key
  ))

  @forbidden_secret_key_regex ~r/(?:^|_)(?:password|passwd|phash|secret|passphrase|psk|psksecret|community_string|pre_shared_key|preshared_key|private_key|auth_key|priv_key|api_key|secret_key|authentication_key|token)(?:_hashed|_encrypted|_plaintext|_key)?$/i

  @meta_secret_keys MapSet.new(~w(
    secret_meta community_meta password_meta auth_meta priv_meta key_meta client_secret_meta
  ))

  @allowed_meta_fields MapSet.new(~w(present format sha256_prefix))

  @scrub_patterns [
    {~r/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----/s,
     "<redacted>"},
    {~r/^([ \t]*crypto[ \t]+isakmp[ \t]+key[ \t]+(?:(?:0|6)[ \t]+)?)(?:"[^"]*"|'[^']*'|[^;\s]+)/mi,
     "\\1<redacted>"},
    {~r/(\b(?:pre-shared-key|preshared-key)(?:[ \t]+(?:local|remote))?(?:[ \t]+key)?(?:[ \t]+(?:ascii-text|hexadecimal|0|5|6|7|8|9|plaintext|ciphertext|encrypted))?[ \t]+)(?:"[^"]*"|'[^']*'|[^;\s]+)/mi,
     "\\1<redacted>"},
    {~r/^([ \t]*enable[ \t]+(?:secret|password)(?:[ \t]+(?:level[ \t]+\d+|0|5|7|8|9|md5|sha256|sha512|scrypt))*[ \t]+).+$/mi,
     "\\1<redacted>"},
    {~r/^([ \t]*username[ \t]+\S+.*?\b(?:secret|password)(?:[ \t]+(?:0|5|7|8|9|md5|sha256|sha512|scrypt))?[ \t]+)(?:"[^"]*"|'[^']*'|\S+)/mi,
     "\\1<redacted>"},
    {~r/^([ \t]*snmp-server[ \t]+community[ \t]+)(?:"[^"]*"|'[^']*'|\S+)/mi, "\\1<redacted>"},
    {~r/^([ \t]*snmp-server[ \t]+host[ \t]+\S+(?>[ \t]+vrf[ \t]+\S+)?(?>[ \t]+(?:traps|informs))?(?>[ \t]+version[ \t]+(?:1|2c))?[ \t]+)(?!version\b|traps\b|informs\b|vrf\b)(?:"[^"]*"|'[^']*'|\S+)/mi,
     "\\1<redacted>"},
    {~r/(\bauth[ \t]+(?:md5|sha|sha-?256|sha-?512)[ \t]+)(?:"[^"]*"|'[^']*'|\S+)/i,
     "\\1<redacted>"},
    {~r/(\bpriv[ \t]+(?:des|3des|aes(?:[- \t]+(?:128|192|256))?)[ \t]+)(?:"[^"]*"|'[^']*'|\S+)/i,
     "\\1<redacted>"},
    {~r/(\b(?:ntp[ \t]+authentication-key|message-digest-key)[ \t]+\d+[ \t]+\S+[ \t]+(?:(?:0|5|6|7|8|9)[ \t]+)?)(?:"[^"]*"|'[^']*'|[^;\s]+)/i,
     "\\1<redacted>"},
    {~r/(\b(?:tacacs-server|radius-server|server|ntp|authentication|host|peer|isakmp|ikev2).*?\bkey[ \t]+(?:(?:0|6|7|plaintext|ciphertext|encrypted)[ \t]+)?)(?:"[^"]*"|'[^']*'|[^;\s]+)/i,
     "\\1<redacted>"},
    {~r/(\b(?:encrypted-password|plaintext-password|plain-text-password|area-password|domain-password|hello-password|lsp-password|admin-password(?:-hashed)?|auth-password|priv-password|client-secret|shared-secret|secret-key|authentication-key|encryption-key|key-string|api-key|passphrase|password|secret|passwd|phash|psksecret|psk|auth-pwd|priv-pwd|community-string|token)(?:[ \t]+(?:ascii-text|hexadecimal|0|5|6|7|8|9|md5|sha256|sha512|scrypt|plaintext|ciphertext|encrypted|enc))?[ \t]+)(?:"[^"]*"|'[^']*'|[^;\s]+)/mi,
     "\\1<redacted>"},
    {~r/^([ \t]*(?:set[ \t]+)?key[ \t]+(?:(?:0|5|6|7|8|9|plaintext|ciphertext|encrypted|enc)[ \t]+)?)(?:"[^"]*"|'[^']*'|[^;\s]+)/mi,
     "\\1<redacted>"},
    {~r/(\b(?:set[ \t]+)?snmp[ \t]+community[ \t]+)(?:"[^"]*"|'[^']*'|[^;\s{]+)/mi,
     "\\1<redacted>"},
    {~r/(\b(?:password|passwd|phash|secret|passphrase|psk|psksecret|community-string|pre-shared-key|preshared-key|private-key|shared-secret|wpa-pre-shared-key|wpa2-pre-shared-key|authentication-password|encryption-password|auth-pwd|priv-pwd|api-key|secret-key|token)=)(?:"[^"]*"|'[^']*'|[^;\s]+)/mi,
     "\\1<redacted>"},
    {~r/(<community\b[^>]*>(?:(?!<\/community>).)*?<name\b[^>]*>)([^<]+)(<\/name>)/is,
     "\\1<redacted>\\3"},
    {~r/<([a-z0-9_-]*(?:secret|authentication-key|encrypted-password|pre-shared-key|preshared-key|password|passwd|phash|passphrase|psk|private-key|shared-secret|community-string|auth-pwd|priv-pwd|api-key|token)[a-z0-9_-]*)((?:\s+[^>]*)?)>([^<]+)<\/\1>/i,
     "<\\1\\2><redacted></\\1>"},
    {~r/"([^"\r\n]*(?:secret-key|shared-secret|client-secret|auth-key|priv-key|private-key|api-key|authentication-key|pre-shared-key|preshared-key|community[-_]string|auth[-_]pwd|priv[-_]pwd|password|passwd|phash|secret|passphrase|psk|token)[^"\r\n]*)"\s*:\s*"(?:\\.|[^"\\])*"/i,
     ~s("\\1": "<redacted>")}
  ]

  @unredacted_raw_patterns [
    ~r/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/i,
    ~r/^[ \t]*crypto[ \t]+isakmp[ \t]+key(?>(?:[ \t]+(?:0|6))*)[ \t]+(?!"<redacted>"|'<redacted>'|(?:<redacted>|\[REDACTED\])(?:[\s;]|$))[^;\s]+/mi,
    ~r/\b(?:pre-shared-key|preshared-key)(?>(?:[ \t]+(?:local|remote))?(?:[ \t]+key)?(?:[ \t]+(?:ascii-text|hexadecimal|0|5|6|7|8|9|plaintext|ciphertext|encrypted))?)[ \t]+(?!"<redacted>"|'<redacted>'|(?:<redacted>|\[REDACTED\])(?:[\s;]|$))[^;\s]+/mi,
    ~r/^[ \t]*enable[ \t]+(?:secret|password)(?>(?:[ \t]+(?:level[ \t]+\d+|0|5|7|8|9|md5|sha256|sha512|scrypt))*)[ \t]+(?!(?:<redacted>|\[REDACTED\])(?:[\s;]|$))\S+/mi,
    ~r/^[ \t]*snmp-server[ \t]+community[ \t]+(?!"<redacted>"|'<redacted>'|(?:<redacted>|\[REDACTED\])(?:\s|$))\S+/mi,
    ~r/^[ \t]*snmp-server[ \t]+host[ \t]+\S+(?>[ \t]+vrf[ \t]+\S+)?(?>[ \t]+(?:traps|informs))?(?>[ \t]+version[ \t]+(?:1|2c))?[ \t]+(?!version\b|traps\b|informs\b|vrf\b|"<redacted>"|'<redacted>'|(?:<redacted>|\[REDACTED\])(?:\s|$))\S+/mi,
    ~r/\bauth[ \t]+(?:md5|sha|sha-?256|sha-?512)[ \t]+(?!"<redacted>"|'<redacted>'|(?:<redacted>|\[REDACTED\])(?:[\s;]|$))\S+/i,
    ~r/\bpriv[ \t]+(?:des|3des|aes(?:[- \t]+(?:128|192|256))?)[ \t]+(?!"<redacted>"|'<redacted>'|(?:<redacted>|\[REDACTED\])(?:[\s;]|$))\S+/i,
    ~r/\b(?:tacacs-server|radius-server|isakmp|ikev2).*?\bkey(?>(?:[ \t]+(?:0|6|7|plaintext|ciphertext|encrypted))*)[ \t]+(?!"<redacted>"|'<redacted>'|(?:<redacted>|\[REDACTED\])(?:[\s;]|$))\S+/i,
    ~r/^[ \t]*(?:set[ \t]+)?key(?>(?:[ \t]+(?:0|5|6|7|8|9|plaintext|ciphertext|encrypted|enc))*)[ \t]+(?!"<redacted>"|'<redacted>'|(?:<redacted>|\[REDACTED\])(?:[\s;]|$))[^;\s]+/mi,
    ~r/\b(?:encrypted-password|plaintext-password|plain-text-password|area-password|domain-password|hello-password|lsp-password|admin-password(?:-hashed)?|auth-password|priv-password|client-secret|shared-secret|secret-key|authentication-key|encryption-key|key-string|api-key|passphrase|password|secret|passwd|phash|psksecret|psk|auth-pwd|priv-pwd|community-string|token)(?>(?:[ \t]+(?:ascii-text|hexadecimal|0|5|6|7|8|9|md5|sha256|sha512|scrypt|plaintext|ciphertext|encrypted|enc))*)[ \t]+(?!"<redacted>"|'<redacted>'|(?:<redacted>|\[REDACTED\])(?:[\s;]|$))[^;\s]+/mi,
    ~r/\b(?:set[ \t]+)?snmp[ \t]+community[ \t]+(?!"<redacted>"|'<redacted>'|(?:<redacted>|\[REDACTED\])(?:[\s;{]|$))[^;\s{]+/mi,
    ~r/\b(?:password|passwd|phash|secret|passphrase|psk|psksecret|community-string|pre-shared-key|preshared-key|private-key|shared-secret|wpa-pre-shared-key|wpa2-pre-shared-key|authentication-password|encryption-password|auth-pwd|priv-pwd|api-key|secret-key|token)=(?!"<redacted>"|'<redacted>'|(?:<redacted>|\[REDACTED\])(?:[\s;]|$))[^;\s]+/mi,
    ~r/\bntp[ \t]+authentication-key[ \t]+\d+[ \t]+\S+(?>(?:[ \t]+(?:0|5|6|7|8|9))*)[ \t]+(?!"<redacted>"|'<redacted>'|(?:<redacted>|\[REDACTED\])(?:[\s;]|$))[^;\s]+/i,
    ~r/<community\b[^>]*>(?:(?!<\/community>).)*?<name\b[^>]*>[ \t]*(?!<redacted>[ \t]*<\/name>|\[REDACTED\][ \t]*<\/name>)[^<\s][^<]*<\/name>/is,
    ~r/<([a-z0-9_-]*(?:secret|authentication-key|encrypted-password|pre-shared-key|preshared-key|password|passwd|phash|passphrase|psk|private-key|shared-secret|community-string|auth-pwd|priv-pwd|api-key|token)[a-z0-9_-]*)(?:\s+[^>]*)?>[ \t]*(?!<redacted>[ \t]*<\/\1>|\[REDACTED\][ \t]*<\/\1>)[^<\s][^<]*<\/\1>/i,
    ~r/"([^"\r\n]*(?:secret-key|shared-secret|client-secret|auth-key|priv-key|private-key|api-key|authentication-key|pre-shared-key|preshared-key|community[-_]string|auth[-_]pwd|priv[-_]pwd|password|passwd|phash|secret|passphrase|psk|token)[^"\r\n]*)"\s*:\s*"(?!<redacted>"|\[REDACTED\]")(?:\\.|[^"\\])+"/i
  ]

  @path_secret_keywords MapSet.new(~w(
    secret password encrypted-password plaintext-password plain-text-password
    authentication-key pre-shared-key preshared-key shared-secret key
    community community-string community_string passphrase psk psksecret
    auth-pwd priv-pwd auth-password priv-password client-secret encryption-key
    phash passwd token api-key secret-key admin-password admin-password-hashed
  ))

  @path_secret_modifiers MapSet.new(~w(
    0 5 6 7 8 9 md5 sha256 sha512 scrypt ascii-text hexadecimal
    plaintext ciphertext encrypted enc local remote key
  ))

  @spec scrub_unmodeled_stanzas(term()) :: [map()]
  def scrub_unmodeled_stanzas(stanzas) when is_list(stanzas) do
    Enum.map(stanzas, fn
      %{} = stanza ->
        orig_path = Map.get(stanza, "path") || Map.get(stanza, :path)
        orig_tag = Map.get(stanza, "tag") || Map.get(stanza, :tag)
        {scrubbed_path, redacted_segments} = scrub_path_segments(orig_path)
        scrubbed_tag = scrub_stanza_tag(orig_tag, scrubbed_path, redacted_segments)

        stanza
        |> scrub_stanza_key("raw", :raw, &scrub_stanza_raw(&1, orig_tag, scrubbed_path))
        |> scrub_stanza_key("path", :path, fn _ -> scrubbed_path end)
        |> scrub_stanza_key("tag", :tag, fn _ -> scrubbed_tag end)

      other ->
        other
    end)
  end

  def scrub_unmodeled_stanzas(_), do: []

  @spec scrub_secret_text(String.t()) :: String.t()
  def scrub_secret_text(text) when is_binary(text) do
    Enum.reduce(@scrub_patterns, text, fn {regex, replacement}, acc ->
      Regex.replace(regex, acc, replacement)
    end)
  end

  def scrub_secret_text(other), do: other

  @spec validate_redacted_ir(term()) :: :ok | {:error, term()}
  def validate_redacted_ir(ir) when is_map(ir), do: walk_ir(ir, "$")
  def validate_redacted_ir(_other), do: {:error, :invalid_ir_root}

  @spec validate_redacted_unmodeled_stanzas(term()) :: :ok | {:error, term()}
  def validate_redacted_unmodeled_stanzas(stanzas) when is_list(stanzas) do
    stanzas
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {stanza, idx}, :ok ->
      if stanza_has_unredacted_secret?(stanza) do
        {:halt, {:error, {:unredacted_secret_in_unmodeled_stanza, idx}}}
      else
        {:cont, :ok}
      end
    end)
  end

  def validate_redacted_unmodeled_stanzas(_), do: {:error, :invalid_unmodeled_stanzas}

  defp scrub_stanza_raw(raw, orig_tag, scrubbed_path) when is_binary(raw) do
    scrubbed = scrub_secret_text(raw)

    if secret_leaf_raw?(orig_tag, scrubbed_path, scrubbed) do
      if String.starts_with?(String.trim(scrubbed), "\""),
        do: ~s("<redacted>"),
        else: "<redacted>"
    else
      scrubbed
    end
  end

  defp scrub_stanza_raw(other, _orig_tag, _scrubbed_path), do: other

  defp secret_leaf_raw?(tag, path, raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    trimmed != "" and not redacted_token?(trimmed) and
      not String.starts_with?(trimmed, "{") and not String.starts_with?(trimmed, "[") and
      not String.starts_with?(trimmed, "<") and
      (not String.contains?(trimmed, " ") or Regex.match?(~r/\A"(?:\\.|[^"\\])*"\z/, trimmed)) and
      (secret_path_keyword?(tag) or path_ends_in_secret_keyword?(path))
  end

  defp secret_leaf_raw?(_, _, _), do: false

  defp scrub_path_segments(parts) when is_list(parts) do
    {rev_parts, _mode, redacted_set} =
      Enum.reduce(parts, {[], :normal, MapSet.new()}, fn part, {acc, mode, redacted} ->
        scrub_single_path_segment(part, acc, mode, redacted)
      end)

    {Enum.reverse(rev_parts), redacted_set}
  end

  defp scrub_path_segments(other), do: {other, MapSet.new()}

  defp scrub_single_path_segment(part, acc, mode, redacted) when is_binary(part) do
    norm = normalize_seg(part)

    cond do
      mode == :expect_secret and MapSet.member?(@path_secret_modifiers, norm) ->
        {[part | acc], :expect_secret, redacted}

      secret_path_keyword?(norm) ->
        {[part | acc], :expect_secret, redacted}

      mode == :expect_secret ->
        redacted =
          redacted
          |> MapSet.put(part)
          |> MapSet.put(part |> String.trim("\"") |> String.trim("'"))

        {["<redacted>" | acc], :expect_secret, redacted}

      true ->
        {[scrub_secret_text(part) | acc], :normal, redacted}
    end
  end

  defp scrub_single_path_segment(part, acc, mode, redacted), do: {[part | acc], mode, redacted}

  defp scrub_stanza_tag(tag, scrubbed_path, redacted_segments) when is_binary(tag) do
    trimmed = tag |> String.trim("\"") |> String.trim("'")

    cond do
      MapSet.member?(redacted_segments, tag) or MapSet.member?(redacted_segments, trimmed) ->
        "<redacted>"

      path_expects_secret_tag?(scrubbed_path) and not redacted_token?(tag) and
          not secret_path_keyword?(trimmed) ->
        "<redacted>"

      true ->
        scrub_secret_text(tag)
    end
  end

  defp scrub_stanza_tag(other, _scrubbed_path, _redacted_segments), do: other

  defp scrub_stanza_key(stanza, str_key, atom_key, fun) do
    cond do
      Map.has_key?(stanza, str_key) -> Map.update!(stanza, str_key, fun)
      Map.has_key?(stanza, atom_key) -> Map.update!(stanza, atom_key, fun)
      true -> stanza
    end
  end

  defp stanza_has_unredacted_secret?(%{} = stanza) do
    path = Map.get(stanza, "path") || Map.get(stanza, :path) || []
    tag = Map.get(stanza, "tag") || Map.get(stanza, :tag)
    raw = Map.get(stanza, "raw") || Map.get(stanza, :raw)
    strings = stanza_strings(stanza)

    Enum.any?(strings, fn s -> Enum.any?(@unredacted_raw_patterns, &Regex.match?(&1, s)) end) or
      unredacted_secret_tag?(path, tag) or
      secret_leaf_raw?(tag, path, raw)
  end

  defp stanza_has_unredacted_secret?(_), do: false

  defp stanza_strings(%{} = stanza) do
    raw = Map.get(stanza, "raw") || Map.get(stanza, :raw)
    path = Map.get(stanza, "path") || Map.get(stanza, :path) || []
    tag = Map.get(stanza, "tag") || Map.get(stanza, :tag)
    path_bins = if is_list(path), do: Enum.filter(path, &is_binary/1), else: []
    joined = if path_bins == [], do: [], else: [Enum.join(path_bins, " ")]

    joined_with_tag =
      if path_bins != [] and is_binary(tag) and tag != "" and
           tag != List.last(path_bins) and not secret_path_keyword?(tag) and
           not redacted_token?(tag),
         do: ["#{Enum.join(path_bins, " ")} #{tag}"],
         else: []

    raw_list = if is_binary(raw), do: [raw], else: []
    tag_list = if is_binary(tag), do: [tag], else: []
    raw_list ++ path_bins ++ joined ++ joined_with_tag ++ tag_list
  end

  defp unredacted_secret_tag?(path, tag) when is_list(path) and is_binary(tag) and tag != "" do
    trimmed = normalize_seg(tag)

    path_expects_secret_tag?(path) and not redacted_token?(tag) and
      not secret_path_keyword?(trimmed) and
      not MapSet.member?(@path_secret_modifiers, trimmed)
  end

  defp unredacted_secret_tag?(_path, _tag), do: false

  defp path_expects_secret_tag?(path) when is_list(path) do
    path
    |> Enum.filter(&is_binary/1)
    |> Enum.reverse()
    |> Enum.drop_while(
      &(redacted_token?(&1) or MapSet.member?(@path_secret_modifiers, normalize_seg(&1)))
    )
    |> case do
      [head | _] -> secret_path_keyword?(head)
      [] -> false
    end
  end

  defp path_expects_secret_tag?(_), do: false

  defp path_ends_in_secret_keyword?(path) when is_list(path) do
    case List.last(Enum.filter(path, &is_binary/1)) do
      nil -> false
      last -> secret_path_keyword?(last)
    end
  end

  defp path_ends_in_secret_keyword?(_), do: false

  defp secret_path_keyword?(val) when is_binary(val) do
    norm = normalize_seg(val)

    not String.contains?(norm, " ") and
      (MapSet.member?(@path_secret_keywords, norm) or
         (not String.ends_with?(norm, "_meta") and not String.ends_with?(norm, "-meta") and
            Regex.match?(
              ~r/(?:^|[-_])(?:password|passwd|phash|secret|passphrase|psk|psksecret|community[-_]string|auth[-_]pwd|priv[-_]pwd|pre[-_]shared[-_]key|preshared[-_]key|private[-_]key|auth[-_]key|priv[-_]key|api[-_]key|secret[-_]key|authentication[-_]key|token)(?:[-_]hashed|[-_]encrypted|[-_]plaintext)?$/i,
              norm
            )))
  end

  defp secret_path_keyword?(_), do: false

  defp normalize_seg(seg),
    do: seg |> String.trim() |> String.trim("\"") |> String.trim("'") |> String.downcase()

  defp redacted_token?(val) when is_binary(val),
    do: normalize_seg(val) in ["<redacted>", "[redacted]"]

  defp redacted_token?(_), do: false

  defp walk_ir(map, path) when is_map(map) do
    Enum.reduce_while(map, :ok, fn {raw_key, val}, :ok ->
      key = to_string(raw_key)
      normalized = normalize_secret_key(key)
      next_path = "#{path}.#{key}"

      cond do
        forbidden_raw_secret_key?(normalized) ->
          {:halt, {:error, {:unredacted_secret_field, next_path}}}

        MapSet.member?(@meta_secret_keys, normalized) ->
          case validate_secret_meta(val, next_path) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end

        normalized == "unmodeled_stanzas" ->
          case validate_redacted_unmodeled_stanzas(val) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end

        true ->
          case walk_ir_value(val, next_path) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
      end
    end)
  end

  defp forbidden_raw_secret_key?(normalized) do
    MapSet.member?(@forbidden_raw_secret_keys, normalized) or
      (not String.ends_with?(normalized, "_meta") and
         Regex.match?(@forbidden_secret_key_regex, normalized))
  end

  defp normalize_secret_key(key) do
    key
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1_\\2")
    |> String.replace("-", "_")
    |> String.downcase()
  end

  defp walk_ir_value(map, path) when is_map(map), do: walk_ir(map, path)

  defp walk_ir_value(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {item, idx}, :ok ->
      case walk_ir_value(item, "#{path}[#{idx}]") do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp walk_ir_value(_scalar, _path), do: :ok

  defp validate_secret_meta(meta, path) when is_map(meta) do
    keys = meta |> Map.keys() |> MapSet.new(&to_string/1)
    prefix = Map.get(meta, "sha256_prefix") || Map.get(meta, :sha256_prefix)
    present = Map.get(meta, "present") || Map.get(meta, :present)

    cond do
      not MapSet.subset?(keys, @allowed_meta_fields) ->
        {:error, {:invalid_secret_meta_keys, path}}

      present != true ->
        {:error, {:invalid_secret_meta_present, path}}

      not (is_binary(prefix) and Regex.match?(~r/\A[0-9a-f]{8,16}\z/, prefix)) ->
        {:error, {:invalid_secret_meta_prefix, path}}

      true ->
        :ok
    end
  end

  defp validate_secret_meta(_other, path), do: {:error, {:invalid_secret_meta, path}}
end
