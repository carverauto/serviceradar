package main

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
	"github.com/tidwall/gjson"
)

const (
	pluginID            = "tryfi"
	pluginVersion       = "0.1.0"
	actionCollect       = "tryfi.telemetry.collect"
	metricServiceName   = "tryfi"
	metricServiceType   = "pet_tracker"
	metricSource        = "plugin:tryfi"
	alertLogName        = "tryfi.alert"
	scopeMarkerLogName  = "tryfi.condition_scope"
	signalSchemaID      = "com.carverauto.tryfi.alert"
	signalSchemaVersion = "1.0.0"
	displayContractID   = "com.carverauto.tryfi.alert.display"
	displayContractVer  = "1.0.0"
	displayContractPath = "display/alert_event.display.json"
)

var (
	tryfiHTTP     httpDoer = &sdk.HTTPClient{MaxResponseBytes: sdk.MaxHTTPResponseBytes}
	forbiddenKeys          = []string{"password", "email", "username", "cookie", "set-cookie", "session_id", "sessionid", "authorization", "token", "access_token", "api_token"}
)

type config struct {
	ActionID          string
	TimeoutMS         int
	LowBatteryWarnPct int
	LowBatteryCritPct int
	HomeRadiusM       float64
	AllowedZones      []allowedZone
}

func runPlugin() error {
	primeTinyGoJSON()
	var raw json.RawMessage
	if err := sdk.GetConfig(&raw); err != nil {
		return submitResult(sdk.Critical("tryfi_config_read_failed"))
	}
	cfg, err := parseConfig(raw)
	if err != nil {
		return submitResult(sdk.Critical(err.Error()))
	}
	emit := func(instance string, records []sdk.TelemetryRecord) error {
		return sdk.EmitTelemetry(sdk.TelemetryBatch{
			Source:  sdk.TelemetrySource{SourceType: pluginID, SourceInstance: instance},
			Records: records,
		})
	}
	return submitResult(execute(cfg, tryfiHTTP, time.Now().UTC(), emit))
}

func parseConfig(raw []byte) (config, error) {
	root := gjson.ParseBytes(raw)
	if !root.IsObject() {
		return config{}, errors.New("tryfi_config_invalid")
	}
	inv := root.Get("action_invocation")
	inputs := inv.Get("input_values")
	for _, key := range forbiddenKeys {
		if root.Get(key).Exists() || inputs.Get(key).Exists() {
			return config{}, errors.New("tryfi_config_contains_credential")
		}
	}
	val := func(key string) gjson.Result {
		if v := inputs.Get(key); v.Exists() {
			return v
		}
		return root.Get(key)
	}
	cfg := config{
		ActionID:          strings.TrimSpace(inv.Get("action_id").String()),
		TimeoutMS:         boundedInt(val("timeout_ms"), 15000, 1000, 30000),
		LowBatteryWarnPct: boundedInt(val("low_battery_warn_pct"), 20, 1, 99),
		LowBatteryCritPct: boundedInt(val("low_battery_crit_pct"), 10, 1, 99),
		HomeRadiusM:       boundedFloat(val("home_radius_m"), defaultHomeRadiusM, minZoneRadiusM, maxZoneRadiusM),
	}
	if cfg.LowBatteryCritPct > cfg.LowBatteryWarnPct {
		cfg.LowBatteryCritPct = cfg.LowBatteryWarnPct
	}
	zonesField := val("allowed_zones")
	if zonesField.Exists() && zonesField.Type != gjson.Null {
		if !zonesField.IsArray() {
			return config{}, errors.New("tryfi_config_invalid_zone")
		}
		for _, z := range zonesField.Array() {
			zone, err := parseAllowedZone(z)
			if err != nil {
				return config{}, err
			}
			cfg.AllowedZones = append(cfg.AllowedZones, zone)
		}
	}
	return cfg, nil
}

