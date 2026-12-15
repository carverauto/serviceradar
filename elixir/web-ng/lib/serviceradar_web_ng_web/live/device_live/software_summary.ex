defmodule ServiceRadarWebNGWeb.DeviceLive.SoftwareSummary do
  @moduledoc """
  Says in one plain sentence how the software of a device stands, with a short
  sentence for everything that limits it.

  Missing answers are never worded as software without vulnerabilities.
  """

  @stale_scan_hours 26

  @type summary :: %{
          tone: :good | :neutral | :attention | :urgent,
          text: String.t(),
          facts: [String.t()],
          notes: [String.t()],
          settings: nil | :service | :scans
        }

  @spec summarize(map(), boolean(), DateTime.t()) :: summary()
  def summarize(software, agent?, now \\ DateTime.utc_now()) do
    {tone, text, said} =
      case headline(software, agent?, now) do
        {tone, text} -> {tone, text, []}
        said -> said
      end

    %{
      tone: tone,
      text: text,
      facts: facts(software, said, now),
      notes: notes(software, now),
      settings: settings(software)
    }
  end

  defp headline(%{error: error}, _agent?, _now) when is_binary(error), do: {:attention, error}

  defp headline(%{scan: nil, package_count: 0}, true, _now),
    do: {:neutral, "The software of this host has not been read yet"}

  defp headline(%{scan: nil, package_count: 0}, false, _now),
    do: {:neutral, "The software of this host is not read, because no agent runs on it"}

  defp headline(%{package_count: 0} = software, _agent?, _now) do
    case scan_state(software.scan) do
      :disabled -> {:neutral, "Reading the software of this host is turned off"}
      :failed -> {:attention, "The software of this host could not be read"}
      :unsupported -> {:neutral, "No supported package manager was found on this host"}
      _read -> {:neutral, "No packages were found on this host"}
    end
  end

  defp headline(%{counts: %{updates: %{packages: updates, exploited: exploited}}} = software, _agent?, _now)
       when updates > 0 do
    {if(exploited > 0 or exploited_without_fix(software) > 0, do: :urgent, else: :attention),
     "#{packages(updates)} #{plural(updates, "needs", "need")} an update" <> update_reason(updates, exploited)}
  end

  defp headline(%{counts: %{no_fix: %{packages: packages}}} = software, _agent?, _now) when packages > 0 do
    text = "#{packages(packages)} #{plural(packages, "has", "have")} known vulnerabilities without a fix"

    case exploited_without_fix(software) do
      0 -> {:attention, text}
      count -> {:urgent, "#{text}; #{exploited_without_fix_text(count)}"}
    end
  end

  defp headline(%{service: %{state: :not_configured}, check: %{checked_at: %DateTime{}}}, _agent?, _now),
    do: {:neutral, "Not checked any more: no vulnerability service is configured"}

  defp headline(%{service: %{state: :not_configured}}, _agent?, _now),
    do: {:neutral, "Not checked: no vulnerability service is configured"}

  defp headline(%{check: %{state: :checked}} = software, _agent?, now) do
    checked = software.package_count - software.unchecked
    age = "checked #{ago(software.check.checked_at, now)}"

    cond do
      checked <= 0 ->
        {:neutral, "None of the #{packages(software.package_count)} could be checked", [:installed]}

      checked < software.package_count ->
        {:neutral, "No known vulnerabilities in #{delimited(checked)} of #{packages(software.package_count)}, #{age}",
         [:installed, :checked_at]}

      true ->
        tone = if check_notes(software, now) == [] and scan_notes(software, now) == [], do: :good, else: :neutral
        {tone, "No known vulnerabilities in #{packages(checked)}, #{age}", [:installed, :checked_at]}
    end
  end

  defp headline(%{check: %{state: :failed}}, _agent?, _now),
    do: {:attention, "Not checked: the vulnerability service could not answer"}

  defp headline(_software, _agent?, _now), do: {:neutral, "Not checked for vulnerabilities yet"}

  defp update_reason(_updates, 0), do: ""
  defp update_reason(updates, updates), do: " for actively exploited vulnerabilities"
  defp update_reason(_updates, exploited), do: ", #{exploited} of them for actively exploited vulnerabilities"

  # `said` is what the headline already says: the number of installed packages,
  # the time of the last check, or both.
  defp facts(%{scan: nil}, _said, _now), do: []
  defp facts(%{error: error}, _said, _now) when is_binary(error), do: []

  defp facts(software, said, now) do
    checked_at = software.check && software.check.checked_at

    Enum.reject(
      [
        if(software.package_count > 0 and :installed not in said, do: "#{packages(software.package_count)} installed"),
        if(scanned_at(software.scan), do: "Last scan #{ago(scanned_at(software.scan), now)}"),
        if(checked_at && :checked_at not in said,
          do: "Last vulnerability check #{ago(checked_at, now)}"
        )
      ],
      &is_nil/1
    )
  end

  defp notes(%{error: error}, _now) when is_binary(error), do: ["Reload the page to try again."]

  defp notes(software, now) do
    scan_notes(software, now) ++
      if(software.package_count > 0,
        do: exploited_notes(software) ++ check_notes(software, now) ++ publisher_notes(software),
        else: []
      )
  end

  # An update does not fix these, so the headline about updates does not count them.
  defp exploited_notes(%{counts: %{updates: %{packages: updates}}} = software) when updates > 0 do
    case exploited_without_fix(software) do
      0 -> []
      count -> ["#{exploited_without_fix_text(count)}."]
    end
  end

  defp exploited_notes(_software), do: []

  defp exploited_without_fix_text(1), do: "1 actively exploited vulnerability has no fix yet"
  defp exploited_without_fix_text(count), do: "#{delimited(count)} actively exploited vulnerabilities have no fix yet"

  defp exploited_without_fix(software), do: software.vulnerability_counts.exploited_without_fix

  # What complete data of a publisher leaves out. Everything was checked, so this
  # does not change the tone of the headline.
  defp publisher_notes(%{service: %{state: service}, check: %{state: :checked} = check})
       when service != :not_configured do
    for %{"ecosystem" => ecosystem, "reason" => reason} <- Enum.uniq(check.remarks) do
      "For #{ecosystem} packages: #{String.trim_trailing(reason, ".")}."
    end
  end

  defp publisher_notes(_software), do: []

  # Every current scan of the device, as the packages come from all of them.
  defp scan_notes(%{scans: []}, _now), do: []

  defp scan_notes(%{scans: scans} = software, now) do
    old_packages? = software.package_count > 0
    found = scans |> Enum.map(& &1.package_count) |> Enum.filter(&is_integer/1) |> Enum.sum()

    states =
      scans
      |> Enum.map(fn scan ->
        case {scan_state(scan), problem(scan)} do
          {:failed, nil} -> "The last scan failed."
          {:failed, problem} -> "The last scan failed: #{problem}."
          {:partial, nil} -> "The last scan did not read everything, so packages may be missing."
          {:partial, problem} -> "The last scan did not read everything: #{problem}."
          {:disabled, _problem} when old_packages? -> "Reading the software of this host is turned off."
          {_state, _problem} -> nil
        end
      end)
      |> Enum.uniq()

    Enum.reject(
      states ++
        [
          if(old_packages? and not Enum.all?(scans, &current?(&1, now)),
            do: "The last scan is old, so this list may be out of date."
          ),
          if(found > software.package_count,
            do: "The scan found #{packages(found)}, but only #{software.package_count} are stored."
          )
        ],
      &is_nil/1
    )
  end

  defp check_notes(software, now) do
    known? = Enum.any?(software.counts, fn {_list, count} -> count.packages > 0 end)

    possible_notes(software) ++
      service_notes(software.service, known? or match?(%{state: :checked}, software.check), known?, now) ++
      device_notes(software, known?)
  end

  # Only said when the headline speaks of no known vulnerabilities.
  defp possible_notes(%{counts: %{updates: %{packages: 0}, no_fix: %{packages: 0}}} = software) do
    case possible(software) do
      0 -> []
      count -> ["#{packages(count)} may be vulnerable, see \"Vulnerabilities\" below."]
    end
  end

  defp possible_notes(_software), do: []

  defp possible(software), do: software.counts.possible.packages

  # `results?` is whether there is anything the last check said.
  defp service_notes(%{state: :unreachable, since: since}, results?, _known?, now) do
    ["The vulnerability service has not answered #{since(since, now)}." <> last_check(results?)]
  end

  defp service_notes(%{state: :key_rejected}, results?, _known?, _now),
    do: ["The vulnerability service does not accept the key." <> last_check(results?)]

  defp service_notes(%{state: :subscription_ended}, _results?, _known?, _now),
    do: ["The subscription for the vulnerability service has ended. The held data is used until it expires."]

  defp service_notes(%{state: :not_configured}, _results?, true, _now),
    do: ["No vulnerability service is configured any more. This is the result of the last check."]

  defp service_notes(%{state: :expired} = service, _results?, _known?, _now),
    do: ["The vulnerability data has expired, so nothing is checked again." | message(service)]

  defp service_notes(%{data: %{freshness: freshness}} = service, _results?, _known?, _now)
       when freshness in [:old, :outdated], do: ["The vulnerability data is #{freshness}." | message(service)]

  defp service_notes(_service, _results?, _known?, _now), do: []

  # What to do about data that is old or expired.
  defp message(%{message: message}) when is_binary(message), do: [message]
  defp message(_service), do: []

  defp last_check(true), do: " This is the result of the last check."
  defp last_check(false), do: ""

  defp device_notes(%{service: %{state: :not_configured}}, _known?), do: []

  defp device_notes(%{service: %{state: :available}, check: %{state: :waiting}}, true),
    do: ["The packages changed. They are checked again within a few minutes."]

  defp device_notes(%{service: %{state: state}, check: %{state: :waiting}}, false) when state in [:available, :waiting],
    do: ["The first check starts within a few minutes."]

  defp device_notes(%{service: %{state: :available}, check: %{state: :failed}}, _known?),
    do: ["The last check failed. It is repeated automatically."]

  defp device_notes(%{check: %{state: :checked} = check}, _known?) do
    not_checked =
      for {reason, count} <- Enum.sort(check.not_judged) do
        "#{packages(count)} could not be checked: #{reason(reason)}."
      end

    # Packages built outside their distribution are judged in `products`.
    incomplete =
      for {ecosystem, products?} <-
            check.incomplete
            |> Enum.map(&{&1["ecosystem"], &1["origin_source"] == "products"})
            |> Enum.uniq()
            |> Enum.sort() do
        if products?,
          do:
            "The product data for #{ecosystem} packages built outside their distribution is incomplete, " <>
              "so some vulnerabilities may be missing.",
          else: "The vulnerability data for #{ecosystem} packages is incomplete, so some vulnerabilities may be missing."
      end

    not_checked ++ incomplete
  end

  defp device_notes(_software, _known?), do: []

  defp reason("no_data"), do: "there is no vulnerability data for them"
  defp reason("not_covered"), do: "they were built outside their distribution and no product data covers them"
  defp reason("unknown_version"), do: "their version could not be read"
  defp reason("unsupported"), do: "this kind of package is not supported"
  defp reason(reason), do: String.replace(reason, "_", " ")

  defp settings(%{error: nil, package_count: 0, scan: scan}) when is_map(scan),
    do: if(scan_state(scan) == :disabled, do: :scans)

  defp settings(%{service: %{state: state}, package_count: count, error: nil})
       when state in [:not_configured, :key_rejected] and count > 0, do: :service

  defp settings(_software), do: nil

  @doc false
  def scan_state(scan) do
    states = Enum.map([scan.state, scan.coverage_state], &(&1 |> to_string() |> String.downcase()))

    cond do
      "disabled" in states -> :disabled
      Enum.any?(states, &(&1 in ["scan_failed", "failed"])) -> :failed
      "partial" in states -> :partial
      Enum.any?(states, &(&1 in ["not_scanned", "not_supported", "no_supported_package_source"])) -> :unsupported
      true -> :read
    end
  end

  # What the first source that could not be read says about it.
  defp problem(scan) do
    Enum.find_value(scan.source_summaries || [], fn source ->
      if source["state"] not in ["scanned", "complete", "ok"] do
        case source["reason"] || source["error"] || source["skipped_reason"] do
          problem when is_binary(problem) and problem != "" -> String.trim_trailing(problem, ".")
          _none -> nil
        end
      end
    end)
  end

  defp current?(scan, now) do
    case scanned_at(scan) do
      nil -> false
      scanned_at -> DateTime.diff(now, scanned_at, :hour) < @stale_scan_hours
    end
  end

  defp scanned_at(scan), do: scan.last_successful_scan_at || scan.last_scan_at

  defp packages(count), do: "#{delimited(count)} #{plural(count, "package", "packages")}"
  defp plural(1, one, _many), do: one
  defp plural(_count, _one, many), do: many

  @doc "The number as people write it: 1,500."
  def delimited(number) do
    number
    |> Integer.to_string()
    |> String.replace(~r/(?<=\d)(?=(\d{3})+$)/, ",")
  end

  defp since(nil, _now), do: "for some time"

  defp since(time, now) do
    case age(time, now) do
      nil -> "since a moment ago"
      age -> "for #{age}"
    end
  end

  @doc "How long ago something was, such as \"10 minutes ago\"."
  def ago(nil, _now), do: "at an unknown time"

  def ago(time, now) do
    case age(time, now) do
      nil -> "just now"
      age -> "#{age} ago"
    end
  end

  defp age(time, now) do
    minutes = DateTime.diff(now, time, :minute)

    cond do
      minutes < 1 -> nil
      minutes < 60 -> unit(minutes, "minute")
      minutes < 48 * 60 -> unit(div(minutes, 60), "hour")
      true -> unit(div(minutes, 24 * 60), "day")
    end
  end

  defp unit(1, name), do: "1 #{name}"
  defp unit(count, name), do: "#{count} #{name}s"
end
