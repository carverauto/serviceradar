package replayer

import (
	"strings"
	"testing"
)

func TestEmbeddedLockAndPathsAreValid(t *testing.T) {
	lock, err := ParseLock(defaultLock)
	if err != nil {
		t.Fatalf("embedded clips.lock.json: %v", err)
	}
	if len(lock.Clips) != 3 {
		t.Fatalf("expected 3 locked clips, got %d", len(lock.Clips))
	}
	paths, err := ParsePaths(defaultPaths, lock)
	if err != nil {
		t.Fatalf("embedded paths.json: %v", err)
	}
	if len(paths.Paths) != 6 {
		t.Fatalf("expected 6 paths, got %d", len(paths.Paths))
	}
	// Every locked clip is served at least once.
	served := map[string]bool{}
	for _, p := range paths.Paths {
		served[p.Clip] = true
	}
	for _, c := range lock.Clips {
		if !served[c.Name] {
			t.Errorf("locked clip %q has no path", c.Name)
		}
	}
}

// The demo's camera configuration uses each -b path as the sub stream of the
// path it is named after, so the two must show the same video at once.
func TestSubPathsFollowTheirMainPath(t *testing.T) {
	lock, err := ParseLock(defaultLock)
	if err != nil {
		t.Fatal(err)
	}
	paths, err := ParsePaths(defaultPaths, lock)
	if err != nil {
		t.Fatal(err)
	}
	byName := map[string]RTSPPath{}
	for _, p := range paths.Paths {
		byName[p.Path] = p
	}
	for _, main := range paths.Paths {
		if strings.HasSuffix(main.Path, "-b") {
			continue
		}
		if main.Rendition != RenditionMain {
			t.Errorf("%s serves %q, want main", main.Path, main.Rendition)
		}
		want := main
		want.Path, want.Rendition = main.Path+"-b", RenditionSub
		if got := byName[want.Path]; got != want {
			t.Errorf("sub path of %s = %+v, want %+v", main.Path, got, want)
		}
	}
}

func TestParseLockRejects(t *testing.T) {
	valid := defaultLock
	cases := map[string]func(string) string{
		"bad version": func(s string) string { return strings.Replace(s, `"version": 1`, `"version": 2`, 1) },
		"empty bucket": func(s string) string {
			return strings.Replace(s, `"bucket": "serviceradar-demo-drone-clips"`, `"bucket": ""`, 1)
		},
		"short sha": func(s string) string {
			return strings.Replace(s, "21c49f2162047ca816946ddd6fcc59d64881a161daca4760f20dd46eb0a4598f", "21c49f21", 1)
		},
		"non-hex sha": func(s string) string {
			return strings.Replace(s, "21c49f2162047ca816946ddd6fcc59d64881a161daca4760f20dd46eb0a4598f", strings.Repeat("z", 64), 1)
		},
		"zero duration": func(s string) string {
			return strings.Replace(s, `"duration_seconds": 27.094`, `"duration_seconds": 0`, 1)
		},
		"missing license": func(s string) string { return strings.Replace(s, `"license": "CC BY 2.0"`, `"license": ""`, 1) },
		"bad key charset": func(s string) string {
			return strings.Replace(s, `"key": "highway-401.mp4"`, `"key": "highway 401.mp4"`, 1)
		},
		"duplicate name": func(s string) string {
			return strings.Replace(s, `"name": "quarry-excavators"`, `"name": "highway-401"`, 1)
		},
		"unknown field":   func(s string) string { return strings.Replace(s, `"bucket":`, `"bogus": 1, "bucket":`, 1) },
		"not json":        func(s string) string { return s[:len(s)-10] },
		"empty clips":     func(s string) string { return `{"version": 1, "bucket": "b", "clips": []}` },
		"zero resolution": func(s string) string { return strings.Replace(s, `"width": 1920`, `"width": 0`, 1) },
		"duplicate key": func(s string) string {
			return strings.Replace(s, `"key": "quarry-excavators.mp4"`, `"key": "highway-401.mp4"`, 1)
		},
		"empty clip name": func(s string) string { return strings.Replace(s, `"name": "highway-401"`, `"name": ""`, 1) },
		"missing source": func(s string) string {
			return strings.Replace(s, `"source_url": "https://commons.wikimedia.org/wiki/File:Aerial_view_(zoom_in)_of_overpasses_crossing_over_Highway_401_during_sunset_in_Toronto,_Canada..webm"`, `"source_url": ""`, 1)
		},
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := ParseLock([]byte(mutate(string(valid)))); err == nil {
				t.Fatalf("expected error, got nil")
			}
		})
	}
}

