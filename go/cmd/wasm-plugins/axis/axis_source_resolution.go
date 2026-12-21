package main

import (
	"context"
	"errors"
	"net/url"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"

	"github.com/carverauto/serviceradar/contrib/plugins/go/axis/internal/axisref"
)

// Host ABI error codes the SDK reports as sdk.HostError for http_request. The
// agent returns timeoutHostErrorCode when the request deadline passed and
// deniedHostErrorCode when its egress or credential policy refused the
// request. Every other transport failure (DNS, refused, unreachable, TLS) is
// one internal error code and cannot be told apart.
const (
	deniedHostErrorCode  int32 = -2
	timeoutHostErrorCode int32 = -6
)

const axisStreamProfileListPath = "/axis-cgi/streamprofile.cgi?list"

// axisSourceFailure is a resolution failure. detail is shown to operators and
// never holds an address or credential.
type axisSourceFailure struct {
	class  string
	detail string
}

// handleAxisSourceResolution answers a camera source resolution request when
// the run carries one. It reports whether the run was a resolution run; such a
// run never falls through to inventory.
func handleAxisSourceResolution(raw []byte) bool {
	request, requested, err := sdk.ParseCameraSourceResolutionRequest(raw)
	if err != nil {
		_ = sdk.Execute(func() (*sdk.Result, error) {
			return sdk.Unknown("camera source resolution request rejected: " + err.Error()), nil
		})
		return true
	}
	if !requested {
		return false
	}

	sourceURL, failure := resolveAxisCameraSource(context.Background(), raw, request)
	if failure != nil {
		err = sdk.SubmitCameraSourceFailure(failure.class, failure.detail)
	} else {
		err = sdk.SubmitCameraSourceURL(sourceURL)
	}
	if err != nil {
		sdk.Log.Error("failed to submit camera source resolution")
	}
	return true
}

func resolveAxisCameraSource(ctx context.Context, raw []byte, request sdk.CameraSourceResolutionRequest) (string, *axisSourceFailure) {
	cfg, targets, err := decodeTargets(raw)
	if err != nil {
		return "", &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the plugin configuration is not readable"}
	}
	if len(targets) == 0 {
		return "", &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the plugin configuration has no usable camera address"}
	}

	if len(targets) == 1 {
		cfg.Host = targets[0].Host
		client, clientErr := newAxisHTTPClient(cfg, 10*time.Second)
		if clientErr != nil {
			return "", &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the plugin configuration has no usable camera address"}
		}
		return resolveAxisSourceFromCamera(ctx, client, cfg, request.VendorProfileID)
	}

	return resolveAxisSourceFromFleet(ctx, cfg, targets, request)
}

// resolveAxisSourceFromFleet locates the camera matching request.VendorCameraID
// inside a multi-camera assignment. It first attempts an O(1) match using each
// target's metadata (serial, normalized MAC, host, hostname, or device UID),
// then falls back to probing device identity across targets when metadata is
// incomplete.
func resolveAxisSourceFromFleet(
	ctx context.Context,
	baseCfg Config,
	targets []axisTarget,
	request sdk.CameraSourceResolutionRequest,
) (string, *axisSourceFailure) {
	vendorCameraID := strings.TrimSpace(request.VendorCameraID)
	for _, target := range targets {
		if target.matchesVendorCameraID(vendorCameraID) {
			targetCfg := baseCfg
			targetCfg.Host = target.Host
			client, err := newAxisHTTPClient(targetCfg, 10*time.Second)
			if err != nil {
				return "", &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the plugin configuration has no usable camera address"}
			}
			return resolveAxisSourceFromCamera(ctx, client, targetCfg, request.VendorProfileID)
		}
	}

	// Fallback: probe device identity on targets until we find the matching serial/MAC.
	var anyContacted bool
	var firstFailure *axisSourceFailure
	normNeedle := normalizeHexIdentifier(vendorCameraID)

	for _, target := range targets {
		targetCfg := baseCfg
		targetCfg.Host = target.Host
		client, err := newAxisHTTPClient(targetCfg, 10*time.Second)
		if err != nil {
			continue
		}
		info, endpoints := collectBasicDeviceInfo(ctx, client)
		if len(info) == 0 {
			if firstFailure == nil {
				firstFailure = classifyProbeEndpointsFailure(endpoints)
			}
			continue
		}
		anyContacted = true
		if deviceInfoMatchesVendorCameraID(info, vendorCameraID, normNeedle) {
			return resolveAxisSourceFromCamera(ctx, client, targetCfg, request.VendorProfileID)
		}
	}

	if !anyContacted && firstFailure != nil {
		return "", firstFailure
	}
	return "", &axisSourceFailure{sdk.CameraSourceFailureNotFound, "no camera in this assignment matches the requested camera id"}
}

