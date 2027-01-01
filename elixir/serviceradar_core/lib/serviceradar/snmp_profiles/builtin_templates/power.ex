defmodule ServiceRadar.SNMPProfiles.BuiltinTemplates.Power do
  @moduledoc """
  Built-in SNMP OID templates for 3-phase UPS and rack PDU telemetry.

  Covers standard `UPS-MIB` (RFC 1628) plus APC PowerNet, Eaton XUPS,
  Vertiv/Liebert, and Raritan PDU2 enterprise OIDs. All polled metrics flow
  through the standard agent SNMP -> NATS JetStream -> EventWriter pipeline.
  """

  @ups_mib_id "4b8e6a12-71c4-4d93-9a10-2e5f8c3a1101"
  @apc_ups_pdu_id "4b8e6a12-71c4-4d93-9a10-2e5f8c3a1102"
  @eaton_xups_id "4b8e6a12-71c4-4d93-9a10-2e5f8c3a1103"
  @vertiv_ups_id "4b8e6a12-71c4-4d93-9a10-2e5f8c3a1104"
  @raritan_pdu2_id "4b8e6a12-71c4-4d93-9a10-2e5f8c3a1105"

  defp walk(oid), do: Map.put(oid, :mode, "walk")

  def all do
    [
      %{
        id: @ups_mib_id,
        name: "UPS-MIB (RFC 1628) 3-Phase Power",
        description:
          "Standard RFC 1628 UPS input, battery, output, and bypass 3-phase voltage, " <>
            "current, frequency, load percentage, and active power readings.",
        vendor: "Power",
        category: "Power",
        oids: [
          # Battery scalars
          %{
            oid: ".1.3.6.1.2.1.33.1.2.1.0",
            name: "upsBatteryStatus",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.33.1.2.3.0",
            name: "upsEstimatedMinutesRemaining",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.33.1.2.4.0",
            name: "upsEstimatedChargeRemaining",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.33.1.2.5.0",
            name: "upsBatteryVoltage",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.33.1.2.6.0",
            name: "upsBatteryCurrent",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.33.1.2.7.0",
            name: "upsBatteryTemperature",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.33.1.3.1.0",
            name: "upsInputLineBads",
            data_type: "counter",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.33.1.3.2.0",
            name: "upsInputNumLines",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          # Output source scalar
          %{
            oid: ".1.3.6.1.2.1.33.1.4.1.0",
            name: "upsOutputSource",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.2.1.33.1.4.2.0",
            name: "upsOutputFrequency",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          },
          # Input 3-phase table
          walk(%{
            oid: ".1.3.6.1.2.1.33.1.3.3.1.2",
            name: "upsInputFrequency",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.2.1.33.1.3.3.1.3",
            name: "upsInputVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.2.1.33.1.3.3.1.4",
            name: "upsInputCurrent",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.2.1.33.1.3.3.1.5",
            name: "upsInputTruePower",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          # Output 3-phase table
          walk(%{
            oid: ".1.3.6.1.2.1.33.1.4.4.1.2",
            name: "upsOutputVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.2.1.33.1.4.4.1.3",
            name: "upsOutputCurrent",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.2.1.33.1.4.4.1.4",
            name: "upsOutputPower",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.2.1.33.1.4.4.1.5",
            name: "upsOutputPercentLoad",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          # Bypass 3-phase table
          walk(%{
            oid: ".1.3.6.1.2.1.33.1.5.3.1.2",
            name: "upsBypassVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.2.1.33.1.5.3.1.3",
            name: "upsBypassCurrent",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.2.1.33.1.5.3.1.4",
            name: "upsBypassPower",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          })
        ]
      },
      %{
        id: @apc_ups_pdu_id,
        name: "APC PowerNet UPS / Rack PDU",
        description:
          "APC enterprise PowerNet-MIB UPS rectifier, DC bus, inverter, battery, 3-phase input/output, " <>
            "and rack PDU phase current, active/apparent power, power factor, and cumulative kWh telemetry.",
        vendor: "Power",
        category: "Power",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.2.2.1.0",
            name: "upsAdvBatteryCapacity",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.2.2.2.0",
            name: "upsAdvBatteryTemperature",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.2.2.3.0",
            name: "upsAdvBatteryRunTimeRemaining",
            data_type: "gauge",
            scale: 0.01,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.2.2.8.0",
            name: "upsAdvBatteryActualVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.3.2.1.0",
            name: "upsAdvInputLineVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.3.2.4.0",
            name: "upsAdvInputFrequency",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.3.2.5.0",
            name: "upsAdvInputLineFailCause",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.4.1.1.0",
            name: "upsBasicOutputStatus",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.4.2.1.0",
            name: "upsAdvOutputVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.4.2.2.0",
            name: "upsAdvOutputFrequency",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.4.2.3.0",
            name: "upsAdvOutputLoad",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.4.2.4.0",
            name: "upsAdvOutputCurrent",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.318.1.1.1.4.2.8.0",
            name: "upsAdvOutputActivePower",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.1.9.2.3.1.3",
            name: "upsPhaseInputVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.1.9.2.3.1.6",
            name: "upsPhaseInputCurrent",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.1.9.3.3.1.3",
            name: "upsPhaseOutputVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.1.9.3.3.1.4",
            name: "upsPhaseOutputCurrent",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.1.9.3.3.1.7",
            name: "upsPhaseOutputPercentLoad",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.1.9.3.3.1.13",
            name: "upsPhaseOutputPower",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.12.2.3.1.1.2",
            name: "rPDULoadStatusLoad",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.26.6.3.1.5",
            name: "rPDU2PhaseStatusCurrent",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.26.6.3.1.6",
            name: "rPDU2PhaseStatusVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.26.6.3.1.7",
            name: "rPDU2PhaseStatusPower",
            data_type: "gauge",
            scale: 0.01,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.26.6.3.1.8",
            name: "rPDU2PhaseStatusApparentPower",
            data_type: "gauge",
            scale: 0.01,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.26.6.3.1.9",
            name: "rPDU2PhaseStatusPowerFactor",
            data_type: "gauge",
            scale: 0.01,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.26.4.3.1.5",
            name: "rPDU2DeviceStatusPower",
            data_type: "gauge",
            scale: 0.01,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.318.1.1.26.4.3.1.9",
            name: "rPDU2DeviceStatusEnergy",
            data_type: "counter",
            scale: 0.1,
            delta: true
          })
        ]
      },
      %{
        id: @eaton_xups_id,
        name: "Eaton XUPS 3-Phase Power",
        description:
          "Eaton XUPS-MIB rectifier, DC bus, inverter, bypass, battery, and 3-phase output metrics.",
        vendor: "Power",
        category: "Power",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.534.1.2.1.0",
            name: "xupsBatTimeRemaining",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.534.1.2.2.0",
            name: "xupsBatVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.534.1.2.3.0",
            name: "xupsBatCurrent",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.534.1.2.4.0",
            name: "xupsBatCapacity",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.534.1.2.5.0",
            name: "xupsBatteryAbmStatus",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.534.1.4.1.0",
            name: "xupsOutputLoad",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.534.1.4.2.0",
            name: "xupsOutputFrequency",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.534.1.3.1.0",
            name: "xupsInputFrequency",
            data_type: "gauge",
            scale: 0.1,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.534.1.3.2.0",
            name: "xupsInputLineBads",
            data_type: "counter",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.534.1.3.5.0",
            name: "xupsInputSource",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.534.1.4.5.0",
            name: "xupsOutputSource",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          walk(%{
            oid: ".1.3.6.1.4.1.534.1.3.4.1.2",
            name: "xupsInputVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.534.1.3.4.1.3",
            name: "xupsInputCurrent",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.534.1.4.4.1.2",
            name: "xupsOutputVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.534.1.4.4.1.3",
            name: "xupsOutputCurrent",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.534.1.4.4.1.4",
            name: "xupsOutputWatts",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.534.1.5.3.1.2",
            name: "xupsBypassVoltage",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          })
        ]
      },
      %{
        id: @vertiv_ups_id,
        name: "Vertiv / Liebert 3-Phase UPS",
        description:
          "Vertiv / Liebert GP-POWER-MIB battery, measurement point, per-phase line measurement, and DC measurement point telemetry.",
        vendor: "Power",
        category: "Power",
        oids: [
          %{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.1.18.0",
            name: "lgpPwrBatteryTimeRemaining",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.1.19.0",
            name: "lgpPwrBatteryCapacity",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          %{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.1.26.0",
            name: "lgpPwrBatteryCapacityStatus",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          },
          walk(%{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.2.2.1.6",
            name: "lgpPwrMeasurementPointFrequency",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.2.2.1.7",
            name: "lgpPwrMeasurementPointApparentPower",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.2.2.1.8",
            name: "lgpPwrMeasurementPointTruePower",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.2.2.1.9",
            name: "lgpPwrMeasurementPointPowerFactor",
            data_type: "gauge",
            scale: 0.01,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.2.2.1.10",
            name: "lgpPwrMeasurementPointWattHours",
            data_type: "counter",
            scale: 1.0,
            delta: true
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.2.3.1.4",
            name: "lgpPwrLineMeasurementVoltsLL",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.2.3.1.5",
            name: "lgpPwrLineMeasurementVoltsLN",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.2.3.1.6",
            name: "lgpPwrLineMeasurementCurrent",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.2.3.1.7",
            name: "lgpPwrLineMeasurementCapacity",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.2.3.1.8",
            name: "lgpPwrLineMeasurementVA",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.2.3.1.9",
            name: "lgpPwrLineMeasurementTruePower",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.476.1.42.3.5.2.4.1.4",
            name: "lgpPwrDcMeasurementPointVolts",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          })
        ]
      },
      %{
        id: @raritan_pdu2_id,
        name: "Raritan PDU2 3-Phase Metering",
        description:
          "Raritan PDU2-MIB inlet and per-pole sensor measurements (current, voltage, active/apparent power, power factor, and active energy).",
        vendor: "Power",
        category: "Power",
        oids: [
          walk(%{
            oid: ".1.3.6.1.4.1.13742.6.5.2.3.1.4",
            name: "measurementsInletSensorValue",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          }),
          walk(%{
            oid: ".1.3.6.1.4.1.13742.6.5.2.4.1.4",
            name: "measurementsInletPoleSensorValue",
            data_type: "gauge",
            scale: 1.0,
            delta: false
          })
        ]
      }
    ]
  end
end