func TestParsePathsRejects(t *testing.T) {
	lock, err := ParseLock(defaultLock)
	if err != nil {
		t.Fatal(err)
	}
	valid := defaultPaths
	cases := map[string]func(string) string{
		"unknown clip":      func(s string) string { return strings.Replace(s, `"clip": "highway-401"`, `"clip": "nope"`, 1) },
		"unknown rendition": func(s string) string { return strings.Replace(s, `"rendition": "sub"`, `"rendition": "tiny"`, 1) },
		"offset at end": func(s string) string {
			return strings.Replace(s, `"start_offset_seconds": 0`, `"start_offset_seconds": 27.094`, 1)
		},
		"offset past end": func(s string) string {
			return strings.Replace(s, `"start_offset_seconds": 0`, `"start_offset_seconds": 99`, 1)
		},
		"negative offset": func(s string) string {
			return strings.Replace(s, `"start_offset_seconds": 0`, `"start_offset_seconds": -1`, 1)
		},
		"duplicate path": func(s string) string {
			return strings.Replace(s, `"path": "drone-highway-b"`, `"path": "drone-highway"`, 1)
		},
		"empty path name": func(s string) string { return strings.Replace(s, `"path": "drone-highway"`, `"path": ""`, 1) },
		"bad path charset": func(s string) string {
			return strings.Replace(s, `"path": "drone-highway"`, `"path": "drone highway"`, 1)
		},
		"bad version": func(s string) string { return strings.Replace(s, `"version": 1`, `"version": 9`, 1) },
		"no paths":    func(s string) string { return `{"version": 1, "paths": []}` },
	}
	for name, mutate := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := ParsePaths([]byte(mutate(string(valid))), lock); err == nil {
				t.Fatalf("expected error, got nil")
			}
		})
	}
}

func TestClipByName(t *testing.T) {
	lock, err := ParseLock(defaultLock)
	if err != nil {
		t.Fatal(err)
	}
	c, ok := lock.ClipByName("tamarama-surf")
	if !ok {
		t.Fatalf("missing clip")
	}
	if c.Width != 1280 || c.Height != 720 {
		t.Fatalf("unexpected resolution %dx%d", c.Width, c.Height)
	}
	if _, ok := lock.ClipByName("nope"); ok {
		t.Fatalf("unexpected hit")
	}
}

func TestConfigFromEnvMQTTWiring(t *testing.T) {
	t.Setenv("REPLAYER_S3_ENDPOINT", "https://s3.example.test")
	t.Setenv("REPLAYER_S3_BUCKET", "synthetic-bucket")
	t.Setenv("REPLAYER_S3_ACCESS_KEY", "synth-ak")
	t.Setenv("REPLAYER_S3_SECRET_KEY", "synth-sk")
	t.Setenv("MQTT_BROKER_ADDR", "")

	cfg, err := ConfigFromEnv()
	if err != nil {
		t.Fatalf("ConfigFromEnv (mqtt disabled): %v", err)
	}
	if cfg.MQTT.Enabled() {
		t.Fatal("expected MQTT emitter to remain opt-in disabled when MQTT_BROKER_ADDR is empty")
	}

	t.Setenv("MQTT_BROKER_ADDR", "broker.example.test:8883")
	t.Setenv("MQTT_CAMERA_SERIALS", "")
	t.Setenv("MQTT_USERNAME", "")
	t.Setenv("MQTT_PASSWORD", "")

	cfg, err = ConfigFromEnv()
	if err != nil {
		t.Fatalf("ConfigFromEnv (mqtt enabled): %v", err)
	}
	if !cfg.MQTT.Enabled() {
		t.Fatal("expected MQTT emitter to be enabled when MQTT_BROKER_ADDR is set")
	}
	if cfg.MQTT.ClientID != "rtsp-replayer" {
		t.Fatalf("ClientID = %q, want rtsp-replayer", cfg.MQTT.ClientID)
	}
	if len(cfg.MQTT.CameraSerials) != 6 || cfg.MQTT.CameraSerials[0] != "drone-highway" {
		t.Fatalf("CameraSerials = %v, want 6 embedded paths starting with drone-highway", cfg.MQTT.CameraSerials)
	}

	t.Setenv("MQTT_PASSWORD", "secret-without-user")
	if _, err := ConfigFromEnv(); err == nil {
		t.Fatal("expected ConfigFromEnv to reject MQTT_PASSWORD without MQTT_USERNAME")
	}
}
