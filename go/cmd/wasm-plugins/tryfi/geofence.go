package main

import (
	"math"
	"strings"
)

const (
	earthRadiusMeters     = 6371000.0
	maxErrorRadiusBufferM = 500.0
	minZoneRadiusM        = 1.0
	maxZoneRadiusM        = 100000.0
	defaultHomeRadiusM    = 100.0
)

type allowedZone struct {
	ID, Name           string
	PetIDs             []string
	ErrorRadiusBufferM float64
	HasCircle          bool
	CenterLat          float64
	CenterLon          float64
	RadiusM            float64
	Polygon            [][2]float64 // [lon, lat]
}

type geofenceResult struct {
	Evaluated        bool
	InAllowedZone    bool
	DistanceOutsideM float64
	ZoneName         string
}

func validCoord(lat, lon float64) bool {
	return !math.IsNaN(lat) && !math.IsNaN(lon) && !math.IsInf(lat, 0) && !math.IsInf(lon, 0) &&
		lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180
}

func validZone(z allowedZone) bool {
	if math.IsNaN(z.ErrorRadiusBufferM) || math.IsInf(z.ErrorRadiusBufferM, 0) ||
		z.ErrorRadiusBufferM < 0 || z.ErrorRadiusBufferM > maxErrorRadiusBufferM {
		return false
	}
	hasPoly := len(z.Polygon) > 0
	if z.HasCircle == hasPoly {
		return false
	}
	if z.HasCircle {
		return validCoord(z.CenterLat, z.CenterLon) &&
			!math.IsNaN(z.RadiusM) && !math.IsInf(z.RadiusM, 0) &&
			z.RadiusM >= minZoneRadiusM && z.RadiusM <= maxZoneRadiusM
	}
	if len(z.Polygon) < 3 {
		return false
	}
	for _, pt := range z.Polygon {
		if !validCoord(pt[1], pt[0]) {
			return false
		}
	}
	return true
}

func haversineMeters(lat1, lon1, lat2, lon2 float64) float64 {
	const d2r = math.Pi / 180.0
	dLat, dLon := (lat2-lat1)*d2r, (lon2-lon1)*d2r
	a := math.Sin(dLat/2)*math.Sin(dLat/2) +
		math.Cos(lat1*d2r)*math.Cos(lat2*d2r)*math.Sin(dLon/2)*math.Sin(dLon/2)
	return earthRadiusMeters * 2 * math.Atan2(math.Sqrt(a), math.Sqrt(math.Max(0, 1-a)))
}

// pointInPolygon tests whether (lon, lat) lies inside ring ([lon, lat]) via ray casting.
func pointInPolygon(lon, lat float64, ring [][2]float64) bool {
	if len(ring) < 3 {
		return false
	}
	inside, j := false, len(ring)-1
	for i := 0; i < len(ring); i++ {
		xi, yi, xj, yj := ring[i][0], ring[i][1], ring[j][0], ring[j][1]
		if (yi > lat) != (yj > lat) && lon < (xj-xi)*(lat-yi)/(yj-yi)+xi {
			inside = !inside
		}
		j = i
	}
	return inside
}

func minPointToPolygonMeters(lon, lat float64, ring [][2]float64) float64 {
	const degToM = earthRadiusMeters * math.Pi / 180.0
	cosLat := math.Cos(lat * math.Pi / 180.0)
	minDist, j := math.MaxFloat64, len(ring)-1
	for i := 0; i < len(ring); i++ {
		x1, y1 := (ring[j][0]-lon)*degToM*cosLat, (ring[j][1]-lat)*degToM
		x2, y2 := (ring[i][0]-lon)*degToM*cosLat, (ring[i][1]-lat)*degToM
		dx, dy := x2-x1, y2-y1
		var d float64
		if segLenSq := dx*dx + dy*dy; segLenSq == 0 {
			d = math.Hypot(x1, y1)
		} else {
			t := min(max(-(x1*dx+y1*dy)/segLenSq, 0), 1)
			d = math.Hypot(x1+t*dx, y1+t*dy)
		}
		if d < minDist {
			minDist = d
		}
		j = i
	}
	return minDist
}

func zoneAppliesToPet(z allowedZone, petID string) bool {
	if len(z.PetIDs) == 0 {
		return true
	}
	for _, id := range z.PetIDs {
		if strings.TrimSpace(id) == petID {
			return true
		}
	}
	return false
}

func zoneErrorBuffer(errorRadiusM, zoneBufferM float64) float64 {
	if errorRadiusM <= 0 || zoneBufferM <= 0 {
		return 0
	}
	return min(errorRadiusM, min(zoneBufferM, maxErrorRadiusBufferM))
}

func evaluateGeofence(pet petSnapshot, bases []baseSnapshot, zones []allowedZone, homeRadiusM float64) geofenceResult {
	if !pet.HasLocation || !validCoord(pet.Latitude, pet.Longitude) {
		return geofenceResult{}
	}
	if homeRadiusM <= 0 {
		homeRadiusM = defaultHomeRadiusM
	}

	var applicable []allowedZone
	for _, z := range zones {
		if zoneAppliesToPet(z, pet.ID) && validZone(z) {
			applicable = append(applicable, z)
		}
	}
	if len(applicable) == 0 {
		for _, b := range bases {
			if b.HasPosition && validCoord(b.Latitude, b.Longitude) {
				name := strings.TrimSpace(b.Name)
				if name == "" {
					name = "Home Base"
				}
				applicable = append(applicable, allowedZone{ID: "base:" + b.ID, Name: name, HasCircle: true, CenterLat: b.Latitude, CenterLon: b.Longitude, RadiusM: homeRadiusM})
				break
			}
		}
	}
	if len(applicable) == 0 {
		return geofenceResult{}
	}

	var errRadius float64
	if pet.ErrorRadiusM != nil {
		errRadius = *pet.ErrorRadiusM
	}
	minOutside, nearest := math.MaxFloat64, ""
	for _, z := range applicable {
		buf := zoneErrorBuffer(errRadius, z.ErrorRadiusBufferM)
		name := strings.TrimSpace(z.Name)
		if name == "" {
			name = strings.TrimSpace(z.ID)
		}
		var outside float64
		if z.HasCircle {
			outside = haversineMeters(pet.Latitude, pet.Longitude, z.CenterLat, z.CenterLon) - z.RadiusM - buf
		} else {
			if pointInPolygon(pet.Longitude, pet.Latitude, z.Polygon) {
				return geofenceResult{Evaluated: true, InAllowedZone: true, ZoneName: name}
			}
			outside = minPointToPolygonMeters(pet.Longitude, pet.Latitude, z.Polygon) - buf
		}
		if outside <= 0 {
			return geofenceResult{Evaluated: true, InAllowedZone: true, ZoneName: name}
		}
		if outside < minOutside {
			minOutside, nearest = outside, name
		}
	}
	return geofenceResult{Evaluated: true, InAllowedZone: false, DistanceOutsideM: minOutside, ZoneName: nearest}
}
