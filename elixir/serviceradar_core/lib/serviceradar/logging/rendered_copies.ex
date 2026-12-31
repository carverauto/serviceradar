defmodule ServiceRadar.Logging.RenderedCopies do
  @moduledoc """
  Redacts a deduplication key that a template made from the fields of an alert.

  The template can put words around a field, and change it with one or two of the filters
  `upper`, `lower`, `url_encode` and `json`. The key then shows a community in a form in
  which nothing else finds it. The row holds the alert as well, so each field that
  redaction changed there is looked for in the key, in every form, and replaced by the
  same form of the redacted field. A key made from the redacted alert is then the same key.

  A field can also be cut, by `truncate` or by the longest key. The key shows that, and what
  stands in front of the cut is then the beginning of a field.
  """

  alias ServiceRadar.Logging.SecretRedaction

  # What stands behind a cut: of `truncate`, and of a key that was too long
  # (`ServiceRadar.Notifications.Dedupe`).
  @cut ~r/(?=\.\.\.|#[0-9a-f]{16}\z)/

  @doc "Replaces in `key` the fields that differ between `record` and `redacted`."
  @spec redact(String.t(), term(), term()) :: String.t()
  def redact(key, record, redacted) do
    # A longer field first, because it can hold a shorter one.
    forms =
      record
      |> changed(redacted)
      |> Enum.uniq()
      |> Enum.sort_by(fn {field, _redacted} -> byte_size(field) end, :desc)
      |> Enum.flat_map(&forms/1)

    key = Enum.reduce(forms, key, fn {form, clean}, key -> String.replace(key, form, clean) end)

    # A field can hold "..." itself, so all of the key in front of a cut is compared. The last
    # cut comes first: a field that ends there can reach across the ones before it.
    {key, _begins} =
      @cut
      |> Regex.scan(key, return: :index)
      |> List.flatten()
      |> Enum.reverse()
      |> Enum.reduce({key, byte_size(key)}, fn {at, 0}, {key, begins} ->
        if at <= begins, do: replace_end(key, at, forms, begins), else: {key, begins}
      end)

    key
  end

  defp forms({field, redacted}) do
    filters = [
      &Function.identity/1,
      &String.upcase/1,
      &String.downcase/1,
      &URI.encode_www_form/1,
      &Jason.encode!/1
    ]

    for first <- filters, second <- filters, uniq: true do
      {field |> first.() |> second.(), redacted |> first.() |> second.()}
    end
  end

  # What stands in front of a cut at `at` can be the beginning of a field. The one that shows
  # the most of itself is it. Returns also where it begins.
  defp replace_end(key, at, forms, begins) do
    <<text::binary-size(^at), behind::binary>> = key

    {shown, before, {form, clean}} =
      forms
      |> Enum.map(fn {form, clean} ->
        before = :binary.longest_common_prefix([form, clean])
        {shown(form, text, before), before, {form, clean}}
      end)
      |> Enum.max_by(&elem(&1, 0), fn -> {0, 0, {"", ""}} end)

    if shown == 0 do
      {key, begins}
    else
      part = shown_part(form, clean, before, shown)
      {binary_part(text, 0, at - shown) <> part <> behind, at - shown}
    end
  end

  # Only a part that reaches behind the first difference shows something of the community.
  defp shown(form, text, before) do
    Enum.find(
      min(byte_size(form), byte_size(text))..(before + 1)//-1,
      0,
      &String.ends_with?(text, binary_part(form, 0, &1))
    )
  end

  # What a copy that shows the first `shown` bytes of `form` shows of the redacted form. A cut
  # inside of the community keeps the whole marker.
  defp shown_part(form, clean, before, shown) do
    behind =
      min(
        :binary.longest_common_suffix([form, clean]),
        min(byte_size(form), byte_size(clean)) - before
      )

    left = max(shown - (byte_size(form) - behind), 0)
    binary_part(clean, 0, byte_size(clean) - behind + left)
  end

  defp changed(same, same), do: []

  defp changed(record, redacted) when is_map(record) and is_map(redacted) do
    for {name, value} <- record,
        is_map_key(redacted, name),
        pair <- changed(value, redacted[name]),
        do: pair
  end

  defp changed(record, redacted) when is_list(record) and is_list(redacted),
    do:
      record
      |> Enum.zip(redacted)
      |> Enum.flat_map(fn {value, clean} -> changed(value, clean) end)

  # A community alone can be any word of the key.
  defp changed(field, redacted) when is_binary(field) and is_binary(redacted) do
    if redacted in [SecretRedaction.redacted(), SecretRedaction.withheld_text()],
      do: [],
      else: [{field, redacted}]
  end

  defp changed(_value, _redacted), do: []
end
