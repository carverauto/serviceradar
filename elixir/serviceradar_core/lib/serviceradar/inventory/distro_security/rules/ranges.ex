defmodule ServiceRadar.Inventory.DistroSecurity.Rules.Ranges do
  @moduledoc """
  Decides a version against a list of ranges.

  A range is vulnerable from `"introduced"` (from the first version when it is
  missing) to `"fixed"`, or up to and including `"last_affected"` when there is
  no fix yet, or without end when it has neither.

  The installed version is affected when it lies in one of the ranges, and then
  needs the newest of their fixes. When a distribution lists a problem again in a
  later update, the earlier one did not fix it completely.

  `compare` orders the installed version and a listed one by the rules of the
  package format. The caller has checked that all of them are versions.
  """

  alias ServiceRadar.Inventory.DistroSecurity.Rules

  @type range :: %{optional(String.t()) => String.t() | [non_neg_integer()]}
  @type compare :: (String.t(), String.t() -> {:ok, :lt | :eq | :gt})

  @doc "Every version that `ranges` name."
  @spec versions([range()]) :: [String.t()]
  def versions(ranges), do: Enum.flat_map(ranges, &(&1 |> Map.delete("minors") |> Map.values()))

  @doc "The ranges that start at or below `installed`."
  @spec started([range()], String.t(), compare()) :: [range()]
  def started(ranges, installed, compare) do
    Enum.filter(ranges, fn range ->
      not is_map_key(range, "introduced") or
        compare.(installed, range["introduced"]) != {:ok, :lt}
    end)
  end

  @doc "What `ranges`, which have all started, mean for `installed`."
  @spec decide([range()], String.t(), compare()) :: Rules.outcome()
  def decide(ranges, installed, compare) do
    vulnerable = Enum.reject(ranges, &ended?(&1, installed, compare))

    cond do
      Enum.any?(vulnerable, &(not is_map_key(&1, "fixed"))) -> {:affected, nil}
      vulnerable != [] -> {:affected, newest_fix(vulnerable, compare)}
      fix = newest_fix(ranges, compare) -> {:fixed, fix}
      true -> :not_affected
    end
  end

  defp newest_fix(ranges, compare) do
    Enum.max(
      for(%{"fixed" => fix} <- ranges, do: fix),
      &(compare.(&1, &2) != {:ok, :lt}),
      fn -> nil end
    )
  end

  defp ended?(%{"fixed" => fixed}, installed, compare),
    do: compare.(installed, fixed) != {:ok, :lt}

  defp ended?(%{"last_affected" => last_affected}, installed, compare),
    do: compare.(installed, last_affected) == {:ok, :gt}

  defp ended?(_open_range, _installed, _compare), do: false
end
