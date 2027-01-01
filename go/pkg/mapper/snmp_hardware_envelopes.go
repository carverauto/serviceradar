/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package mapper

import (
	"maps"
	"slices"
	"strconv"
	"time"
)

// BuildOpticalJetStreamEnvelopes converts optical DOM samples to canonical
// JetStream telemetry envelopes (never direct DB writes).
// When no readings are present, it returns nil to preserve the JSON null
// representation, including for samples that contain only thresholds.
func BuildOpticalJetStreamEnvelopes(deviceUID string, samples []OpticalDOMSample) []HardwareMetricEnvelope {
	return buildOpticalJetStreamEnvelopesWithTarget(deviceUID, "", samples, time.Now().UTC())
}

func buildOpticalJetStreamEnvelopesWithTarget(
	deviceUID, targetDeviceIP string,
	samples []OpticalDOMSample,
	observedAt time.Time,
) []HardwareMetricEnvelope {
	if len(samples) == 0 {
		return nil
	}
	out := make([]HardwareMetricEnvelope, 0, len(samples)*5)
	for _, s := range samples {
		if !s.HasRx && !s.HasTx && !s.HasBias && !s.HasTemp && !s.HasVoltage {
			continue
		}
		base := opticalEnvelopeBaseTags(deviceUID, targetDeviceIP, s)
		if s.HasRx {
			out = append(out, HardwareMetricEnvelope{
				Subject:    "metrics.optical.dom",
				Metric:     "transceiver.rx_power_dbm",
				Value:      s.RxPowerDBM,
				Unit:       sensorUnitDBM,
				ObservedAt: observedAt,
				Tags:       maps.Clone(base),
			})
		}
		if s.HasTx {
			out = append(out, HardwareMetricEnvelope{
				Subject:    "metrics.optical.dom",
				Metric:     "transceiver.tx_power_dbm",
				Value:      s.TxPowerDBM,
				Unit:       sensorUnitDBM,
				ObservedAt: observedAt,
				Tags:       maps.Clone(base),
			})
		}
		if s.HasBias {
			out = append(out, HardwareMetricEnvelope{
				Subject:    "metrics.optical.dom",
				Metric:     "transceiver.bias_ma",
				Value:      s.BiasMA,
				Unit:       "mA",
				ObservedAt: observedAt,
				Tags:       maps.Clone(base),
			})
		}
		if s.HasTemp {
			out = append(out, HardwareMetricEnvelope{
				Subject:    "metrics.optical.dom",
				Metric:     "transceiver.temp_c",
				Value:      s.TempC,
				Unit:       "Cel",
				ObservedAt: observedAt,
				Tags:       maps.Clone(base),
			})
		}
		if s.HasVoltage {
			out = append(out, HardwareMetricEnvelope{
				Subject:    "metrics.optical.dom",
				Metric:     "transceiver.voltage_v",
				Value:      s.VoltageV,
				Unit:       "V",
				ObservedAt: observedAt,
				Tags:       maps.Clone(base),
			})
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func opticalEnvelopeBaseTags(deviceUID, targetDeviceIP string, s OpticalDOMSample) map[string]string {
	base := make(map[string]string, 17)
	base["device_uid"] = deviceUID
	base["if_index"] = strconv.Itoa(s.IfIndex)
	base["source"] = s.Source
	if targetDeviceIP != "" {
		base["target_device_ip"] = targetDeviceIP
	}
	if s.IfName != "" {
		base["if_name"] = s.IfName
	}
	if s.FormFactor != "" {
		base["form_factor"] = s.FormFactor
	}
	if s.Vendor != "" {
		base["vendor"] = s.Vendor
	}
	if s.PartNumber != "" {
		base["part_number"] = s.PartNumber
	}
	if s.SerialNumber != "" {
		base["serial_number"] = s.SerialNumber
	}
	if s.HasRxLowAlarm {
		base["rx_low_alarm_dbm"] = strconv.FormatFloat(s.RxLowAlarmDBM, 'f', -1, 64)
	}
	if s.HasRxLowWarn {
		base["rx_low_warn_dbm"] = strconv.FormatFloat(s.RxLowWarnDBM, 'f', -1, 64)
	}
	if s.HasRxHighWarn {
		base["rx_high_warn_dbm"] = strconv.FormatFloat(s.RxHighWarnDBM, 'f', -1, 64)
	}
	if s.HasRxHighAlarm {
		base["rx_high_alarm_dbm"] = strconv.FormatFloat(s.RxHighAlarmDBM, 'f', -1, 64)
	}
	if s.HasTxLowAlarm {
		base["tx_low_alarm_dbm"] = strconv.FormatFloat(s.TxLowAlarmDBM, 'f', -1, 64)
	}
	if s.HasTxLowWarn {
		base["tx_low_warn_dbm"] = strconv.FormatFloat(s.TxLowWarnDBM, 'f', -1, 64)
	}
	if s.HasTxHighWarn {
		base["tx_high_warn_dbm"] = strconv.FormatFloat(s.TxHighWarnDBM, 'f', -1, 64)
	}
	if s.HasTxHighAlarm {
		base["tx_high_alarm_dbm"] = strconv.FormatFloat(s.TxHighAlarmDBM, 'f', -1, 64)
	}
	return base
}

// BuildSensorJetStreamEnvelopes converts hardware environmental sensor samples
// into canonical JetStream envelopes on metrics.hardware.sensors.
func BuildSensorJetStreamEnvelopes(deviceUID string, samples []HardwareSensorSample) []HardwareMetricEnvelope {
	return buildSensorJetStreamEnvelopesWithTarget(deviceUID, "", samples, time.Now().UTC())
}

func buildSensorJetStreamEnvelopesWithTarget(
	deviceUID, targetDeviceIP string,
	samples []HardwareSensorSample,
	observedAt time.Time,
) []HardwareMetricEnvelope {
	out := make([]HardwareMetricEnvelope, 0, len(samples))
	for _, s := range samples {
		tags := make(map[string]string, 13)
		tags["device_uid"] = deviceUID
		tags["sensor_index"] = s.SensorIndex
		tags["name"] = s.Name
		tags["sensor_class"] = s.SensorClass
		tags["status"] = s.Status
		tags["source"] = discoveryModeSNMP
		if targetDeviceIP != "" {
			tags["target_device_ip"] = targetDeviceIP
		}
		if s.EntityIndex != "" {
			tags["entity_index"] = s.EntityIndex
		}
		if s.IfIndex > 0 {
			tags["if_index"] = strconv.Itoa(s.IfIndex)
		}
		if s.HasLowWarn {
			tags["low_warn"] = strconv.FormatFloat(s.LowWarn, 'f', -1, 64)
		}
		if s.HasLowAlarm {
			tags["low_alarm"] = strconv.FormatFloat(s.LowAlarm, 'f', -1, 64)
		}
		if s.HasHighWarn {
			tags["high_warn"] = strconv.FormatFloat(s.HighWarn, 'f', -1, 64)
		}
		if s.HasHighAlarm {
			tags["high_alarm"] = strconv.FormatFloat(s.HighAlarm, 'f', -1, 64)
		}
		metricName := sensorMetricName(s.SensorClass)
		out = append(out, HardwareMetricEnvelope{
			Subject:    "metrics.hardware.sensors",
			Metric:     metricName,
			Value:      s.Value,
			Unit:       s.Unit,
			ObservedAt: observedAt,
			Tags:       tags,
		})
	}
	return out
}

func sensorMetricName(sensorClass string) string {
	switch sensorClass {
	case sensorClassTemperature:
		return "hardware.sensor.temperature"
	case sensorClassFan:
		return "hardware.sensor.fan_rpm"
	case sensorClassVoltage:
		return "hardware.sensor.voltage"
	case sensorClassCurrent:
		return "hardware.sensor.current"
	case sensorClassPower:
		return "hardware.sensor.power"
	default:
		return "hardware.sensor.value"
	}
}

// BuildResourceJetStreamEnvelopes converts hardware resource samples into
// canonical JetStream envelopes on metrics.hardware.resources.
func BuildResourceJetStreamEnvelopes(deviceUID string, samples []HardwareResourceSample) []HardwareMetricEnvelope {
	return buildResourceJetStreamEnvelopesWithTarget(deviceUID, "", samples, time.Now().UTC())
}

func buildResourceJetStreamEnvelopesWithTarget(
	deviceUID, targetDeviceIP string,
	samples []HardwareResourceSample,
	observedAt time.Time,
) []HardwareMetricEnvelope {
	out := make([]HardwareMetricEnvelope, 0, len(samples))
	for _, r := range samples {
		tags := make(map[string]string, 10)
		tags["device_uid"] = deviceUID
		tags["resource_key"] = r.ResourceKey
		tags["name"] = r.Name
		tags["category"] = r.Category
		tags["source"] = discoveryModeSNMP
		if targetDeviceIP != "" {
			tags["target_device_ip"] = targetDeviceIP
		}
		if r.Unit != "" {
			tags["unit"] = r.Unit
		}
		if r.HasUsed {
			tags["used"] = strconv.FormatFloat(r.Used, 'f', -1, 64)
		}
		if r.HasLimit && r.Limit > 0 {
			tags["limit_value"] = strconv.FormatFloat(r.Limit, 'f', -1, 64)
		}
		if !r.HasUtilization {
			tags["utilization_known"] = "false"
		}
		out = append(out, HardwareMetricEnvelope{
			Subject:      "metrics.hardware.resources",
			Metric:       "hardware.resource.utilization_pct",
			Value:        r.UtilizationPct,
			ValueMissing: !r.HasUtilization,
			Unit:         "%",
			ObservedAt:   observedAt,
			Tags:         tags,
		})
	}
	return out
}

// BuildEntityJetStreamEnvelopes converts ENTITY-MIB snapshots into canonical
// JetStream envelopes on metrics.hardware.resources for current-state projection.
func BuildEntityJetStreamEnvelopes(deviceUID string, entities map[string]HardwareEntitySnapshot) []HardwareMetricEnvelope {
	return buildEntityJetStreamEnvelopesWithTarget(deviceUID, "", entities, time.Now().UTC())
}

func buildEntityJetStreamEnvelopesWithTarget(
	deviceUID, targetDeviceIP string,
	entities map[string]HardwareEntitySnapshot,
	observedAt time.Time,
) []HardwareMetricEnvelope {
	keys := slices.Sorted(maps.Keys(entities))
	out := make([]HardwareMetricEnvelope, 0, len(keys))
	for _, k := range keys {
		ent := entities[k]
		tags := make(map[string]string, 15)
		tags["device_uid"] = deviceUID
		tags["entity_index"] = ent.EntityIndex
		tags["name"] = ent.Name
		tags["entity_class"] = ent.EntityClass
		tags["is_fru"] = strconv.FormatBool(ent.IsFRU)
		tags["source"] = discoveryModeSNMP
		if targetDeviceIP != "" {
			tags["target_device_ip"] = targetDeviceIP
		}
		if ent.ParentIndex != "" {
			tags["parent_index"] = ent.ParentIndex
		}
		if ent.Description != "" {
			tags["description"] = ent.Description
		}
		if ent.Vendor != "" {
			tags["vendor"] = ent.Vendor
		}
		if ent.ModelName != "" {
			tags["model_name"] = ent.ModelName
		}
		if ent.SerialNum != "" {
			tags["serial_number"] = ent.SerialNum
		}
		if ent.HardwareRev != "" {
			tags["hardware_rev"] = ent.HardwareRev
		}
		if ent.FirmwareRev != "" {
			tags["firmware_rev"] = ent.FirmwareRev
		}
		if ent.SoftwareRev != "" {
			tags["software_rev"] = ent.SoftwareRev
		}
		out = append(out, HardwareMetricEnvelope{
			Subject:    "metrics.hardware.resources",
			Metric:     "hardware.entity.present",
			Value:      1,
			Unit:       "1",
			ObservedAt: observedAt,
			Tags:       tags,
		})
	}
	return out
}
