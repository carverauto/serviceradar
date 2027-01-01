defmodule ServiceRadar.Inventory.HardwareTelemetryProjector do
  @moduledoc """
  Projects JetStream-ingested SNMP and gNMI optical DOM, hardware sensor,
  ENTITY-MIB FRU inventory, TCAM/resource utilization, and `sysUpTime` readings
  into current-state CNPG resources (`Transceiver`, `DeviceSensor`,
  `HardwareEntity`, `HardwareResource`, and `Device` uptime/reboot fields).

  All time-series metrics stay on the NATS JetStream -> `telemetry-writer` ->
  StarRocks/CNPG path. This projector consumes only the state-input rows already
  delivered through `STATE_V1` under the device identity fence.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Common
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Entities
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Hydration
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Resources
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Sensors
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.TransceiverPersistence
  alias ServiceRadar.Inventory.HardwareTelemetryProjector.Transceivers

  require Logger

  @doc """
  Returns `true` when `row` is a synthetic telemetry-projection state input
  (gNMI transceiver/platform or optical/hardware JetStream envelope) that should
  NOT be inserted into `platform.device_snmp_facts`.
  """
  @spec synthetic_telemetry_row?(map()) :: boolean()
  defdelegate synthetic_telemetry_row?(row), to: Common

  @doc """
  Extracts pure current-state projection batches from a list of telemetry/SNMP
  fact rows without touching the database.

  Optional `opts`:
    * `:persisted_facts` - list of previously persisted SNMP fact rows used to
      reconstruct multi-column SNMP rows when unchanged OIDs were deduplicated
    * `:if_names` - map of `{device_uid, if_index} => if_name` for resolving
      canonical port names on SNMP DOM rows
  """
  @spec build_projections([map()], keyword()) :: %{
          uptimes: [map()],
          entities: [map()],
          sensors: [map()],
          transceivers: [map()],
          resources: [map()]
        }
  def build_projections(rows, opts \\ [])

  def build_projections(rows, opts) when is_list(rows) do
    valid =
      Enum.filter(rows, fn row ->
        is_map(row) and is_binary(row[:device_id]) and row[:device_id] != ""
      end)

    persisted_facts = Keyword.get(opts, :persisted_facts, [])
    if_names = Keyword.get(opts, :if_names, %{})
    touched = Hydration.collect_touched_identities(valid)
    hydrated = Hydration.merge_persisted_and_incoming_rows(persisted_facts, valid)

    all_entities = Entities.extract_entities(hydrated)

    entities =
      Hydration.filter_touched(all_entities, touched.entities, &{&1.device_uid, &1.entity_index})

    all_sensors = Sensors.extract_sensors(hydrated, all_entities)

    sensors =
      Hydration.filter_touched(all_sensors, touched.sensors, &{&1.device_uid, &1.sensor_index})

    transceivers =
      Transceivers.extract_transceivers(hydrated, all_entities, all_sensors, if_names, touched)

    all_resources = Resources.extract_resources(hydrated)

    resources =
      Hydration.filter_touched(
        all_resources,
        touched.resources,
        &{&1.device_uid, &1.resource_key}
      )

    %{
      uptimes: Entities.extract_uptimes(valid),
      entities: entities,
      sensors: sensors,
      transceivers: transceivers,
      resources: resources
    }
  end

  @doc """
  Projects a batch of SNMP/gNMI/hardware state-input rows into current-state
  CNPG tables under the system actor. Failures are logged and never fail the
  primary time-series write.
  """
  @spec project_rows([map()]) :: :ok
  def project_rows([]), do: :ok

  def project_rows(rows) when is_list(rows) do
    valid =
      Enum.filter(rows, fn row ->
        is_map(row) and is_binary(row[:device_id]) and row[:device_id] != ""
      end)

    persisted_facts = Hydration.load_persisted_snmp_facts(valid)
    if_names = Hydration.load_interface_names(valid)
    projections = build_projections(valid, persisted_facts: persisted_facts, if_names: if_names)
    actor = SystemActor.system(:hardware_telemetry_projector)

    Entities.persist_uptimes(projections.uptimes)
    Entities.persist_entities(projections.entities, actor)
    Sensors.persist_sensors(projections.sensors, actor)
    TransceiverPersistence.persist_transceivers(projections.transceivers, actor)
    Resources.persist_resources(projections.resources, actor)
    :ok
  rescue
    error ->
      Logger.warning("hardware telemetry projection failed", error: inspect(error))
      :ok
  end

  def project_rows(_), do: :ok
end
