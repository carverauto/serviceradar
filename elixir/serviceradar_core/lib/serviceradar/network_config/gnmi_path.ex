defmodule ServiceRadar.NetworkConfig.GnmiPath do
  @moduledoc """
  Strict gNMI / RFC 7951 path parsing, static origin validation, key escaping,
  path joining, and structured JSON subtree lookup for OpenConfig/YANG NCM.
  """

  @element_name_regex ~r/\A[A-Za-z_][A-Za-z0-9_.:-]*\z/
  @key_name_regex ~r/\A[A-Za-z_][A-Za-z0-9_.-]*\z/
  @origin_regex ~r/\A[A-Za-z_][A-Za-z0-9_.-]*\z/
  @identityref_keys MapSet.new(~w(identifier type protocol afi-safi-name address-family))

  @doc "Validate a static gNMI origin string (empty or YANG identifier; variables rejected)."
  @spec validate_origin(term()) :: :ok | {:error, String.t()}
  def validate_origin(nil), do: :ok
  def validate_origin(""), do: :ok

  def validate_origin(origin) when is_binary(origin) do
    cond do
      String.contains?(origin, ["\n", "\r", "\0", "$"]) ->
        {:error, "gnmi origin must be a static literal without variables or control characters"}

      Regex.match?(@origin_regex, origin) ->
        :ok

      true ->
        {:error, "invalid gNMI origin '#{origin}'"}
    end
  end

  def validate_origin(_), do: {:error, "gnmi origin must be a string"}

  @doc "Resolve an explicit origin (preserving empty string) or fall back to `default_origin` when omitted (`nil`)."
  @spec resolve_origin(term(), String.t()) :: String.t()
  def resolve_origin(origin, default_origin \\ "openconfig")
  def resolve_origin(origin, _default_origin) when is_binary(origin), do: origin
  def resolve_origin(nil, default_origin) when is_binary(default_origin), do: default_origin
  def resolve_origin(nil, _default_origin), do: "openconfig"
  def resolve_origin(_, default_origin) when is_binary(default_origin), do: default_origin
  def resolve_origin(_, _default_origin), do: "openconfig"

  @doc "Fetch an origin field from a map, preserving explicit `\"\"` and falling back only when omitted or `nil`."
  @spec fetch_origin(map(), String.t() | atom(), String.t()) :: String.t()
  def fetch_origin(map, key, default_origin \\ "openconfig") when is_map(map) do
    str_key = if is_atom(key), do: Atom.to_string(key), else: key

    atom_key =
      if is_atom(key) do
        key
      else
        try do
          String.to_existing_atom(key)
        rescue
          ArgumentError -> nil
        end
      end

    cond do
      Map.has_key?(map, str_key) ->
        resolve_origin(Map.get(map, str_key), default_origin)

      atom_key && Map.has_key?(map, atom_key) ->
        resolve_origin(Map.get(map, atom_key), default_origin)

      true ->
        resolve_origin(nil, default_origin)
    end
  end

  @doc "Validate a single gNMI path string, rejecting NUL/newlines/unclosed brackets."
  @spec validate_path_syntax(term()) :: :ok | {:error, String.t()}
  def validate_path_syntax(path) when is_binary(path) do
    case parse_path_segments(path) do
      {:ok, _segments} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def validate_path_syntax(_), do: {:error, "gnmi path must be a string"}

  @doc "Escape a single gNMI path key value consistently across Elixir, Go, and Rust."
  @spec escape_path_key(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def escape_path_key(value) when is_binary(value) do
    if String.contains?(value, ["\n", "\r", "\0"]) do
      {:error, "path key value must not contain newlines or NUL bytes"}
    else
      escaped =
        value
        |> String.replace("\\", "\\\\")
        |> String.replace("]", "\\]")
        |> String.replace("[", "\\[")
        |> String.replace("/", "\\/")
        |> String.replace("=", "\\=")

      {:ok, escaped}
    end
  end

  @doc "Ensure an element name matches static YANG identifier syntax."
  @spec ensure_valid_element_name(String.t()) :: :ok | {:error, String.t()}
  def ensure_valid_element_name(name) do
    if Regex.match?(@element_name_regex, name) do
      :ok
    else
      {:error, "invalid gNMI path element name '#{name}'"}
    end
  end

  @doc "Parse a gNMI path string into structured `[%{name: ..., keys: [...]}]` segments."
  @spec parse_path_segments(String.t()) :: {:ok, [map()]} | {:error, String.t()}
  def parse_path_segments(path) when is_binary(path) do
    trimmed = String.trim(path)

    cond do
      trimmed == "" ->
        {:error, "gnmi path must not be empty"}

      String.contains?(trimmed, ["\n", "\r", "\0"]) ->
        {:error, "gnmi path must not contain newlines or NUL bytes"}

      not String.starts_with?(trimmed, "/") ->
        {:error, "gnmi path must start with '/'"}

      trimmed == "/" ->
        {:ok, []}

      String.starts_with?(trimmed, "//") ->
        {:error, "gnmi path must not contain empty segments"}

      true ->
        raw = binary_part(trimmed, 1, byte_size(trimmed) - 1)
        parse_segments_loop(raw, [])
    end
  end

  def parse_path_segments(_), do: {:error, "gnmi path must be a string"}

  @doc "Format parsed segments back into a canonical path string."
  @spec format_segments([map()]) :: String.t()
  def format_segments([]), do: "/"

  def format_segments(segments) when is_list(segments) do
    "/" <>
      Enum.map_join(segments, "/", fn %{name: name, keys: keys} ->
        key_str =
          keys
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map_join(fn {k, v} ->
            {:ok, esc} = escape_path_key(v)
            "[#{k}=#{esc}]"
          end)

        name <> key_str
      end)
  end

  @doc "Canonicalize a path string by parsing and re-formatting segments."
  @spec canonical_path(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def canonical_path(path) when is_binary(path) do
    with {:ok, segs} <- parse_path_segments(path) do
      {:ok, format_segments(segs)}
    end
  end

  @doc "Join a notification prefix path and relative update path."
  @spec join_paths(String.t() | nil, String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def join_paths(prefix, rel) do
    with {:ok, p_segs} <- parse_optional_path(prefix),
         {:ok, r_segs} <- parse_optional_path(rel) do
      {:ok, format_segments(p_segs ++ r_segs)}
    end
  end

  @doc "Return true when `prefix_segs` matches the leading segments of `target_segs`."
  @spec segments_prefix_match?([map()], [map()]) :: boolean()
  def segments_prefix_match?(prefix_segs, target_segs)
      when length(target_segs) >= length(prefix_segs) do
    prefix_segs
    |> Enum.zip(Enum.take(target_segs, length(prefix_segs)))
    |> Enum.all?(fn {a, b} ->
      segment_name_matches?(a.name, b.name) and
        (a.keys == [] or exact_keys_match?(a.keys, b.keys))
    end)
  end

  def segments_prefix_match?(_, _), do: false

  @doc "Return true when two segment lists match in length, names, and exact key selectors."
  @spec exact_segments_match?([map()], [map()]) :: boolean()
  def exact_segments_match?(a, b) when length(a) == length(b) do
    a
    |> Enum.zip(b)
    |> Enum.all?(fn {sa, sb} ->
      segment_name_matches?(sa.name, sb.name) and exact_keys_match?(sa.keys, sb.keys)
    end)
  end

  def exact_segments_match?(_, _), do: false

  @doc "Return true when two key selector lists match exactly."
  @spec exact_keys_match?([{String.t(), String.t()}], [{String.t(), String.t()}]) :: boolean()
  def exact_keys_match?(a, b) when length(a) == length(b) do
    Enum.all?(a, fn {ka, va} ->
      Enum.any?(b, fn {kb, vb} -> ka == kb and key_value_matches?(ka, va, vb) end)
    end)
  end

  def exact_keys_match?(_, _), do: false

  @doc "Return true when two path segment names refer to the same YANG node."
  @spec segment_name_matches?(String.t(), String.t()) :: boolean()
  def segment_name_matches?(a, b) do
    if a == b do
      true
    else
      {ma, la} = split_mod(a)
      {mb, lb} = split_mod(b)
      la == lb and (is_nil(ma) or is_nil(mb) or ma == mb)
    end
  end

  @doc "Find a JSON list element matching all key selectors."
  @spec lookup_list_elem(term(), [{String.t(), String.t()}]) :: {:ok, map()} | :error
  def lookup_list_elem(list, keys), do: find_list_elem(list, keys)

  @doc "Walk a decoded JSON_IETF map by parsed gNMI path segments."
  @spec lookup_json_path(term(), String.t()) :: {:ok, term()} | :error
  def lookup_json_path(root, path) do
    case parse_path_segments(path) do
      {:ok, segments} -> lookup_segments(root, segments)
      _ -> :error
    end
  end

  @doc "Walk a decoded JSON_IETF node by pre-parsed segments."
  @spec lookup_segments(term(), [map()]) :: {:ok, term()} | :error
  def lookup_segments(node, []), do: {:ok, node}

  def lookup_segments(node, [%{name: name, keys: keys} | rest])
      when is_map(node) and not is_struct(node) do
    case find_matching_key(node, name) do
      {:ok, child} ->
        if keys == [] do
          lookup_segments(child, rest)
        else
          with {:ok, matched} <- find_list_elem(child, keys) do
            lookup_segments(matched, rest)
          end
        end

      :error ->
        :error
    end
  end

  def lookup_segments(_, _), do: :error

  defp parse_optional_path(nil), do: {:ok, []}
  defp parse_optional_path(""), do: {:ok, []}
  defp parse_optional_path("/"), do: {:ok, []}
  defp parse_optional_path(p) when is_binary(p), do: parse_path_segments(p)
  defp parse_optional_path(_), do: {:error, "gnmi path must be a string"}

  defp parse_segments_loop("", acc), do: {:ok, Enum.reverse(acc)}

  defp parse_segments_loop(rest, acc) do
    {name, after_name} = take_until(rest, ["/", "["])

    if Regex.match?(@element_name_regex, name) do
      with {:ok, keys, after_keys} <- parse_keys(after_name, []) do
        seg = %{name: name, keys: keys}

        case after_keys do
          "" -> {:ok, Enum.reverse([seg | acc])}
          "/" <> next when next != "" -> parse_segments_loop(next, [seg | acc])
          "/" -> {:error, "gnmi path must not end with a trailing slash"}
          other -> {:error, "unexpected trailing path syntax '#{other}'"}
        end
      end
    else
      {:error, "invalid gNMI path element name '#{name}'"}
    end
  end

  defp parse_keys("[" <> rest, acc) do
    {key_name, after_key} = take_until(rest, ["="])

    cond do
      not Regex.match?(@key_name_regex, key_name) ->
        {:error, "invalid gNMI path key name '#{key_name}'"}

      not String.starts_with?(after_key, "=") ->
        {:error, "missing '=' in gNMI path key selector"}

      Enum.any?(acc, fn {existing, _} -> existing == key_name end) ->
        {:error, "duplicate gNMI path key '#{key_name}'"}

      true ->
        tail_raw = binary_part(after_key, 1, byte_size(after_key) - 1)

        with {:ok, key_val, tail} <- take_key_value(tail_raw, "") do
          parse_keys(tail, [{key_name, key_val} | acc])
        end
    end
  end

  defp parse_keys(rest, acc), do: {:ok, Enum.reverse(acc), rest}

  defp take_key_value("", _acc), do: {:error, "unclosed '[' in gNMI path key selector"}
  defp take_key_value("]" <> rest, acc), do: {:ok, acc, rest}

  defp take_key_value("\\" <> rest, acc) when byte_size(rest) > 0 do
    <<ch::utf8, tail::binary>> = rest
    take_key_value(tail, acc <> <<ch::utf8>>)
  end

  defp take_key_value("\\", _acc), do: {:error, "dangling escape in gNMI path key selector"}

  defp take_key_value(<<ch::utf8, tail::binary>>, acc) do
    take_key_value(tail, acc <> <<ch::utf8>>)
  end

  defp take_until(str, stops), do: do_take_until(str, stops, "")

  defp do_take_until("", _stops, acc), do: {acc, ""}

  defp do_take_until(<<ch::utf8, tail::binary>> = full, stops, acc) do
    s = <<ch::utf8>>
    if s in stops, do: {acc, full}, else: do_take_until(tail, stops, acc <> s)
  end

  @doc "Find a JSON object field matching an exact or RFC 7951 module-qualified name."
  @spec find_matching_key(map(), String.t()) :: {:ok, term()} | :error
  def find_matching_key(map, name) when is_map(map) and not is_struct(map) do
    if Map.has_key?(map, name) do
      {:ok, Map.fetch!(map, name)}
    else
      {wanted_mod, local} = split_mod(name)

      if wanted_mod do
        Map.fetch(map, local)
      else
        case Enum.filter(map, fn {k, _} -> elem(split_mod(k), 1) == local end) do
          [{_k, v}] -> {:ok, v}
          _ -> :error
        end
      end
    end
  end

  def find_matching_key(_, _), do: :error

  @doc "Return the matching key name in a map for an exact or module-qualified YANG name."
  @spec matching_map_key(map(), String.t()) :: {:ok, String.t()} | :error
  def matching_map_key(map, name) when is_map(map) and not is_struct(map) do
    if Map.has_key?(map, name) do
      {:ok, name}
    else
      {wanted_mod, local} = split_mod(name)

      if wanted_mod do
        if Map.has_key?(map, local), do: {:ok, local}, else: :error
      else
        case Enum.filter(Map.keys(map), &(elem(split_mod(&1), 1) == local)) do
          [k] -> {:ok, k}
          _ -> :error
        end
      end
    end
  end

  def matching_map_key(_, _), do: :error

  defp find_list_elem(list, keys) when is_list(list) do
    case Enum.find(list, fn
           item when is_map(item) and not is_struct(item) ->
             Enum.all?(keys, fn {k, v} ->
               case find_matching_key(item, k) do
                 {:ok, actual} when not is_nil(actual) ->
                   key_value_matches?(k, to_string(actual), v)

                 _ ->
                   false
               end
             end)

           _ ->
             false
         end) do
      nil -> :error
      item -> {:ok, item}
    end
  end

  defp find_list_elem(_, _), do: :error

  @doc "Compare a YANG list key value against a path selector, normalizing identityref prefixes."
  @spec key_value_matches?(String.t(), String.t(), String.t()) :: boolean()
  def key_value_matches?(key_name, got, want) do
    if got == want do
      true
    else
      local_key = elem(split_mod(key_name), 1)

      if MapSet.member?(@identityref_keys, local_key) do
        {gm, gl} = split_mod(got)
        {wm, wl} = split_mod(want)
        gl == wl and (is_nil(gm) or is_nil(wm) or gm == wm)
      else
        false
      end
    end
  end

  defp split_mod(name) when is_binary(name) do
    case String.split(name, ":", parts: 2) do
      [mod, local] when mod != "" and local != "" ->
        if Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_-]*\z/, mod) and not String.contains?(local, ":"),
          do: {mod, local},
          else: {nil, name}

      _ ->
        {nil, name}
    end
  end
end
