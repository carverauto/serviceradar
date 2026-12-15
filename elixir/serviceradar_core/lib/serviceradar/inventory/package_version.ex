defmodule ServiceRadar.Inventory.PackageVersion do
  @moduledoc """
  Compares package versions the way the package manager does: `verrevcmp` of
  dpkg for `dpkg` packages and `rpmvercmp` of rpm for `rpm` packages. Versions
  of other package managers are not compared.
  """

  @doc """
  The fixed versions to name for a package. Updating to the highest fixed
  version fixes all of them, so that one alone is named when it is higher than
  every other. Otherwise every fixed version is named.
  """
  @spec fixed_versions(String.t() | nil, [String.t()]) :: [String.t()]
  def fixed_versions(package_manager, versions) do
    versions = versions |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()

    case highest(package_manager, versions) do
      {:ok, version} -> [version]
      :error -> versions
    end
  end

  @doc """
  The version that is higher than every other, or `:error` when there is none:
  a version cannot be compared, or two versions compare as equal.
  """
  @spec highest(String.t() | nil, [String.t()]) :: {:ok, String.t()} | :error
  def highest(package_manager, versions) do
    parsed = Enum.map(versions, &parse(package_manager, &1))

    with true <- Enum.all?(parsed, &match?({:ok, _evr}, &1)),
         evrs = Enum.map(parsed, &elem(&1, 1)),
         {_evr, version} <-
           evrs
           |> Enum.zip(versions)
           |> Enum.find(fn {evr, version} ->
             evrs
             |> Enum.zip(versions)
             |> Enum.all?(fn {other, other_version} ->
               other_version == version or compare_evr(package_manager, evr, other) > 0
             end)
           end) do
      {:ok, version}
    else
      _none -> :error
    end
  end

  @doc "Compares two versions: `-1`, `0` or `1`, or `:error` when they cannot be compared."
  @spec compare(String.t() | nil, String.t(), String.t()) :: -1 | 0 | 1 | :error
  def compare(package_manager, left, right) do
    with {:ok, left} <- parse(package_manager, left),
         {:ok, right} <- parse(package_manager, right) do
      compare_evr(package_manager, left, right)
    end
  end

  defp parse(package_manager, version)
       when package_manager in ["dpkg", "rpm"] and is_binary(version) do
    {epoch, rest} =
      case String.split(version, ":", parts: 2) do
        [epoch, rest] -> {epoch, rest}
        [rest] -> {"0", rest}
      end

    {upstream, revision} =
      case String.split(rest, "-") do
        [upstream] -> {upstream, ""}
        parts -> {parts |> Enum.drop(-1) |> Enum.join("-"), List.last(parts)}
      end

    if valid?(package_manager, epoch, upstream, revision) and not String.ends_with?(rest, "-"),
      do: {:ok, {String.to_integer(epoch), upstream, revision}},
      else: :error
  end

  defp parse(_package_manager, _version), do: :error

  defp valid?(package_manager, epoch, upstream, revision) do
    allowed =
      if package_manager == "dpkg", do: ~r/\A[A-Za-z0-9.+~-]*\z/, else: ~r/\A[A-Za-z0-9._+~^]*\z/

    epoch =~ ~r/\A\d+\z/ and upstream != "" and Regex.match?(allowed, upstream) and
      Regex.match?(allowed, revision)
  end

  defp compare_evr(
         "dpkg",
         {epoch, upstream, revision},
         {other_epoch, other_upstream, other_revision}
       ) do
    first_difference([
      fn -> sign(epoch - other_epoch) end,
      fn -> verrevcmp(String.to_charlist(upstream), String.to_charlist(other_upstream)) end,
      fn -> verrevcmp(String.to_charlist(revision), String.to_charlist(other_revision)) end
    ])
  end

  # rpmverCmp of rpm compares the releases only when both versions have one,
  # so "1.0" is equal to "1.0-1" and to "1.0-2".
  defp compare_evr("rpm", {epoch, version, release}, {other_epoch, other_version, other_release}) do
    first_difference([
      fn -> sign(epoch - other_epoch) end,
      fn -> rpmvercmp(String.to_charlist(version), String.to_charlist(other_version)) end,
      fn ->
        if release == "" or other_release == "",
          do: 0,
          else: rpmvercmp(String.to_charlist(release), String.to_charlist(other_release))
      end
    ])
  end

  defp first_difference(comparisons), do: Enum.find_value(comparisons, 0, &nonzero(&1.()))

  defp nonzero(0), do: nil
  defp nonzero(result), do: result

  # lib/dpkg/version.c of dpkg.
  defp verrevcmp([], []), do: 0

  defp verrevcmp(left, right) do
    case non_digits(left, right) do
      {:different, result} ->
        result

      {left, right} ->
        {left_number, left} = left |> Enum.drop_while(&(&1 == ?0)) |> Enum.split_while(&digit?/1)

        {right_number, right} =
          right |> Enum.drop_while(&(&1 == ?0)) |> Enum.split_while(&digit?/1)

        case compare_numbers(left_number, right_number) do
          0 -> verrevcmp(left, right)
          result -> result
        end
    end
  end

  defp non_digits(left, right) do
    if non_digit?(left) or non_digit?(right) do
      case {order(left), order(right)} do
        {same, same} -> non_digits(rest(left), rest(right))
        {left_order, right_order} -> {:different, sign(left_order - right_order)}
      end
    else
      {left, right}
    end
  end

  defp non_digit?([char | _rest]), do: not digit?(char)
  defp non_digit?([]), do: false

  defp order([]), do: 0
  defp order([char | _rest]) when char in ?0..?9, do: 0
  defp order([char | _rest]) when char in ?a..?z or char in ?A..?Z, do: char
  defp order([?~ | _rest]), do: -1
  defp order([char | _rest]), do: char + 256

  defp rest([]), do: []
  defp rest([_char | rest]), do: rest

  # rpmvercmp of rpmio/rpmvercmp.c of rpm, with its `~` and `^` rules.
  defp rpmvercmp(same, same), do: 0

  defp rpmvercmp(left, right) do
    left = Enum.drop_while(left, &rpm_separator?/1)
    right = Enum.drop_while(right, &rpm_separator?/1)

    case {left, right} do
      {[?~ | left], [?~ | right]} -> rpmvercmp(left, right)
      {[?~ | _left], _right} -> -1
      {_left, [?~ | _right]} -> 1
      {[?^ | left], [?^ | right]} -> rpmvercmp(left, right)
      {[], [?^ | _right]} -> -1
      {[?^ | _left], []} -> 1
      {[?^ | _left], _right} -> -1
      {_left, [?^ | _right]} -> 1
      {[], []} -> 0
      {[], _right} -> -1
      {_left, []} -> 1
      {[char | _rest], _right} -> rpm_segment(left, right, digit?(char))
    end
  end

  defp rpm_segment(left, right, numeric?) do
    in_segment? = if numeric?, do: &digit?/1, else: &letter?/1
    {left_segment, left} = Enum.split_while(left, in_segment?)
    {right_segment, right} = Enum.split_while(right, in_segment?)

    cond do
      right_segment == [] ->
        if numeric?, do: 1, else: -1

      numeric? ->
        case compare_numbers(
               Enum.drop_while(left_segment, &(&1 == ?0)),
               Enum.drop_while(right_segment, &(&1 == ?0))
             ) do
          0 -> rpmvercmp(left, right)
          result -> result
        end

      left_segment == right_segment ->
        rpmvercmp(left, right)

      true ->
        if left_segment < right_segment, do: -1, else: 1
    end
  end

  defp rpm_separator?(char), do: not (digit?(char) or letter?(char) or char in [?~, ?^])

  defp compare_numbers(left, right) when length(left) != length(right),
    do: sign(length(left) - length(right))

  defp compare_numbers(same, same), do: 0
  defp compare_numbers(left, right), do: if(left < right, do: -1, else: 1)

  defp digit?(char), do: char in ?0..?9
  defp letter?(char), do: char in ?a..?z or char in ?A..?Z

  defp sign(0), do: 0
  defp sign(number) when number > 0, do: 1
  defp sign(_number), do: -1
end
