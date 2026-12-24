package main

import (
	"net/url"
	"strconv"
	"strings"
)

// addAxisStreamSize adds the picture size (width, height) and the bitrate, in
// bits per second as UniFi Protect reports it, that a stream's parameters set,
// or the size the camera said it uses without one. Any other value the profile
// leaves to the camera's own default stays unreported.
func addAxisStreamSize(metadata map[string]interface{}, stream StreamInfo) {
	parsed, err := url.Parse(stream.URL)
	if err != nil {
		return
	}
	params := parsed.Query()

	size := stream.size
	if named, ok := parseAxisPictureSize(params.Get("resolution")); ok {
		size = named
	}
	if size.width > 0 && size.height > 0 {
		metadata["width"] = size.width
		metadata["height"] = size.height
	}
	if kbps := axisBitrateKbps(params); kbps > 0 {
		metadata["bitrate"] = kbps * 1000
	}
}

// axisBitrateKbps is the rate the camera is told to keep to: the maximum in MBR
// mode and the target average in ABR mode. A camera ignores the parameters of
// the other modes, VBR has no limit, and 0 leaves the limit to the camera.
func axisBitrateKbps(params url.Values) int {
	switch strings.ToLower(params.Get("videobitratemode")) {
	case "mbr":
		return positiveInt(params.Get("videomaxbitrate"))
	case "abr":
		return positiveInt(params.Get("videoabrtargetbitrate"))
	default:
		return 0
	}
}

func positiveInt(raw string) int {
	value, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil || value < 0 || value > 1_000_000 {
		return 0
	}
	return value
}
