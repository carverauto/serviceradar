package main

import (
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

// ProtectFlags is the part of a camera's featureFlags the plugin reads. Only the
// bootstrap document carries isPtz, and only from Protect 2.10.10 on (name and
// version from the uiprotect library, not from Ubiquiti's documentation). The
// public API's featureFlags has no PTZ flag.
type ProtectFlags struct {
	IsPTZ *bool `json:"isPtz,omitempty"`
}

// protectCameraPTZ uses the controller's PTZ flag, else "PTZ" as a word in the
// vendor's model name: marketName in the bootstrap, type in both APIs. The name
// an operator gave the camera is not a model name and is never read.
func protectCameraPTZ(camera ProtectCamera) *CameraPTZ {
	if camera.FeatureFlags.IsPTZ != nil {
		return &CameraPTZ{Presets: *camera.FeatureFlags.IsPTZ}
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

// copyProtectPTZFlags adds the bootstrap's PTZ flags to cameras read from the
// public API, matched by camera ID.
func copyProtectPTZFlags(cameras, bootstrap []ProtectCamera) {
	flags := make(map[string]*bool, len(bootstrap))
	for _, camera := range bootstrap {
		flags[camera.ID] = camera.FeatureFlags.IsPTZ
	}
	for i := range cameras {
		if flag := flags[cameras[i].ID]; flag != nil {
			cameras[i].FeatureFlags.IsPTZ = flag
		}
	}
}
