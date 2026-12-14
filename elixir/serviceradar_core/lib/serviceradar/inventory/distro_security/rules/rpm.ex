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
      package, only those that are not from a module. A range without any
      version is for every stream;
    * those that start at or below the installed version;
    * the ones for the minor release the installed build was made for, when
      there are any.

  The installed version is affected when it lies in one of them, and then needs
  the newest of their fixes. When a distribution lists a problem again in a later
  update, the earlier one did not fix it completely.

  An entry with text that is not a version is not decided.
  """

  @behaviour ServiceRadar.Inventory.DistroSecurity.Rules

  alias ServiceRadar.Inventory.PackageVersions.Rpm

  @minor ~r/\.el\d+_(\d+)|module[+_]el\d+\.(\d+)/

  @impl true
  def affected(%{"ranges" => ranges}, installed, package) when is_binary(installed) do
    with true <- Enum.all?([installed | versions(ranges)], &match?({:ok, _}, Rpm.parse(&1))),
         [_ | _] = ranges <- same_stream(ranges, installed) do
      ranges
      |> Enum.filter(&started?(&1, installed))
      |> same_minor(installed, package)
      |> decide(installed)
    else
      false -> :invalid_version
      [] -> :no_statement
    end
  end

  def affected(_entry, _installed, _package), do: :invalid_version

  defp versions(ranges), do: Enum.flat_map(ranges, &(&1 |> Map.delete("minors") |> Map.values()))

  defp decide(ranges, installed) do
    vulnerable = Enum.reject(ranges, &ended?(&1, installed))

    cond do
      Enum.any?(vulnerable, &(not is_map_key(&1, "fixed"))) -> {:affected, nil}
      vulnerable != [] -> {:affected, newest_fix(vulnerable)}
      fix = newest_fix(ranges) -> {:fixed, fix}
      true -> :not_affected
    end
  end

  defp newest_fix(ranges) do
    case for(%{"fixed" => fix} <- ranges, do: fix) do
      [] ->
        nil

      fixes ->
        {:ok, newest} = Rpm.newest(fixes)
        newest
    end
  end

  defp started?(%{"introduced" => introduced}, installed),
    do: Rpm.compare(installed, introduced) != {:ok, :lt}

  defp started?(_from_the_first_version, _installed), do: true

  defp ended?(%{"fixed" => fixed}, installed), do: Rpm.compare(installed, fixed) != {:ok, :lt}

  # Azure Linux lists releases without the distribution tag.
  defp ended?(%{"last_affected" => last_affected}, installed) do
    ~r/\.(?:azl|cm)\d+\z/ |> Regex.replace(installed, "") |> Rpm.compare(last_affected) ==
      {:ok, :gt}
  end

  defp ended?(_open_range, _installed), do: false

  # No source names the stream of a module package, so it is read from the
  # version: the fixes whose version agrees most with the installed one, in its
  # first two parts. That separates nodejs 18 from 20, and php 8.0 from 8.1.
  defp same_stream(ranges, installed) do
    {for_every_stream, ranges} = Enum.split_with(ranges, &is_nil(version(&1)))
    candidates = Enum.filter(ranges, &(module?(version(&1)) == module?(installed)))

    if module?(installed) do
      {agreement, closest} =
        candidates
        |> Enum.group_by(&agreement(version(&1), installed))
        |> Enum.max_by(&elem(&1, 0), fn -> {0, []} end)

      if agreement > 0, do: closest ++ for_every_stream, else: for_every_stream
    else
      candidates ++ for_every_stream
    end
  end

  defp version(range), do: range["fixed"] || range["last_affected"] || range["introduced"]

  defp module?(version), do: String.contains?(version, ["module+el", "module_el"])

  defp agreement(left, right) do
    [upstream(left), upstream(right)]
    |> Enum.zip_with(fn [left, right] -> left == right end)
    |> Enum.take_while(& &1)
    |> length()
  end

  defp upstream(version) do
    {:ok, %{version: version}} = Rpm.parse(version)
    version |> String.split(".") |> Enum.take(2)
  end

  defp same_minor(ranges, installed, package) do
    minor = minor(installed) || host_minor(package)

    case Enum.filter(ranges, &(minor != nil and minor in minors(&1))) do
      [] -> ranges
      same -> same
    end
  end

  defp minors(range),
    do: Map.get(range, "minors", []) ++ List.wrap(range["fixed"] && minor(range["fixed"]))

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