func parseAllowedZone(z gjson.Result) (allowedZone, error) {
	if !z.IsObject() {
		return allowedZone{}, errors.New("tryfi_config_invalid_zone")
	}
	zone := allowedZone{
		ID:   strings.TrimSpace(z.Get("id").String()),
		Name: strings.TrimSpace(z.Get("name").String()),
	}
	if bufField := z.Get("error_radius_buffer_m"); bufField.Exists() && bufField.Type != gjson.Null {
		if bufField.Type != gjson.Number {
			return allowedZone{}, errors.New("tryfi_config_invalid_zone")
		}
		buf := bufField.Float()
		if math.IsNaN(buf) || math.IsInf(buf, 0) || buf < 0 || buf > maxErrorRadiusBufferM {
			return allowedZone{}, errors.New("tryfi_config_invalid_zone")
		}
		zone.ErrorRadiusBufferM = buf
	}
	if pids := z.Get("pet_ids"); pids.Exists() && pids.Type != gjson.Null {
		if !pids.IsArray() {
			return allowedZone{}, errors.New("tryfi_config_invalid_zone")
		}
		for _, pid := range pids.Array() {
			if id := strings.TrimSpace(pid.String()); id != "" {
				zone.PetIDs = append(zone.PetIDs, id)
			}
		}
	}
	cLat, cLon, rad := z.Get("center_lat"), z.Get("center_lon"), z.Get("radius_m")
	hasAnyCircle := (cLat.Exists() && cLat.Type != gjson.Null) ||
		(cLon.Exists() && cLon.Type != gjson.Null) ||
		(rad.Exists() && rad.Type != gjson.Null)
	polyField := z.Get("polygon")
	hasPoly := polyField.Exists() && polyField.Type != gjson.Null
	if hasAnyCircle == hasPoly {
		return allowedZone{}, errors.New("tryfi_config_invalid_zone")
	}
	if hasAnyCircle {
		if cLat.Type != gjson.Number || cLon.Type != gjson.Number || rad.Type != gjson.Number {
			return allowedZone{}, errors.New("tryfi_config_invalid_zone")
		}
		zone.HasCircle, zone.CenterLat, zone.CenterLon, zone.RadiusM = true, cLat.Float(), cLon.Float(), rad.Float()
	} else {
		if !polyField.IsArray() {
			return allowedZone{}, errors.New("tryfi_config_invalid_zone")
		}
		for _, pt := range polyField.Array() {
			if !pt.IsArray() {
				return allowedZone{}, errors.New("tryfi_config_invalid_zone")
			}
			coords := pt.Array()
			if len(coords) != 2 || coords[0].Type != gjson.Number || coords[1].Type != gjson.Number {
				return allowedZone{}, errors.New("tryfi_config_invalid_zone")
			}
			zone.Polygon = append(zone.Polygon, [2]float64{coords[0].Float(), coords[1].Float()})
		}
	}
	if !validZone(zone) {
		return allowedZone{}, errors.New("tryfi_config_invalid_zone")
	}
	return zone, nil
}

func execute(cfg config, doer httpDoer, now time.Time, emit func(string, []sdk.TelemetryRecord) error) *sdk.Result {
	if cfg.ActionID != "" && cfg.ActionID != actionCollect {
		return sdk.Unknown("tryfi_action_unsupported")
	}
	client := newTryFiClient(doer, cfg.TimeoutMS, func() time.Time { return now })
	snap, err := client.poll()
	if err != nil {
		return sdk.Critical(errorCode(err))
	}

	petCount, baseCount, breachCount := 0, 0, 0
	var emitErr string
	for _, hh := range snap.Households {
		metrics, events, hhBreaches := buildHouseholdTelemetry(hh, cfg, now)
		petCount += len(hh.Pets)
		baseCount += len(hh.Bases)
		breachCount += hhBreaches
		var records []sdk.TelemetryRecord
		if len(metrics) > 0 {
			records = append(records, sdk.NewServiceRadarMetricTelemetryRecordFromBatch(
				deterministicUUIDv7(now, "tryfi:metrics:"+hh.ID+":"+strconv.FormatInt(now.UnixNano(), 10)),
				sdk.MetricBatch{
					Resource:                 sdk.MetricResource{ServiceName: metricServiceName, ServiceType: metricServiceType},
					IngestIdentity:           sdk.MetricIngestIdentity{Source: metricSource, ProducerID: pluginID, ProducerKind: "wasm_plugin"},
					IngressTimestampUnixNano: uint64(now.UnixNano()),
					EmittedAtUnixNano:        uint64(now.UnixNano()),
					Metrics:                  metrics,
				},
			))
		}
		records = append(records, events...)
		if len(records) > 0 && emit != nil {
			if err := emit(hh.ID, records); err != nil {
				emitErr = "tryfi_emit_failed"
			}
		}
	}

	summary := fmt.Sprintf("TryFi: %d households, %d pets, %d bases, %d geofence breaches", len(snap.Households), petCount, baseCount, breachCount)
	if snap.SkippedCollarless > 0 {
		summary += fmt.Sprintf(" (%d collarless skipped)", snap.SkippedCollarless)
	}
	result := sdk.Ok(summary)
	if breachCount > 0 || emitErr != "" || len(snap.Warnings) > 0 {
		result = sdk.Warning(summary)
	}
	details, _ := json.Marshal(map[string]any{
		"households":         len(snap.Households),
		"pets":               petCount,
		"bases":              baseCount,
		"geofence_breaches":  breachCount,
		"skipped_collarless": snap.SkippedCollarless,
		"warnings":           snap.Warnings,
		"emit_error":         emitErr,
	})
	return result.WithObservedAt(now).WithLabel("source", pluginID).WithDetails(string(details))
}

