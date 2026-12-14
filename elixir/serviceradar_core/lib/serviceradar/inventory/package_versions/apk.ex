defmodule ServiceRadar.Inventory.PackageVersions.Apk do
  @moduledoc """
  Compares Alpine package versions with the ordering of `apk version -t`.

  A version is `number{.number}[letter]{_suffix[number]}[~commit][-rN]`, as
  apk-package(5) describes it. Alpine also had packages with a number after the
  letter, such as sudo 1.9.5p2, which apk-tools 2 accepts.
  """

  @type ordering :: :lt | :eq | :gt

  @typedoc "One part of a version. Its position decides between two kinds of part."
  @type part :: {position :: 0..6, value :: term()}

  # The first four are made before the release they name, the others after it.
  @suffixes ~w(alpha beta pre rc cvs svn git hg p)
  @last_pre_release 3

  @suffix "_(?:#{Enum.join(@suffixes, "|")})\\d*"
  @version ~r/\A(\d+)((?:\.\d+)*)(?:([a-z])(\d*))?((?:#{@suffix})*)(?:~([0-9a-f]+))?(?:-r(\d+))?\z/

  @first_number 0
  @number 1
  @letter 2
  @suffix_name 3
  @suffix_number 4
  @commit 5
  @revision 6

  @spec compare(String.t(), String.t()) :: {:ok, ordering()} | {:error, :invalid_version}
  def compare(left, right) do
    with {:ok, left} <- parse(left),
         {:ok, right} <- parse(right) do
      {:ok, compare_parts(left, right)}
    end
  end

  @doc "Splits a version into its parts, in the order in which they are compared."
  @spec parse(String.t() | nil) :: {:ok, [part()]} | {:error, :invalid_version}
  def parse(text) when is_binary(text) do
    case Regex.run(@version, text, capture: :all_but_first) do
      [first, numbers | rest] ->
        [letter, letter_number, suffixes, commit, revision] =
          Enum.map(0..4, &Enum.at(rest, &1, ""))

        {:ok,
         Enum.concat([
           [{@first_number, String.to_integer(first)}],
           for(number <- String.split(numbers, ".", trim: true), do: {@number, number}),
           for(letter <- [letter], letter != "", do: {@letter, letter}),
           for(number <- [letter_number], number != "", do: {@number, number}),
           suffixes |> String.split("_", trim: true) |> Enum.flat_map(&suffix/1),
           for(commit <- [commit], commit != "", do: {@commit, commit}),
           integer(@revision, revision)
         ])}

      nil ->
        {:error, :invalid_version}
    end
  end

  def parse(_text), do: {:error, :invalid_version}

  defp suffix(text) do
    [name, number] = Regex.run(~r/\A([a-z]+)(\d*)\z/, text, capture: :all_but_first)
    rank = Enum.find_index(@suffixes, &(&1 == name))
    [{@suffix_name, rank} | integer(@suffix_number, number)]
  end

  defp integer(_position, ""), do: []
  defp integer(position, digits), do: [{position, String.to_integer(digits)}]

  defp compare_parts([part | left], [part | right]), do: compare_parts(left, right)

  defp compare_parts([{@number, left} | _], [{@number, right} | _]),
    do: compare_numbers(left, right)

  defp compare_parts([{position, left} | _], [{position, right} | _]),
    do: compare_terms(left, right)

  defp compare_parts([], []), do: :eq
  defp compare_parts([{@suffix_name, rank} | _], _) when rank <= @last_pre_release, do: :lt
  defp compare_parts(_, [{@suffix_name, rank} | _]) when rank <= @last_pre_release, do: :gt

  # The version that goes on is newer. When both go on, the one with the earlier
  # kind of part is: 1.2.1 is newer than 1.2a, and 1.2a newer than 1.2-r1.
  defp compare_parts(_, []), do: :gt
  defp compare_parts([], _), do: :lt
  defp compare_parts([{left, _} | _], [{right, _} | _]), do: compare_terms(right, left)

  # A number with a leading zero is compared like a fraction: 1.02 is older than
  # 1.1. The first number of a version has no such rule.
  defp compare_numbers("0" <> _ = left, right), do: compare_terms(left, right)
  defp compare_numbers(left, "0" <> _ = right), do: compare_terms(left, right)

  defp compare_numbers(left, right),
    do: compare_terms(String.to_integer(left), String.to_integer(right))

  defp compare_terms(left, right) when left < right, do: :lt
  defp compare_terms(left, right) when left > right, do: :gt
  defp compare_terms(_left, _right), do: :eq
end