func deviceInfoMatchesVendorCameraID(info map[string]string, vendorCameraID, normNeedle string) bool {
	for _, key := range []string{"S.Nbr", "SerialNumber", "Serial"} {
		if val := strings.TrimSpace(info[key]); val != "" && strings.EqualFold(val, vendorCameraID) {
			return true
		}
	}
	if normNeedle != "" {
		for _, key := range []string{"S.Nbr", "SerialNumber", "Serial", "MACAddress", "root.Network.eth0.MACAddress", "Network.HWaddress", "root.Network.HWaddress"} {
			if norm := normalizeHexIdentifier(info[key]); norm != "" && norm == normNeedle {
				return true
			}
		}
	}
	return false
}

func classifyProbeEndpointsFailure(endpoints []EndpointResult) *axisSourceFailure {
	for _, ep := range endpoints {
		if ep.Status == 401 || ep.Status == 403 {
			return &axisSourceFailure{sdk.CameraSourceFailureAuthentication, "the camera rejected the plugin credentials"}
		}
	}
	return &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the camera could not be reached"}
}

// resolveAxisSourceFromCamera rebuilds the RTSP address the inventory reports
// for one stream profile. It reads the stream profile list through the same
// lookup the inventory uses, then adds the plugin's credentials as percent-encoded userinfo.
// An empty profile id selects the first profile (or the default H.264 stream
// when the camera has no custom profiles configured).
func resolveAxisSourceFromCamera(
	ctx context.Context,
	client cameraHTTPGetter,
	cfg Config,
	profileID string,
) (string, *axisSourceFailure) {
	profiles, _, failure := fetchAxisStreamProfiles(ctx, client)
	if failure != nil {
		return "", failure
	}

	profileID = strings.TrimSpace(profileID)
	if len(profiles) == 0 {
		if profileID == "" || strings.EqualFold(profileID, axisDefaultProfileID) {
			return buildResolvedAxisRTSPURL(cfg, defaultAxisStreamProfile())
		}
		return "", &axisSourceFailure{sdk.CameraSourceFailureNotFound, "the camera has no such stream profile"}
	}

	for _, profile := range profiles {
		if profileID != "" && axisStreamProfileID(profile) != profileID {
			continue
		}
		return buildResolvedAxisRTSPURL(cfg, profile)
	}
	return "", &axisSourceFailure{sdk.CameraSourceFailureNotFound, "the camera has no such stream profile"}
}

func buildResolvedAxisRTSPURL(cfg Config, profile axisref.StreamProfile) (string, *axisSourceFailure) {
	sourceURL, ok := withAxisStreamCredentials(buildRTSPURL(axisRTSPHost(cfg), profile.Parameters), cfg.Username, cfg.Password)
	if !ok {
		return "", &axisSourceFailure{sdk.CameraSourceFailureNotFound, "the camera stream profile does not form a valid RTSP address"}
	}
	return sourceURL, nil
}

// withAxisStreamCredentials puts the plugin's credentials in the URL userinfo,
// percent-encoded, for the agent's RTSP reader. Without credentials the URL is
// returned unchanged.
func withAxisStreamCredentials(rawURL, username, password string) (string, bool) {
	if strings.TrimSpace(username) == "" && strings.TrimSpace(password) == "" {
		return rawURL, true
	}
	if _, err := url.Parse(rawURL); err != nil {
		return "", false
	}
	return sdk.WithURLUserInfo(rawURL, username, password), true
}

func classifyAxisTransportError(err error) *axisSourceFailure {
	var hostErr sdk.HostError
	if errors.As(err, &hostErr) {
		switch hostErr.Code {
		case timeoutHostErrorCode:
			return &axisSourceFailure{sdk.CameraSourceFailureConnectTimeout, "the camera did not answer in time"}
		case deniedHostErrorCode:
			return &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the agent did not permit the request to the camera"}
		}
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return &axisSourceFailure{sdk.CameraSourceFailureConnectTimeout, "the camera did not answer in time"}
	}
	return &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the camera could not be reached"}
}
