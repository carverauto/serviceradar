package main

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

type CameraDescriptor struct {
	DeviceUID          string                `json:"device_uid"`
	Vendor             string                `json:"vendor"`
	CameraID           string                `json:"camera_id"`
	IP                 string                `json:"ip,omitempty"`
	DisplayName        string                `json:"display_name,omitempty"`
	AvailabilityStatus string                `json:"availability_status"`
	AvailabilityReason string                `json:"availability_reason,omitempty"`
	SourceURL          string                `json:"source_url,omitempty"`
	SourceOrigin       string                `json:"source_origin,omitempty"`
	StreamProfiles     []CameraStreamProfile `json:"stream_profiles"`
	Identity           map[string]any        `json:"identity,omitempty"`
	Metadata           map[string]any        `json:"metadata,omitempty"`
}

type CameraStreamProfile struct {
	ProfileName       string         `json:"profile_name"`
	VendorProfileID   string         `json:"vendor_profile_id,omitempty"`
	SourceURLOverride string         `json:"source_url_override,omitempty"`
	SourceOrigin      string         `json:"source_origin,omitempty"`
	RTSPTransport     string         `json:"rtsp_transport"`
	CodecHint         string         `json:"codec_hint"`
	RelayEligible     bool           `json:"relay_eligible"`
	Metadata          map[string]any `json:"metadata,omitempty"`
}

type InventoryDetails struct {
	CameraDescriptors []CameraDescriptor `json:"camera_descriptors"`
	InventoryComplete bool               `json:"inventory_complete"`
	CollectionError   string             `json:"collection_error,omitempty"`
}

type sdpVideoInfo struct {
	Codec     string
	Width     int
	Height    int
	Framerate float64
}

type rtspDialFunc func(endpoint sdk.RTSPEndpoint, timeout time.Duration, insecureSkipVerify bool) (sdk.RTSPTransport, error)

func probeRTSPProfile(dial rtspDialFunc, cam resolvedCamera, prof resolvedProfile, timeout time.Duration) (sdpVideoInfo, error) {
	rawURL := buildRTSPSourceURL(cam.RTSPScheme, cam.Host, cam.RTSPPort, prof.StreamPath, cam.Username, cam.Password)
	endpoint, err := sdk.ParseRTSPEndpoint(rawURL, cam.Username, cam.Password)
	if err != nil {
		return sdpVideoInfo{}, err
	}

	conn, err := dial(endpoint, timeout, cam.InsecureSkipVerify)
	if err != nil {
		return sdpVideoInfo{}, err
	}
	defer func() { _ = conn.Close() }()

	client := sdk.NewRTSPClient(conn, timeout, endpoint)
	client.Endpoint.RequestURI = endpoint.BaseURL + endpoint.RequestURI

	if _, err := client.DoRequest("OPTIONS", client.Endpoint.RequestURI, nil); err != nil {
		return sdpVideoInfo{}, fmt.Errorf("rtsp OPTIONS failed: %w", err)
	}

	desc, err := client.DoRequest("DESCRIBE", client.Endpoint.RequestURI, map[string]string{
		"Accept": "application/sdp",
	})
	if err != nil {
		return sdpVideoInfo{}, fmt.Errorf("rtsp DESCRIBE failed: %w", err)
	}

	info := parseSDPVideoInfo(desc.Body)
	if info.Codec == "" {
		if _, h264Err := sdk.ParseH264TrackFromSDP(endpoint, desc.Body); h264Err == nil {
			info.Codec = "h264"
		} else {
			info.Codec = prof.CodecHint
		}
	}
	return info, nil
}

func parseSDPVideoInfo(sdp []byte) sdpVideoInfo {
	var info sdpVideoInfo
	inVideo := false

	for _, rawLine := range strings.Split(string(sdp), "\n") {
		line := strings.TrimSpace(rawLine)
		if strings.HasPrefix(line, "m=") {
			inVideo = strings.HasPrefix(line, "m=video ")
			continue
		}
		if !inVideo {
			continue
		}

		lower := strings.ToLower(line)
		switch {
		case strings.HasPrefix(lower, "a=rtpmap:"):
			if strings.Contains(lower, "h264/") {
				info.Codec = "h264"
			} else if strings.Contains(lower, "h265/") || strings.Contains(lower, "hevc/") {
				info.Codec = "h265"
			}
		case strings.HasPrefix(lower, "a=framesize:"):
			// a=framesize:<pt> <width>-<height>
			fields := strings.Fields(line)
			if len(fields) >= 2 {
				w, h := parseDimensions(fields[1], "-")
				if w > 0 && h > 0 {
					info.Width, info.Height = w, h
				}
			}
		case strings.HasPrefix(lower, "a=x-dimensions:"):
			// a=x-dimensions:<width>,<height>
			val := strings.TrimSpace(line[len("a=x-dimensions:"):])
			w, h := parseDimensions(val, ",")
			if w > 0 && h > 0 {
				info.Width, info.Height = w, h
			}
		case strings.HasPrefix(lower, "a=cliprect:"):
			// a=cliprect:0,0,<height>,<width>
			val := strings.TrimSpace(line[len("a=cliprect:"):])
			parts := strings.Split(val, ",")
			if len(parts) == 4 {
				h, errH := strconv.Atoi(strings.TrimSpace(parts[2]))
				w, errW := strconv.Atoi(strings.TrimSpace(parts[3]))
				if errH == nil && errW == nil && w > 0 && h > 0 {
					info.Width, info.Height = w, h
				}
			}
		case strings.HasPrefix(lower, "a=framerate:"):
			val := strings.TrimSpace(line[len("a=framerate:"):])
			if fps, err := strconv.ParseFloat(val, 64); err == nil && fps > 0 {
				info.Framerate = fps
			}
		}
	}

	return info
}

