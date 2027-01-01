defmodule ServiceRadarWebNG.Devices.OpticalAndHardware do
  @moduledoc """
  Shared domain service for Optical Transceiver DOM health triage, hardware
  environmental sensors, chassis/FRU entities, TCAM/forwarding resources,
  bounded optical/CPU/memory history, and backend-aware 365-day device
  availability heatmaps.

  Used by both the authenticated HTTP/JSON API controllers and LiveView pages
  so authorization (`devices.view`), filtering, margin summaries, and backend
  routing stay identical across surfaces.
  """

  alias ServiceRadarWebNG.Devices.OpticalAndHardware.HardwareQueries
  alias ServiceRadarWebNG.Devices.OpticalAndHardware.OpticalQueries
  alias ServiceRadarWebNG.Devices.OpticalAndHardware.Support

  @doc "Authorizes `devices.view` on `scope`."
  @spec authorize_view(term()) :: {:ok, term()} | {:error, :forbidden}
  defdelegate authorize_view(scope), to: Support

  @doc "Lists fleet optical transceivers with DB-pushed triage filters, bounded results, 24h sparklines, and DB summary counts."
  @spec list_transceivers(term(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate list_transceivers(scope, params \\ %{}, opts \\ []), to: OpticalQueries

  @doc "Fetches one optical transceiver by ID along with its bounded multi-month attenuation history."
  @spec get_transceiver(term(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate get_transceiver(scope, id, opts \\ []), to: OpticalQueries

  @doc "Returns optical transceivers, health summary, and bounded 24h/multi-month history for one device."
  @spec device_optical_health(term(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  defdelegate device_optical_health(scope, device_uid, params \\ %{}, opts \\ []),
    to: OpticalQueries

  @doc "Returns current transceivers indexed by `if_name` and `if_index` for attaching onto interface rows."
  @spec transceivers_by_interface(term(), String.t()) :: %{
          by_name: %{optional(String.t()) => map()},
          by_index: %{optional(integer()) => map()}
        }
  defdelegate transceivers_by_interface(scope, device_uid), to: OpticalQueries

  @doc "Returns bounded multi-month optical RX attenuation trend history from the active telemetry reader."
  @spec transceiver_history(term(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  defdelegate transceiver_history(scope, device_uid, if_name, opts \\ []), to: OpticalQueries

  @doc "Pure filter helper for transceiver triage lists using canonical parameters only."
  @spec filter_transceivers([map()], map()) :: [map()]
  defdelegate filter_transceivers(rows, params), to: OpticalQueries

  @doc "Pure summary chip counts for transceiver lists."
  @spec summarize_transceivers([map()]) :: map()
  defdelegate summarize_transceivers(rows), to: OpticalQueries

  @doc "Returns hardware sensors for one device."
  @spec device_sensors(term(), String.t()) :: {:ok, [map()]} | {:error, term()}
  defdelegate device_sensors(scope, device_uid), to: HardwareQueries

  @doc "Returns ENTITY-MIB chassis/module/FRU inventory for one device."
  @spec device_hardware_entities(term(), String.t()) :: {:ok, [map()]} | {:error, term()}
  defdelegate device_hardware_entities(scope, device_uid), to: HardwareQueries

  @doc "Returns TCAM/forwarding/QoS hardware resources for one device."
  @spec device_hardware_resources(term(), String.t()) :: {:ok, [map()]} | {:error, term()}
  defdelegate device_hardware_resources(scope, device_uid), to: HardwareQueries

  @doc "Returns hardware health, uptime, CVE and alert summaries, CPU trends and the latest memory breakdown."
  @spec device_hardware_health(term(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate device_hardware_health(scope, device_uid, opts \\ []), to: HardwareQueries

  @doc """
  Returns the 365-day UTC availability heatmap reconstructed through the active
  availability-history reader (StarRocks when enabled, CNPG otherwise) via SRQL
  `in:device_availability_history`, including the latest transition preceding
  the window and full in-window pagination. Propagates reader failures.
  """
  @spec device_availability_heatmap(term(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  defdelegate device_availability_heatmap(scope, device_uid, opts \\ []), to: HardwareQueries

  @doc "Pure deduplicated CVE summary helper (deduplicates by `cve_id` and computes max EPSS)."
  @spec summarize_cve_assessments([map()]) :: map()
  defdelegate summarize_cve_assessments(assessments), to: HardwareQueries
end