func buildHouseholdTelemetry(hh householdSnapshot, cfg config, now time.Time) ([]sdk.Metric, []sdk.TelemetryRecord, int) {
	ref := alertSignalSchemaRef()
	scope := "tryfi:" + hh.ID
	var metrics []sdk.Metric
	var events []sdk.TelemetryRecord
	activeKeys := []string{}
	breaches := 0
	scopeComplete := !hh.Incomplete
	nowNS := uint64(now.UnixNano())

	for _, pet := range hh.Pets {
		gf := evaluateGeofence(pet, hh.Bases, cfg.AllowedZones, cfg.HomeRadiusM)
		hasMode := pet.OperationMode != ""
		lostMode := hasMode && strings.EqualFold(pet.OperationMode, "LOST_DOG")
		if !gf.Evaluated || !hasMode || pet.BatteryPercent == nil {
			scopeComplete = false
		}
		pointNS := nowNS
		if !pet.LastReportAt.IsZero() {
			pointNS = uint64(pet.LastReportAt.UnixNano())
		}
		attrs := []sdk.MetricStringMapEntry{
			{Key: "pet_id", Value: pet.ID}, {Key: "pet_name", Value: pet.Name},
			{Key: "household_id", Value: hh.ID}, {Key: "area_name", Value: pet.AreaName},
			{Key: "activity_type", Value: pet.ActivityType}, {Key: "connection_type", Value: pet.ConnectionType},
			{Key: "zone_name", Value: gf.ZoneName},
		}
		if pet.HasLocation {
			attrs = append(attrs,
				sdk.MetricStringMapEntry{Key: "latitude", Value: strconv.FormatFloat(pet.Latitude, 'f', 6, 64)},
				sdk.MetricStringMapEntry{Key: "longitude", Value: strconv.FormatFloat(pet.Longitude, 'f', 6, 64)},
			)
		}
		add := func(name, unit string, val float64) {
			metrics = append(metrics, sdk.Metric{
				Name: name, Kind: sdk.MetricKindGauge, Unit: unit,
				Points: []sdk.MetricPoint{{Value: val, ObservedAtUnixNano: pointNS, Attributes: attrs}},
			})
		}
		if gf.Evaluated {
			add("tryfi.pet.in_allowed_zone", "1", boolFloat(gf.InAllowedZone))
			add("tryfi.pet.distance_outside_zone_m", "m", gf.DistanceOutsideM)
		}
		if pet.HasLocation {
			add("tryfi.pet.latitude", "deg", pet.Latitude)
			add("tryfi.pet.longitude", "deg", pet.Longitude)
			if pet.ErrorRadiusM != nil {
				add("tryfi.pet.error_radius_m", "m", *pet.ErrorRadiusM)
			}
		}
		if pet.BatteryPercent != nil {
			add("tryfi.pet.battery_percent", "%", *pet.BatteryPercent)
		}
		if pet.SignalStrengthPercent != nil {
			add("tryfi.pet.signal_strength_percent", "%", *pet.SignalStrengthPercent)
		}
		if pet.DailySteps != nil {
			add("tryfi.pet.daily_steps", "1", *pet.DailySteps)
		}
		if pet.DailyDistanceM != nil {
			add("tryfi.pet.daily_distance_m", "m", *pet.DailyDistanceM)
		}
		if pet.SleepSeconds != nil {
			add("tryfi.pet.sleep_seconds", "s", *pet.SleepSeconds)
		}
		if pet.NapSeconds != nil {
			add("tryfi.pet.nap_seconds", "s", *pet.NapSeconds)
		}
		if hasMode {
			add("tryfi.pet.lost_mode", "1", boolFloat(lostMode))
		}
		if !pet.LastReportAt.IsZero() {
			add("tryfi.pet.location_age_seconds", "s", max(0, now.Sub(pet.LastReportAt).Seconds()))
		}

		eventTime := now
		if !pet.LastReportAt.IsZero() {
			eventTime = pet.LastReportAt
		}
		if gf.Evaluated && !gf.InAllowedZone {
			breaches++
			key := "tryfi:" + pet.ID + ":geofence"
			activeKeys = append(activeKeys, key)
			events = append(events, newAlertEvent(ref, scope, key, "geofence_breach", "critical", sdk.SeverityCritical, hh.ID, pet, eventTime,
				fmt.Sprintf("Pet %s is %.0fm outside allowed geofence zone", pet.Name, gf.DistanceOutsideM),
				map[string]any{"zone_name": gf.ZoneName, "distance_outside_zone_m": gf.DistanceOutsideM}))
		}
		if lostMode {
			key := "tryfi:" + pet.ID + ":lost_mode"
			activeKeys = append(activeKeys, key)
			events = append(events, newAlertEvent(ref, scope, key, "lost_mode", "critical", sdk.SeverityCritical, hh.ID, pet, eventTime,
				fmt.Sprintf("Pet %s collar is in LOST_DOG mode", pet.Name), nil))
		}
		if pet.BatteryPercent != nil && *pet.BatteryPercent <= float64(cfg.LowBatteryWarnPct) {
			level, sev := "warning", sdk.SeverityWarning
			if *pet.BatteryPercent <= float64(cfg.LowBatteryCritPct) {
				level, sev = "critical", sdk.SeverityCritical
			}
			key := "tryfi:" + pet.ID + ":low_battery"
			activeKeys = append(activeKeys, key)
			events = append(events, newAlertEvent(ref, scope, key, "low_battery", level, sev, hh.ID, pet, eventTime,
				fmt.Sprintf("Pet %s collar battery is at %.0f%%", pet.Name, *pet.BatteryPercent),
				map[string]any{"battery_percent": *pet.BatteryPercent}))
		}
	}

	for _, base := range hh.Bases {
		if base.Online == nil {
			continue
		}
		attrs := []sdk.MetricStringMapEntry{{Key: "base_id", Value: base.ID}, {Key: "base_name", Value: base.Name}, {Key: "household_id", Value: hh.ID}}
		if base.HasPosition {
			attrs = append(attrs,
				sdk.MetricStringMapEntry{Key: "latitude", Value: strconv.FormatFloat(base.Latitude, 'f', 6, 64)},
				sdk.MetricStringMapEntry{Key: "longitude", Value: strconv.FormatFloat(base.Longitude, 'f', 6, 64)},
			)
		}
		ptNS := nowNS
		if !base.InfoLastUpdated.IsZero() {
			ptNS = uint64(base.InfoLastUpdated.UnixNano())
		}
		metrics = append(metrics, sdk.Metric{
			Name: "tryfi.base.online", Kind: sdk.MetricKindGauge, Unit: "1",
			Points: []sdk.MetricPoint{{Value: boolFloat(*base.Online), ObservedAtUnixNano: ptNS, Attributes: attrs}},
		})
	}

	if scopeComplete {
		sort.Strings(activeKeys)
		marker := sdk.NewOCSFEventLogActivity("TryFi condition scope snapshot", sdk.SeverityInfo)
		marker.ID = deterministicUUIDv7(now, "tryfi:scope_complete:"+scope+":"+strings.Join(activeKeys, ",")+":"+strconv.FormatInt(now.UnixNano(), 10))
		marker.Time, marker.LogProvider, marker.LogName = now, pluginID, scopeMarkerLogName
		marker.Unmapped = map[string]any{"condition_scope_complete": scope, "active_condition_keys": activeKeys, "household_id": hh.ID, "source_instance": hh.ID}
		events = append(events, sdk.NewOCSFTelemetryRecord(marker).WithSignalSchemaRef(ref))
	}
	return metrics, events, breaches
}