func parseDimensions(raw, sep string) (int, int) {
	parts := strings.Split(strings.TrimSpace(raw), sep)
	if len(parts) != 2 {
		return 0, 0
	}
	w, errW := strconv.Atoi(strings.TrimSpace(parts[0]))
	h, errH := strconv.Atoi(strings.TrimSpace(parts[1]))
	if errW != nil || errH != nil || w <= 0 || h <= 0 {
		return 0, 0
	}
	return w, h
}

func collectInventory(cfg Config, omitAddresses bool, dial rtspDialFunc) (InventoryDetails, int, int, error) {
	targets, err := cfg.resolveTargets()
	if err != nil {
		return InventoryDetails{}, 0, 0, err
	}

	timeout := cfg.parseTimeout()
	descriptors := make([]CameraDescriptor, 0, len(targets))
	availableCount := 0
	allHealthy := true

	for _, cam := range targets {
		origin := buildRTSPOrigin(cam.RTSPScheme, cam.Host, cam.RTSPPort)
		profiles := make([]CameraStreamProfile, 0, len(cam.Profiles))
		camAvailable := false
		var firstErr error
		primaryURL := ""

		for i, prof := range cam.Profiles {
			fullURL := buildRTSPSourceURL(cam.RTSPScheme, cam.Host, cam.RTSPPort, prof.StreamPath, "", "")
			if i == 0 {
				primaryURL = fullURL
			}

			sdpInfo, probeErr := probeRTSPProfile(dial, cam, prof, timeout)
			codec := prof.CodecHint
			if sdpInfo.Codec != "" {
				codec = sdpInfo.Codec
			}

			meta := map[string]any{
				"source":               "rtsp-camera",
				"protocol":             cam.RTSPScheme,
				"insecure_skip_verify": cam.InsecureSkipVerify,
			}
			if cam.Username != "" {
				meta["auth_mode"] = "credentials"
			} else {
				meta["auth_mode"] = "none"
			}
			if sdpInfo.Width > 0 {
				meta["width"] = sdpInfo.Width
			}
			if sdpInfo.Height > 0 {
				meta["height"] = sdpInfo.Height
			}
			if sdpInfo.Framerate > 0 {
				meta["fps"] = sdpInfo.Framerate
			}

			sp := CameraStreamProfile{
				ProfileName:     prof.ProfileName,
				VendorProfileID: prof.VendorProfileID,
				SourceOrigin:    origin,
				RTSPTransport:   "tcp",
				CodecHint:       codec,
				RelayEligible:   codec == "h264",
				Metadata:        meta,
			}
			if !omitAddresses {
				sp.SourceURLOverride = fullURL
			}
			profiles = append(profiles, sp)

			if probeErr == nil {
				camAvailable = true
			} else if firstErr == nil {
				firstErr = probeErr
			}
		}

		status := "available"
		reason := ""
		if camAvailable {
			availableCount++
		} else {
			allHealthy = false
			status = "unavailable"
			if firstErr != nil {
				reason = firstErr.Error()
			} else {
				reason = "rtsp probe failed"
			}
		}

		identity := map[string]any{}
		if cam.MAC != "" {
			identity["mac"] = cam.MAC
		}
		if cam.Serial != "" {
			identity["serial"] = cam.Serial
		}

		desc := CameraDescriptor{
			DeviceUID:          cam.DeviceUID,
			Vendor:             cam.Vendor,
			CameraID:           cam.CameraID,
			IP:                 cam.IP,
			DisplayName:        cam.DisplayName,
			AvailabilityStatus: status,
			AvailabilityReason: reason,
			SourceOrigin:       origin,
			StreamProfiles:     profiles,
			Metadata: map[string]any{
				"plugin_id":            "rtsp-camera",
				"camera_host":          cam.Host,
				"insecure_skip_verify": cam.InsecureSkipVerify,
			},
		}
		if len(identity) > 0 {
			desc.Identity = identity
		}
		if !omitAddresses {
			desc.SourceURL = primaryURL
		}
		descriptors = append(descriptors, desc)
	}

	return InventoryDetails{
		CameraDescriptors: descriptors,
		InventoryComplete: allHealthy && len(descriptors) > 0,
	}, len(descriptors), availableCount, nil
}

func resolveCameraSource(cfg Config, req sdk.CameraSourceResolutionRequest) (string, string, error) {
	targets, err := cfg.resolveTargets()
	if err != nil {
		return "", sdk.CameraSourceFailureNotFound, err
	}

	wantCam := strings.TrimSpace(req.VendorCameraID)
	wantProfile := strings.TrimSpace(req.VendorProfileID)

	for _, cam := range targets {
		if cam.CameraID != wantCam {
			continue
		}
		if len(cam.Profiles) == 0 {
			return "", sdk.CameraSourceFailureNotFound, errSourceNotFound
		}
		if wantProfile == "" {
			p := cam.Profiles[0]
			return buildRTSPSourceURL(cam.RTSPScheme, cam.Host, cam.RTSPPort, p.StreamPath, cam.Username, cam.Password), "", nil
		}
		for _, p := range cam.Profiles {
			if p.VendorProfileID == wantProfile || p.ProfileName == wantProfile {
				return buildRTSPSourceURL(cam.RTSPScheme, cam.Host, cam.RTSPPort, p.StreamPath, cam.Username, cam.Password), "", nil
			}
		}
		return "", sdk.CameraSourceFailureNotFound, errSourceNotFound
	}

	return "", sdk.CameraSourceFailureNotFound, errSourceNotFound
}
