package main

// axisRadarEventTopicFilters are the topics a radar is asked for when no filter
// is configured: every alarm its scenarios raise, and its own fault.
const axisRadarEventTopicFilters = "tnsaxis:RadarSource//.\n" +
	"tns1:Device/tnsaxis:HardwareFailure/RadarFailure"

// axisWebSocketTopicFilters is the filter list for WebSocket events. A
// configured list always wins.
func axisWebSocketTopicFilters(configured string, deviceInfo map[string]string) string {
	if len(parseAxisTopicFilters(configured)) == 0 && axisSensorKind(deviceInfo) == axisSensorKindRadar {
		return axisRadarEventTopicFilters
	}
	return configured
}
