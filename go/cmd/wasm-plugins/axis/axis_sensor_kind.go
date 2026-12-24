package main

import "strings"

const (
	axisSensorKindCamera = "camera"
	axisSensorKindRadar  = "radar"

	// axisRadarProductType is the ProdType of a standalone AXIS radar.
	axisRadarProductType = "Security Radar"
)

// axisSensorKind is what the device senses with, read from the product type
// inventory already collected. It is empty when the device reported none.
func axisSensorKind(deviceInfo map[string]string) string {
	productType := strings.TrimSpace(firstNonEmpty(deviceInfo, "ProdType"))
	switch {
	case productType == "":
		return ""
	case strings.EqualFold(productType, axisRadarProductType):
		return axisSensorKindRadar
	default:
		return axisSensorKindCamera
	}
}