func newAlertEvent(ref sdk.SignalSchemaRef, scope, key, alert, level string, sev sdk.Severity, hhID string, pet petSnapshot, at time.Time, msg string, extra map[string]any) sdk.TelemetryRecord {
	ev := sdk.NewOCSFEventLogActivity(msg, sev)
	ev.ID = deterministicUUIDv7(at, "tryfi:event:"+scope+":"+key+":"+alert+":"+level+":"+strconv.FormatInt(at.UnixNano(), 10))
	ev.Time, ev.LogProvider, ev.LogName = at, pluginID, alertLogName
	ev.Device = map[string]any{"uid": "tryfi:pet:" + pet.ID, "type": "pet_collar", "name": pet.Name}
	unmapped := map[string]any{"condition_key": key, "condition_scope": scope, "level": level, "alert": alert, "pet_id": pet.ID, "pet_name": pet.Name, "household_id": hhID, "source_instance": hhID}
	if pet.HasLocation {
		unmapped["latitude"], unmapped["longitude"] = pet.Latitude, pet.Longitude
	}
	for k, v := range extra {
		unmapped[k] = v
	}
	ev.Unmapped = unmapped
	return sdk.NewOCSFTelemetryRecord(ev).WithSignalSchemaRef(ref)
}

func deterministicUUIDv7(at time.Time, seed string) string {
	var tsMS uint64
	if ms := at.UTC().UnixMilli(); ms > 0 {
		tsMS = uint64(ms)
	}
	sum := sha256.Sum256([]byte(seed))
	var b [16]byte
	b[0] = byte(tsMS >> 40)
	b[1] = byte(tsMS >> 32)
	b[2] = byte(tsMS >> 24)
	b[3] = byte(tsMS >> 16)
	b[4] = byte(tsMS >> 8)
	b[5] = byte(tsMS)
	copy(b[6:16], sum[:10])
	b[6] = (b[6] & 0x0f) | 0x70
	b[8] = (b[8] & 0x3f) | 0x80
	const hexDigits = "0123456789abcdef"
	var out [36]byte
	o := 0
	for i, v := range b {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			out[o] = '-'
			o++
		}
		out[o] = hexDigits[v>>4]
		out[o+1] = hexDigits[v&0x0f]
		o += 2
	}
	return string(out[:])
}

