package main

import (
	"encoding/json"
	"strings"
	"unicode"
)

// CameraPTZ is what a camera can be told to do. The public UniFi Protect API can
// send a PTZ camera to its home position and presets but has no call to hold a
// direction or a zoom, so only Presets is ever true. A report with every field
// false says the camera is not PTZ; a descriptor without one says nothing.
type CameraPTZ struct {
	PanTilt bool `json:"pan_tilt"`
	Zoom    bool `json:"zoom"`
	Presets bool `json:"presets"`
}

// protectPTZFlag reads isPtz from a camera's featureFlags. Only the bootstrap
// document carries it, and only from Protect 2.10.10 on (name and version from
// the uiprotect library, not from Ubiquiti's documentation). The public API's
// featureFlags has no PTZ flag. A nil flag with ok set means the flag is absent;
// ok false means featureFlags or isPtz could not be read.
func protectPTZFlag(featureFlags json.RawMessage) (flag *bool, ok bool) {
	if len(featureFlags) == 0 {
		return nil, true
	}
	var flags map[string]json.RawMessage
	if err := json.Unmarshal(featureFlags, &flags); err != nil {
		return nil, false
	}
	raw, found := flags["isPtz"]
	if !found || string(raw) == "null" {
		return nil, true
	}
	var isPTZ bool
	if err := json.Unmarshal(raw, &isPTZ); err != nil {
		return nil, false
	}
	return &isPTZ, true
}

// protectCameraPTZ uses the controller's PTZ flag, else "PTZ" as a word in the
// vendor's model name: marketName in the bootstrap, type in both APIs. The name
// an operator gave the camera is not a model name and is never read. A flag that
// cannot be read gives no report.
func protectCameraPTZ(camera ProtectCamera) *CameraPTZ {
	flag, ok := protectPTZFlag(camera.FeatureFlags)
	if !ok {
		return nil
	}
	if flag != nil {
		return &CameraPTZ{Presets: *flag}
	}

	words := strings.FieldsFunc(camera.MarketName+" "+camera.Type, func(r rune) bool {
		return !unicode.IsLetter(r) && !unicode.IsDigit(r)
	})
	if len(words) == 0 {
		return nil
	}
	for _, word := range words {
		if strings.EqualFold(word, "PTZ") {
			return &CameraPTZ{Presets: true}
		}
	}
	return &CameraPTZ{}
}

// copyProtectPTZFlags gives cameras read from the public API the bootstrap's
// featureFlags, matched by camera ID, wherever the bootstrap's PTZ flag is
// present or unreadable.
func copyProtectPTZFlags(cameras, bootstrap []ProtectCamera) {
	flags := make(map[string]json.RawMessage, len(bootstrap))
	for _, camera := range bootstrap {
		if flag, ok := protectPTZFlag(camera.FeatureFlags); !ok || flag != nil {
			flags[camera.ID] = camera.FeatureFlags
		}
	}
	for i := range cameras {
		if featureFlags, found := flags[cameras[i].ID]; found {
			cameras[i].FeatureFlags = featureFlags
		}
	}
}
