defmodule ServiceRadar.Inventory.DistroSecurity.Rules.Rpm do
  @moduledoc """
  Decides between the version ranges an rpm distribution publishes for one
  problem.

  An entry has `"ranges"`. A range is vulnerable from `"introduced"` (from the
  first version when it is missing) to `"fixed"`, or up to and including
  `"last_affected"` when there is no fix yet, or without end when it has
  neither. `"minors"` lists the minor releases a fix was published for when only
  hosts that stay on them get it.

  The same problem often has several ranges in one major release: one per minor
  release (`el9_4`, `el9_6`), one per version stream of a module (nodejs 18,
  nodejs 20), or one per version line that is available side by side. Those for
  an installed build are, in this order:

    * of a module package, only those of the same version stream; of any other
      package, only those that are not from a module;
    * the ranges with the highest start that is not above the installed version;
    * the ones for the minor release the installed build was made for, when
      there are any.

  The installed version must have the newest of their fixes. When a
  distribution lists a problem again in a later update, the earlier one did not
  fix it completely.
  """

  @behaviour ServiceRadar.Inventory.DistroSecurity.Rules

  alias ServiceRadar.Inventory.PackageVersions.Rpm

  @minor ~r/\.el\d+_(\d+)|module[+_]el\d+\.(\d+)/

  @impl true
  def affected(%{"ranges" => ranges}, installed, package) when is_binary(installed) do
    with {:ok, _parsed} <- Rpm.parse(installed),
         [_ | _] = ranges <- same_stream(ranges, installed),
         [_ | _] = ranges <- same_line(ranges, installed) do
      ranges |> same_minor(installed, package) |> decide(installed)
    else
      :not_introduced -> :not_affected
      [] -> :no_statement
      {:error, _reason} -> :invalid_version
    end
  end

  def affected(_entry, _installed, _package), do: :invalid_version

  defp decide(ranges, installed) do
    fixes = for %{"fixed" => version} <- ranges, do: version
    newest_fix = if fixes != [], do: Rpm.newest(fixes)

    cond do
      Enum.any?(ranges, &unfixed?(&1, installed)) -> {:affected, nil}
      is_nil(newest_fix) -> :not_affected
      true -> against_fix(installed, newest_fix)
    end
  end

  defp against_fix(installed, fix) do
    case Rpm.compare(installed, fix) do
      {:ok, :lt} -> {:affected, fix}
      {:ok, _at_or_above} -> {:fixed, fix}
      {:error, _reason} -> :invalid_version
    end
  end

  defp unfixed?(%{"fixed" => _version}, _installed), do: false

  # Azure Linux lists releases without the distribution tag.
  defp unfixed?(%{"last_affected" => last_affected}, installed) do
    ~r/\.(?:azl|cm)\d+\z/ |> Regex.replace(installed, "") |> Rpm.compare(last_affected) !=
      {:ok, :gt}
  end

  defp unfixed?(_open_range, _installed), do: true

  defp same_line(ranges, installed) do
    started =
      Enum.filter(ranges, &(start(&1) == nil or Rpm.compare(installed, start(&1)) != {:ok, :lt}))

    starts = started |> Enum.map(&start/1) |> Enum.reject(&is_nil/1)

    cond do
      started == [] -> :not_introduced
      starts == [] -> started
      true -> Enum.filter(started, &(start(&1) == Rpm.newest(starts)))
    end
  end

  defp start(range), do: range["introduced"]

  # No source names the stream of a module package, so it is read from the
  # version: the fixes whose version agrees most with the installed one, in its
  # first two parts. That separates nodejs 18 from 20, and php 8.0 from 8.1.
  defp same_stream(ranges, installed) do
    candidates = Enum.filter(ranges, &(module?(&1["fixed"]) == module?(installed)))

    if module?(installed) do
      {agreement, closest} =
        candidates
        |> Enum.group_by(&agreement(&1["fixed"], installed))
        |> Enum.max_by(&elem(&1, 0), fn -> {0, []} end)

      if agreement > 0, do: closest, else: []
    else
      candidates
    end
  end

  defp module?(nil), do: false
  defp module?(version), do: String.contains?(version, ["module+el", "module_el"])

  defp agreement(left, right) do
    [upstream(left), upstream(right)]
    |> Enum.zip_with(fn [left, right] -> left == right end)
    |> Enum.take_while(& &1)
    |> length()
  end

  defp upstream(version) do
    case Rpm.parse(version) do
      {:ok, %{version: version}} -> version |> String.split(".") |> Enum.take(2)
      {:error, _reason} -> []
    end
  end

  defp same_minor(ranges, installed, package) do
    minor = minor(installed) || host_minor(package)

    case Enum.filter(ranges, &(minor != nil and minor in minors(&1))) do
      [] -> ranges
      same -> same
    end
  end

  defp minors(range) do
    case range["fixed"] && minor(range["fixed"]) do
      nil -> Map.get(range, "minors", [])
      minor -> [minor]
    end
  end

  defp minor(version) do
    with [_ | _] = captures <- Regex.run(@minor, version, capture: :all_but_first),
         do: captures |> List.last() |> String.to_integer()
  end

  defp host_minor(%{release: release}) when is_binary(release) do
    case Regex.run(~r/\A\d+\.(\d+)/, release, capture: :all_but_first) do
      [minor] -> String.to_integer(minor)
      nil -> nil
    end
  end

  defp host_minor(_package), do: nil
end
