defmodule ServiceRadar.Inventory.PackageVersions.Rpm do
  @moduledoc """
  Compares rpm package versions (`[epoch:]version[-release]`) with the ordering
  of rpm's own `rpmvercmp`.

  A missing epoch is epoch 0. When only one side has a release, the releases
  are not compared.
  """

  @type ordering :: :lt | :eq | :gt

  @spec compare(String.t(), String.t()) :: {:ok, ordering()} | {:error, :invalid_version}
  def compare(left, right) when is_binary(left) and is_binary(right) do
    with {:ok, left} <- parse(left),
         {:ok, right} <- parse(right) do
      {:ok, compare_parsed(left, right)}
    end
  end

  def compare(_left, _right), do: {:error, :invalid_version}

  @doc "The newest of `versions`, or an error when one of them is not a version."
  @spec newest([String.t() | nil, ...]) :: {:ok, String.t()} | {:error, :invalid_version}
  def newest(versions) do
    if Enum.all?(versions, &match?({:ok, _parsed}, parse(&1))),
      do: {:ok, Enum.max(versions, &(compare(&1, &2) != {:ok, :lt}))},
      else: {:error, :invalid_version}
  end

  @doc "Splits a version into epoch, version and release. `epoch` is nil when it is not stated."
  @spec parse(String.t() | nil) ::
          {:ok, %{epoch: non_neg_integer() | nil, version: String.t(), release: String.t() | nil}}
          | {:error, :invalid_version}
  def parse(text) when is_binary(text) do
    case Regex.run(~r/\A(?:(\d+):)?([^\s:-]+)(?:-([^\s:-]+))?\z/, text, capture: :all_but_first) do
      [epoch, version] ->
        {:ok, %{epoch: epoch(epoch), version: version, release: nil}}

      [epoch, version, release] ->
        {:ok, %{epoch: epoch(epoch), version: version, release: release}}

      nil ->
        {:error, :invalid_version}
    end
  end

  def parse(_text), do: {:error, :invalid_version}

  defp epoch(""), do: nil
  defp epoch(digits), do: String.to_integer(digits)

  defp compare_parsed(left, right) do
    with :eq <- compare_terms(left.epoch || 0, right.epoch || 0),
         :eq <- compare_segments(left.version, right.version) do
      if left.release && right.release,
        do: compare_segments(left.release, right.release),
        else: :eq
    end
  end

  # Walks both strings segment by segment. A segment is a run of digits or a run
  # of letters; every other character only separates segments, except `~`, which
  # sorts before everything, even the end, and `^`, which sorts after the end
  # but before any further segment.
  defp compare_segments(left, right) do
    left = skip_separators(left)
    right = skip_separators(right)

    case {left, right} do
      {"~" <> left, "~" <> right} -> compare_segments(left, right)
      {"~" <> _, _} -> :lt
      {_, "~" <> _} -> :gt
      {"^" <> left, "^" <> right} -> compare_segments(left, right)
      {"^" <> _, ""} -> :gt
      {"", "^" <> _} -> :lt
      {"^" <> _, _} -> :lt
      {_, "^" <> _} -> :gt
      {"", ""} -> :eq
      {"", _} -> :lt
      {_, ""} -> :gt
      {<<char, _::binary>>, _} when char in ?0..?9 -> compare_digits(left, right)
      _letters -> compare_letters(left, right)
    end
  end

  defp skip_separators(<<char, _::binary>> = text)
       when char in ?0..?9 or char in ?a..?z or char in ?A..?Z or char in [?~, ?^], do: text

  defp skip_separators(<<_separator, rest::binary>>), do: skip_separators(rest)
  defp skip_separators(""), do: ""

  # A run of digits is newer than a run of letters.
  defp compare_digits(left, right) do
    {left_digits, left_rest} = split_run(left, ~r/\A\d+/)

    case split_run(right, ~r/\A\d+/) do
      {"", _letters} ->
        :gt

      {right_digits, right_rest} ->
        with :eq <-
               compare_terms(String.to_integer(left_digits), String.to_integer(right_digits)),
             do: compare_segments(left_rest, right_rest)
    end
  end

  defp compare_letters(left, right) do
    {left_letters, left_rest} = split_run(left, ~r/\A[A-Za-z]+/)

    case split_run(right, ~r/\A[A-Za-z]+/) do
      {"", _digits} ->
        :lt

      {right_letters, right_rest} ->
        with :eq <- compare_terms(left_letters, right_letters),
             do: compare_segments(left_rest, right_rest)
    end
  end

  defp split_run(text, run) do
    case Regex.run(run, text) do
      [match] -> {match, binary_part(text, byte_size(match), byte_size(text) - byte_size(match))}
      nil -> {"", text}
    end
  end

  defp compare_terms(left, right) when left < right, do: :lt
  defp compare_terms(left, right) when left > right, do: :gt
  defp compare_terms(_left, _right), do: :eq
end
