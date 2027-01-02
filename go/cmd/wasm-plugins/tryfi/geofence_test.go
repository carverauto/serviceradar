package main

import (
	"math"
	"testing"
)

func TestHaversineAndPointInPolygon(t *testing.T) {
	// ~111.195m per 0.001 degree of latitude.
	dist := haversineMeters(37.7749, -122.4194, 37.7759, -122.4194)
	if math.Abs(dist-111.2) > 1.0 {
		t.Fatalf("haversineMeters = %.2f, want ~111.2", dist)
	}

	yard := [][2]float64{
		{-122.4200, 37.7740},
		{-122.4180, 37.7740},
		{-122.4180, 37.7760},
		{-122.4200, 37.7760},
	}
	if !pointInPolygon(-122.4190, 37.7750, yard) {
		t.Fatal("expected center point inside polygon")
	}
	if pointInPolygon(-122.4150, 37.7750, yard) {
		t.Fatal("expected distant point outside polygon")
	}
	if pointInPolygon(-122.4190, 37.7750, yard[:2]) {
		t.Fatal("degenerate 2-vertex ring must return false")
	}
}

func TestEvaluateGeofence(t *testing.T) {
	yard := [][2]float64{
		{-122.4200, 37.7740},
		{-122.4180, 37.7740},
		{-122.4180, 37.7760},
		{-122.4200, 37.7760},
	}
	base := []baseSnapshot{{ID: "base-1", Name: "Home Base", HasPosition: true, Latitude: 40.7128, Longitude: -74.0060}}

	cases := []struct {
		name         string
		pet          petSnapshot
		bases        []baseSnapshot
		zones        []allowedZone
		homeRadiusM  float64
		wantHasZones bool
		wantIn       bool
		wantMinDist  float64
		wantZone     string
	}{
		{
			name:         "inside circle zone",
			pet:          petSnapshot{ID: "pet-1", HasLocation: true, Latitude: 37.7749, Longitude: -122.4194},
			zones:        []allowedZone{{ID: "z1", Name: "Home", HasCircle: true, CenterLat: 37.7749, CenterLon: -122.4194, RadiusM: 50}},
			wantHasZones: true,
			wantIn:       true,
			wantZone:     "Home",
		},
		{
			name:         "outside circle zone",
			pet:          petSnapshot{ID: "pet-1", HasLocation: true, Latitude: 37.7769, Longitude: -122.4194},
			zones:        []allowedZone{{ID: "z1", Name: "Home", HasCircle: true, CenterLat: 37.7749, CenterLon: -122.4194, RadiusM: 50}},
			wantHasZones: true,
			wantIn:       false,
			wantMinDist:  150,
			wantZone:     "Home",
		},
		{
			name:         "circle respects min(errorRadius, buffer)",
			pet:          petSnapshot{ID: "pet-1", HasLocation: true, Latitude: 37.7755, Longitude: -122.4194, ErrorRadiusM: 40},
			zones:        []allowedZone{{ID: "z1", Name: "Home", HasCircle: true, CenterLat: 37.7749, CenterLon: -122.4194, RadiusM: 50, ErrorRadiusBufferM: 25}},
			wantHasZones: true,
			wantIn:       true,
			wantZone:     "Home",
		},
		{
			name:         "circle buffer does not swallow large breach",
			pet:          petSnapshot{ID: "pet-1", HasLocation: true, Latitude: 37.7759, Longitude: -122.4194, ErrorRadiusM: 100},
			zones:        []allowedZone{{ID: "z1", Name: "Home", HasCircle: true, CenterLat: 37.7749, CenterLon: -122.4194, RadiusM: 50, ErrorRadiusBufferM: 20}},
			wantHasZones: true,
			wantIn:       false,
			wantMinDist:  30,
			wantZone:     "Home",
		},
		{
			name:         "inside polygon zone",
			pet:          petSnapshot{ID: "pet-1", HasLocation: true, Latitude: 37.7750, Longitude: -122.4190},
			zones:        []allowedZone{{ID: "p1", Name: "Yard", Polygon: yard}},
			wantHasZones: true,
			wantIn:       true,
			wantZone:     "Yard",
		},
		{
			name:         "outside polygon zone",
			pet:          petSnapshot{ID: "pet-1", HasLocation: true, Latitude: 37.7750, Longitude: -122.4170},
			zones:        []allowedZone{{ID: "p1", Name: "Yard", Polygon: yard}},
			wantHasZones: true,
			wantIn:       false,
			wantMinDist:  70,
			wantZone:     "Yard",
		},
		{
			name:         "polygon edge within error buffer",
			pet:          petSnapshot{ID: "pet-1", HasLocation: true, Latitude: 37.7750, Longitude: -122.4179, ErrorRadiusM: 20},
			zones:        []allowedZone{{ID: "p1", Name: "Yard", Polygon: yard, ErrorRadiusBufferM: 15}},
			wantHasZones: true,
			wantIn:       true,
			wantZone:     "Yard",
		},
		{
			name:         "pet_ids filter falls back to household base",
			pet:          petSnapshot{ID: "pet-2", HasLocation: true, Latitude: 40.7129, Longitude: -74.0060},
			bases:        base,
			zones:        []allowedZone{{ID: "z1", Name: "OtherDog", PetIDs: []string{"pet-1"}, HasCircle: true, CenterLat: 37.7749, CenterLon: -122.4194, RadiusM: 20}},
			homeRadiusM:  100,
			wantHasZones: true,
			wantIn:       true,
			wantZone:     "Home Base",
		},
		{
			name:         "no zones and no base position skips evaluation",
			pet:          petSnapshot{ID: "pet-1", HasLocation: true, Latitude: 37.7749, Longitude: -122.4194},
			bases:        []baseSnapshot{{ID: "base-no-pos", HasPosition: false}},
			wantHasZones: false,
			wantIn:       true,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := evaluateGeofence(tc.pet, tc.bases, tc.zones, tc.homeRadiusM)
			if got.HasZones != tc.wantHasZones || got.InAllowedZone != tc.wantIn {
				t.Fatalf("got %+v, want HasZones=%v InAllowedZone=%v", got, tc.wantHasZones, tc.wantIn)
			}
			if tc.wantZone != "" && got.ZoneName != tc.wantZone {
				t.Fatalf("ZoneName = %q, want %q", got.ZoneName, tc.wantZone)
			}
			if !tc.wantIn && got.DistanceOutsideM < tc.wantMinDist {
				t.Fatalf("DistanceOutsideM = %.2f, want >= %.2f", got.DistanceOutsideM, tc.wantMinDist)
			}
		})
	}
}
