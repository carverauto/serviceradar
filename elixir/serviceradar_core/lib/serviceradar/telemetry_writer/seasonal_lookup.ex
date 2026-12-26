defmodule ServiceRadar.TelemetryWriter.SeasonalLookup do
  @moduledoc false
  alias ServiceRadar.Observability.SeasonalDisposition.StateStore
  alias ServiceRadar.Observability.StatefulAlertEngine.EdgeAnomalyDisposition

  def answer(body, lookup \\ &StateStore.lookup_window_disposition/3) do
    with {:ok, [source, series, ns]} <- Jason.decode(body),
         true <- source in ["cpu_seasonal", "memory_seasonal"],
         true <- is_binary(series) and series != "" and is_integer(ns),
         {:ok, time} <- DateTime.from_unix(ns, :nanosecond),
         {:ok, window} <- lookup.(source, series, time) do
      case EdgeAnomalyDisposition.seasonal_disposition_action(window) do
        :pass_through -> "pass"
        action -> Atom.to_string(action)
      end
    else
      _ -> "error"
    end
  rescue
    _ -> "error"
  catch
    :exit, _ -> "error"
  end
end
