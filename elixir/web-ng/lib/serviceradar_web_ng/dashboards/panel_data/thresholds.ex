defmodule ServiceRadarWebNG.Dashboards.PanelData.Thresholds do
  @moduledoc """
  Evaluates threshold bands and threshold rule lists for dashboard panels.

  A directional band `%{"warning" => warn, "critical" => crit}` defaults to
  `"lower_is_better"` when `warn <= crit` and `"higher_is_better"` otherwise.
  A rule list `[%{"value" => at, "tone" => tone}, ...]` matches the highest
  threshold that the value meets or exceeds.
  """

  alias ServiceRadarWebNG.Dashboards.PanelData.Values

  @type band :: %{required(String.t()) => term()}
  @type rule :: %{required(String.t()) => term()}
  @type line :: %{value: number(), severity: String.t() | nil, label: String.t() | nil}

  @doc "Maps a panel tone atom or string to a mobile severity string."
  @spec tone_severity(term()) :: String.t() | nil
  def tone_severity(tone) when tone in [:success, "success"], do: "ok"
  def tone_severity(tone) when tone in [:warning, "warning"], do: "warning"
  def tone_severity(tone) when tone in [:error, "error"], do: "critical"
  def tone_severity(:neutral), do: "unknown"
  def tone_severity(_tone), do: nil

  @doc "Evaluates `value` against a threshold band map or rule list."
  @spec severity(number() | nil, band() | [rule()] | nil) :: String.t() | nil
  def severity(nil, _thresholds), do: nil
  def severity(_value, nil), do: nil
  def severity(_value, []), do: nil

  def severity(value, %{} = band) when is_number(value) do
    warn = Values.numeric(band["warning"] || band[:warning])
    crit = Values.numeric(band["critical"] || band[:critical])

    if is_number(warn) and is_number(crit) do
      case direction(band, warn, crit) do
        "higher_is_better" -> evaluate_higher_is_better(value, warn, crit)
        _ -> evaluate_lower_is_better(value, warn, crit)
      end
    end
  end

  def severity(value, rules) when is_number(value) and is_list(rules) do
    matched =
      rules
      |> parse_rules()
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce(nil, fn {at, tone}, current ->
        if value >= at, do: tone, else: current
      end)

    tone_severity(matched)
  end

  def severity(_value, _thresholds), do: nil

  @doc "Returns reference lines for series charts from a threshold rule list or band."
  @spec lines(band() | [rule()] | nil) :: [line()]
  def lines(rules) when is_list(rules) do
    for %{} = rule <- rules,
        at = Values.numeric(rule["value"] || rule["at"] || rule[:value]) do
      %{
        value: Values.whole(at),
        severity: tone_severity(rule["tone"] || rule["level"] || rule[:tone]),
        label: rule["label"] || rule[:label]
      }
    end
  end

  def lines(%{} = band) do
    warn = Values.numeric(band["warning"] || band[:warning])
    crit = Values.numeric(band["critical"] || band[:critical])

    if is_number(warn) and is_number(crit) do
      [
        %{value: Values.whole(warn), severity: "warning", label: "Warning"},
        %{value: Values.whole(crit), severity: "critical", label: "Critical"}
      ]
    else
      []
    end
  end

  def lines(_thresholds), do: []

  defp direction(band, warn, crit) do
    case band["direction"] || band[:direction] do
      dir when dir in ["lower_is_better", "higher_is_better"] -> dir
      _ -> if warn <= crit, do: "lower_is_better", else: "higher_is_better"
    end
  end

  defp evaluate_lower_is_better(value, _warn, crit) when value >= crit, do: "critical"
  defp evaluate_lower_is_better(value, warn, _crit) when value >= warn, do: "warning"
  defp evaluate_lower_is_better(_value, _warn, _crit), do: "ok"

  defp evaluate_higher_is_better(value, _warn, crit) when value <= crit, do: "critical"
  defp evaluate_higher_is_better(value, warn, _crit) when value <= warn, do: "warning"
  defp evaluate_higher_is_better(_value, _warn, _crit), do: "ok"

  defp parse_rules(rules) do
    for %{} = rule <- rules,
        at = Values.numeric(rule["value"] || rule["at"] || rule[:value]) do
      {at, rule["tone"] || rule["level"] || rule[:tone]}
    end
  end
end
