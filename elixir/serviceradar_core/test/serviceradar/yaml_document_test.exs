defmodule ServiceRadar.YAMLDocumentTest do
  @moduledoc """
  Limits on a decoded YAML document.
  """

  use ExUnit.Case, async: true

  alias ServiceRadar.YAMLDocument

  @limits [max_heap_words: 8_000_000, timeout_ms: 15_000, max_decoded_bytes: 100_000]

  test "a repeated string counts once for every place it appears" do
    text = String.duplicate("x", 40_000)

    assert {:ok, %{"a" => ^text, "b" => [^text]}} =
             YAMLDocument.decode("a: &a #{text}\nb:\n  - *a\n", @limits)

    assert {:error, :bounded} =
             YAMLDocument.decode("a: &a #{text}\nb:\n  - *a\n  - *a\n", @limits)
  end

  test "a mapping used as a key counts with everything it repeats" do
    text = String.duplicate("x", 40_000)

    assert {:error, :bounded} =
             YAMLDocument.decode("a: &a #{text}\n? b: *a\n  c: *a\n: 1\n", @limits)
  end

  test "a decode that outgrows its heap is stopped" do
    yaml = String.duplicate("- 1\n", 10_000)

    assert {:ok, [1 | _]} = YAMLDocument.decode(yaml, @limits)

    assert {:error, :bounded} =
             YAMLDocument.decode(yaml, Keyword.put(@limits, :max_heap_words, 50_000))
  end

  test "input that is not YAML is an error, not a limit" do
    assert {:error, %YamlElixir.ParsingError{}} = YAMLDocument.decode("a: [", @limits)
  end
end
