defmodule ServiceRadar.Observability.SnmpCommunityScrub.WarehouseMask do
  @moduledoc """
  Builds SQL from positions and a fixed mask, never from a trap's text.

  A single event can repeat unrelated traps. When only one source has been
  read, the rest of the document can still contain another community. Leave
  those bytes on the server, so each sweep can commit its own edit without
  disclosing the others in statement logs or retaining evidence in job args.
  """

  alias ServiceRadar.Logging.ExactJson

  # An invalid UTF-8 byte cannot occur in a JSON document. It marks the
  # removal of a forwarded varbind's raw field, without inserting new text.
  @drop <<255>>
  @parts ~r/(?:\[REDACTED\]|\xFF)/
  @token ~r/"(?:[^"\\]++|\\.)*+"|-?[0-9][0-9.eE+-]*|true|false|null/

  # The log and event fields are VARCHAR(1048576). An UPDATE can report
  # success even when expanding a short value past this limit.
  @column_bytes 1_048_576

  @doc "Build a mask-only edit or refuse a change that cannot be reproduced."
  def expression(name, text, clean, type) when is_binary(text) and is_binary(clean) do
    with true <- String.valid?(text) and String.valid?(clean),
         {:ok, replacement} <- replacement(text, clean, type),
         true <- fits_column?(replacement),
         {:ok, pieces} <- spans(text, replacement) do
      {:ok, sql(name, pieces)}
    else
      _ -> :refused
    end
  end

  def expression(_, _, _, _), do: :refused

  defp fits_column?(text) when byte_size(text) <= @column_bytes, do: true

  defp fits_column?(text) do
    byte_size(:binary.replace(text, @drop, "", [:global])) <= @column_bytes
  end

  defp spans(text, replacement) do
    with [first | [_ | _] = rest] <- Regex.split(@parts, replacement, include_captures: true),
         true <- String.starts_with?(text, first) do
      {tail, state} = keep(text, 0, byte_size(first), {1, []})
      slices(tail, rest, state)
    else
      _ -> :refused
    end
  end

  # Keep the original JSON order, whitespace, escapes and numeric precision.
  # Only changed scalar tokens are re-encoded. Check the reconstructed value
  # against the full intended document before deriving any offsets.
  defp replacement(text, clean, :json_text) do
    with {:ok, old} <- Jason.decode(text, objects: :ordered_objects, floats: :decimals),
         {:ok, new} <- ExactJson.decode(clean),
         tokens = Regex.scan(@token, text, return: :index, capture: :first),
         {[], _, _, _} = result <- walk(old, new, {tokens, text, 0, []}),
         replacement = assemble(result),
         {:ok, ^new} <- ExactJson.decode(:binary.replace(replacement, @drop, "", [:global])) do
      {:ok, replacement}
    else
      _ -> :refused
    end
  end

  defp replacement(_, clean, :text), do: {:ok, clean}

  defp walk(%Jason.OrderedObject{values: fields}, new, state) when is_map(new) do
    Enum.reduce(fields, state, fn
      {"raw", value}, state when is_binary(value) and not is_map_key(new, "raw") ->
        drop_raw(state)

      {key, value}, state ->
        walk(value, Map.get(new, key), walk(key, key, state))
    end)
  end

  defp walk(list, new, state) when is_list(list) and is_list(new) do
    Enum.zip_reduce(list, new, state, &walk/3)
  end

  defp walk(value, value, {[_ | tokens], text, start, output}), do: {tokens, text, start, output}

  defp walk(old, new, {[[{pos, size}] | tokens], text, start, output})
       when is_binary(old) and is_binary(new) do
    kept = binary_part(text, start, pos - start)
    raw = binary_part(text, pos, size)
    {tokens, text, pos + size, [output, kept, encoded(raw, old, new)]}
  end

  defp walk(_, _, _), do: :refused

  # A Unicode escape, a surrogate pair or an escaped slash can be spelled
  # differently by the encoder. Reuse the original spelling around the edit.
  defp encoded(raw, old, new) do
    with true <- raw != Jason.encode!(old),
         {:ok, pieces} <- spans(old, new) do
      {body, _} = Enum.map_reduce(pieces, {binary_part(raw, 1, byte_size(raw) - 2), 1}, &spell/2)
      [?", body, ?"]
    else
      _ -> Jason.encode!(new)
    end
  end

  defp spell(:mask, state), do: {"[REDACTED]", state}

  defp spell({start, count}, {text, pos}) do
    first = skip_chars(text, start - pos)
    tail = skip_chars(first, count)
    {binary_part(first, 0, byte_size(first) - byte_size(tail)), {tail, start + count}}
  end

  defp skip_chars(rest, 0), do: rest

  defp skip_chars(<<"\\u", high, next, _::binary-size(8), tail::binary>>, n)
       when high in ~c"dD" and next in ~c"89aAbB",
       do: skip_chars(tail, n - 1)

  defp skip_chars(<<"\\u", _::32, tail::binary>>, n), do: skip_chars(tail, n - 1)
  defp skip_chars(<<"\\", _, tail::binary>>, n), do: skip_chars(tail, n - 1)
  defp skip_chars(<<_::utf8, tail::binary>>, n), do: skip_chars(tail, n - 1)

  defp drop_raw({[[{key, _}], [{value, length}] | rest], text, start, output}) do
    # Remove the preceding comma, or the following one for a first field.
    before = binary_part(text, start, key - start)
    stop = value + length
    after_value = binary_part(text, stop, byte_size(text) - stop)
    kept = String.replace(before, ~r/,\s*\z/, "")

    following =
      if kept == before, do: String.replace(after_value, ~r/^\s*,/, ""), else: after_value

    {rest, text, byte_size(text) - byte_size(following), [output, kept, @drop]}
  end

  defp drop_raw(_), do: :refused

  defp assemble({[], text, start, output}),
    do: IO.iodata_to_binary([output, binary_part(text, start, byte_size(text) - start)])

  # The first and last pieces are anchored. Interior pieces must occur in
  # order. An empty piece means adjacent masks. The concatenation therefore
  # reproduces the exact requested text even for repeated substrings.
  defp slices(text, [edit, last], state) do
    if String.ends_with?(text, last) do
      size = byte_size(last)
      {"", {_, parts}} = keep(text, byte_size(text) - size, size, edit(edit, state))
      {:ok, Enum.reverse(parts)}
    else
      :refused
    end
  end

  defp slices(text, [edit, "" | rest], state), do: slices(text, rest, edit(edit, state))

  defp slices(text, [edit, piece | rest], state) do
    case :binary.match(text, piece) do
      {pos, size} ->
        {tail, state} = keep(text, pos, size, edit(edit, state))
        slices(tail, rest, state)

      :nomatch ->
        :refused
    end
  end

  defp edit(@drop, state), do: state
  defp edit("[REDACTED]", {pos, parts}), do: {pos, [:mask | parts]}

  defp keep(text, skip, size, {pos, parts}) do
    <<discard::binary-size(^skip), kept::binary-size(^size), tail::binary>> = text
    # SUBSTR counts Unicode code points, not bytes or grapheme clusters.
    start = pos + codepoints(discard, 0)
    count = codepoints(kept, 0)
    next = if count == 0, do: parts, else: [{start, count} | parts]
    {tail, {start + count, next}}
  end

  defp codepoints("", n), do: n
  defp codepoints(<<_::utf8, rest::binary>>, n), do: codepoints(rest, n + 1)

  defp sql(_name, [:mask]), do: "'[REDACTED]'"

  defp sql(name, parts) do
    pieces =
      Enum.map_join(parts, ", ", fn
        :mask -> "'[REDACTED]'"
        {start, count} -> "substr(`#{name}`, #{start}, #{count})"
      end)

    "concat(#{pieces})"
  end
end
