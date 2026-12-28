defmodule ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner.SideEffects do
  @moduledoc """
  Fail-open core side-effects executed after `AnalyticsOwner` commits state and
  receives JetStream PubAck for its lifecycle event.

  Mirrors the post-commit side-effects of legacy
  `ServiceRadar.EventWriter.Processors.AnalyticsSignals`:

    * `CausalPubSub.broadcast_ingest/1` for committed prediction and inventory
      lifecycle transitions.
    * `AnomalyDispositionReporter.report/1` for class-2004 anomaly prediction
      findings carrying a forwarded edge spike peak.
    * `EventHandlerRunner.handle_event/1` for class-2002 inventory
      `vulnerability_assessment` lifecycle transitions.

  Every side-effect is fail-open: errors, raises, and exits are logged at
  warning level and never fail or `-NAK` an already-committed state input.
  """

  alias ServiceRadar.Automation.Northbound.EventHandlerRunner
  alias ServiceRadar.Observability.AnomalyDispositionReporter
  alias ServiceRadar.Observability.CausalPubSub
  alias ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner.InventoryDefaults

  require Logger

  @ocsf_vulnerability_finding_class_uid 2002
  @ocsf_detection_finding_class_uid 2004
  @anomaly_event_types ["anomaly", "anomaly_detection"]

  @doc """
  Runs fail-open side-effects for a committed, published prediction event.

  ## Options

    * `:causal_broadcast_fn` - `fn event_map -> any() end`
      (default `&CausalPubSub.broadcast_ingest/1`)
    * `:disposition_report_fn` - `fn finding_map -> any() end`
      (default `&AnomalyDispositionReporter.report/1`)
  """
  @spec after_prediction(map(), keyword()) :: :ok
  def after_prediction(event, opts \\ []) when is_map(event) do
    broadcast_causal_ingest(event, opts)
    report_prediction_disposition(event, opts)
    :ok
  end

  @doc """
  Runs fail-open side-effects for a committed, published inventory event.

  ## Options

    * `:causal_broadcast_fn` - `fn event_map -> any() end`
      (default `&CausalPubSub.broadcast_ingest/1`)
    * `:event_handler_runner` - module exporting `handle_event/1` or 1-arity
      function (default configured `:northbound_event_handler_runner` or
      `EventHandlerRunner`)
  """
  @spec after_inventory(map(), keyword()) :: :ok
  def after_inventory(event, opts \\ []) when is_map(event) do
    broadcast_causal_ingest(event, opts)
    dispatch_inventory_event_handlers(event, opts)
    :ok
  end

  @doc """
  Builds the `AnomalyDisposition.report_finding/2` input shape from either a
  normalized class-2004 OCSF row (`metadata.service_radar` +
  `metadata.finding_info.dimensions`) or the raw `AnalyticsPredictionInput`
  lifecycle event emitted by `AnalyticsOwner.Defaults.build_prediction_event/4`.
  Returns `nil` when required identity or forwarded peak fields are absent.
  """
  @spec anomaly_disposition_finding(map()) :: map() | nil
  def anomaly_disposition_finding(event) when is_map(event) do
    metadata = map_field(event, :metadata)
    unmapped = map_field(event, :unmapped)
    anomaly = map_or_empty(unmapped["anomaly"])
    source_meta = map_or_empty(unmapped["source_identity"])
    service_radar = map_or_empty(metadata["service_radar"])

    dimensions =
      map_or_empty(InventoryDefaults.nested_get(metadata, ["finding_info", "dimensions"]))

    device_id =
      non_empty(service_radar["device_id"]) ||
        non_empty(service_radar["device_uid"]) ||
        non_empty(Map.get(event, :device_uid)) ||
        non_empty(InventoryDefaults.nested_get(event, [:device, :uid])) ||
        non_empty(unmapped["device_uid"]) ||
        non_empty(unmapped["device_id"])

    peak_value =
      first_present([
        dimensions["episode_peak_value"],
        anomaly["episode_peak_value"],
        unmapped["episode_peak_value"]
      ])

    peak_at =
      first_present([
        dimensions["episode_peak_at_unix_nano"],
        anomaly["episode_peak_at_unix_nano"],
        unmapped["episode_peak_at_unix_nano"]
      ])

    if is_binary(device_id) and not is_nil(peak_value) and not is_nil(peak_at) do
      source_identity =
        %{
          "device_id" => device_id,
          "metric_class" =>
            first_present([
              service_radar["metric_class"],
              anomaly["metric_class"],
              source_meta["metric_class"],
              unmapped["metric_class"]
            ]),
          "metric_name" =>
            first_present([
              service_radar["metric_name"],
              anomaly["metric_name"],
              source_meta["metric_name"],
              unmapped["metric_name"]
            ]),
          "if_index" =>
            first_present([
              service_radar["if_index"],
              anomaly["if_index"],
              source_meta["if_index"],
              unmapped["if_index"]
            ]),
          "target_device_ip" =>
            first_present([
              dimensions["target_device_ip"],
              anomaly["target_device_ip"],
              source_meta["target_device_ip"],
              unmapped["target_device_ip"]
            ])
        }
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)
        |> Map.new()

      %{
        source_identity: source_identity,
        episode_peak_value: peak_value,
        episode_peak_at_unix_nano: peak_at
      }
    end
  end

  defp broadcast_causal_ingest(event, opts) do
    broadcast_fn = Keyword.get(opts, :causal_broadcast_fn, &CausalPubSub.broadcast_ingest/1)

    run_fail_open("Failed to broadcast causal signal ingest", event, fn ->
      case broadcast_fn.(%{count: 1}) do
        {:error, reason} ->
          Logger.warning("Failed to broadcast causal signal ingest",
            event_id: Map.get(event, :id),
            reason: inspect(reason)
          )

        _ ->
          :ok
      end
    end)
  end

  defp report_prediction_disposition(event, opts) do
    if anomaly_disposition_event?(event) do
      case anomaly_disposition_finding(event) do
        %{} = finding ->
          report_fn =
            Keyword.get(opts, :disposition_report_fn, &AnomalyDispositionReporter.report/1)

          run_fail_open("anomaly disposition dispatch failed", event, fn ->
            case report_fn.(finding) do
              {:error, reason} ->
                Logger.warning("anomaly disposition dispatch failed",
                  event_id: Map.get(event, :id),
                  reason: inspect(reason)
                )

              _ ->
                :ok
            end
          end)

        nil ->
          :ok
      end
    else
      :ok
    end
  end

  defp dispatch_inventory_event_handlers(event, opts) do
    if inventory_vulnerability_lifecycle_event?(event) do
      runner =
        Keyword.get_lazy(opts, :event_handler_runner, fn ->
          Application.get_env(
            :serviceradar_core,
            :northbound_event_handler_runner,
            EventHandlerRunner
          )
        end)

      run_fail_open(
        "Failed to run northbound event handlers for inventory transition",
        event,
        fn ->
          result =
            if is_function(runner, 1) do
              runner.(event)
            else
              runner.handle_event(event)
            end

          case result do
            {:ok, _results} ->
              :ok

            other ->
              Logger.warning("Failed to run northbound event handlers for inventory transition",
                event_id: Map.get(event, :id),
                reason: inspect(other)
              )
          end
        end
      )
    else
      :ok
    end
  end

  defp run_fail_open(label, event, fun) do
    fun.()
    :ok
  rescue
    exception ->
      Logger.warning(label,
        event_id: Map.get(event, :id),
        reason: Exception.format(:error, exception, __STACKTRACE__)
      )

      :ok
  catch
    kind, reason ->
      Logger.warning(label,
        event_id: Map.get(event, :id),
        reason: Exception.format(kind, reason, __STACKTRACE__)
      )

      :ok
  end

  defp anomaly_disposition_event?(%{class_uid: @ocsf_detection_finding_class_uid} = event) do
    row_value(event, "signal_type") == "prediction" and
      row_value(event, "event_type") in @anomaly_event_types
  end

  defp anomaly_disposition_event?(_event), do: false

  defp inventory_vulnerability_lifecycle_event?(
         %{class_uid: @ocsf_vulnerability_finding_class_uid} = event
       ) do
    row_value(event, "signal_type") == "inventory" and
      row_value(event, "event_type") == "vulnerability_assessment"
  end

  defp inventory_vulnerability_lifecycle_event?(_event), do: false

  defp row_value(event, key) do
    metadata = map_field(event, :metadata)
    unmapped = map_field(event, :unmapped)
    Map.get(metadata, key) || Map.get(unmapped, key)
  end

  defp map_field(map, key) do
    value =
      case Map.fetch(map, key) do
        {:ok, found} -> found
        :error -> Map.get(map, Atom.to_string(key))
      end

    map_or_empty(value)
  end

  defp map_or_empty(%{} = map) when not is_struct(map), do: map
  defp map_or_empty(_), do: %{}

  defp first_present(values), do: Enum.find(values, &(not is_nil(&1)))

  defp non_empty(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty(_), do: nil
end