func alertSignalSchemaRef() sdk.SignalSchemaRef {
	return sdk.SignalSchemaRef{
		ProducerID: pluginID, ProducerVersion: pluginVersion, SchemaID: signalSchemaID, SchemaVersion: signalSchemaVersion,
		DisplayContractID: displayContractID, DisplayContractVersion: displayContractVer, DisplayContract: displayContractPath,
		SignalType: sdk.SignalSchemaSignalTypeEvent, PayloadKind: sdk.SignalSchemaPayloadKindOCSFEvent,
	}
}

func boundedInt(v gjson.Result, def, lo, hi int) int {
	if !v.Exists() || v.Type != gjson.Number {
		return def
	}
	return min(max(int(v.Int()), lo), hi)
}

func boundedFloat(v gjson.Result, def, lo, hi float64) float64 {
	if !v.Exists() || v.Type != gjson.Number {
		return def
	}
	return min(max(v.Float(), lo), hi)
}

func boolFloat(v bool) float64 {
	if v {
		return 1
	}
	return 0
}

func submitResult(r *sdk.Result) error {
	return sdk.Execute(func() (*sdk.Result, error) { return r, nil })
}

func primeTinyGoJSON() {
	_, _ = json.Marshal(map[string]any{"n": 0})
	_, _ = json.Marshal(sdk.OCSFEvent{})
}
