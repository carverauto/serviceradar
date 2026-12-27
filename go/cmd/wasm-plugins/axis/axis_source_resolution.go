package main

import (
	"context"
	"errors"
	"net"
	"net/url"
	"runtime"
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
	ctx, cfg, failure := selectAxisTarget(ctx, raw, request.VendorCameraID)
	if failure != nil {
		return "", failure
	}
	return resolveAxisSourceFromTarget(ctx, cfg, request.VendorProfileID)
}

func resolveAxisSourceFromTarget(ctx context.Context, cfg Config, profileID string) (string, *axisSourceFailure) {
	client, err := newAxisHTTPClient(cfg, 10*time.Second)
	if err != nil {
		return "", &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the plugin configuration has no usable camera address"}
	}
	return resolveAxisSourceFromCamera(ctx, client, cfg, profileID)
}

// selectAxisTarget returns the context and config to contact the camera a
// vendor camera id names. A fleet envelope, inline or paged, is always matched
// by identity, even with one target, because inventory may not yet have marked
// a removed camera missing; a standalone host is returned as it is. The match
// uses the assignment's identifiers, so it does not prove which camera now
// answers at the address; a caller that needs that proof checks the camera.
func selectAxisTarget(ctx context.Context, raw []byte, vendorCameraID string) (context.Context, Config, *axisSourceFailure) {
	return selectAxisTargetBy(ctx, raw, vendorCameraID, false)
}

// selectAxisTargetAt returns the context and config to contact the target at a
// remembered HTTP endpoint, matching addresses only.
func selectAxisTargetAt(ctx context.Context, raw []byte, endpoint string) (context.Context, Config, *axisSourceFailure) {
	return selectAxisTargetBy(ctx, raw, endpoint, true)
}

func selectAxisTargetBy(ctx context.Context, raw []byte, needle string, addressOnly bool) (context.Context, Config, *axisSourceFailure) {
	addressOnly = addressOnly || axisEndpointID(needle) != ""
	cfg, batch, err := decodeTargets(raw)
	if err != nil {
		return ctx, cfg, &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the plugin configuration is not readable"}
	}
	if len(batch.Targets) == 0 {
		if layout := inspectPluginInputsLayout(raw); layout.isEnvelope {
			return locatePagedAxisTarget(ctx, cfg, layout, needle, addressOnly)
		}
		return ctx, cfg, &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the plugin configuration has no usable camera address"}
	}
	if !batch.fleet {
		return ctx, cfg, nil
	}
	return locateAxisFleetTarget(ctx, cfg, batch, needle, addressOnly)
}

// locatePagedAxisTarget scans get_target_page pages without loading an entire
// fleet manifest into Wasm memory at once. An address is matched across every
// page and used only when exactly one target has it. Any other id is matched
// by the hardware identity the assignment carries, and otherwise by probing
// the MAC-less candidates; an address never stands in for hardware identity.
func locatePagedAxisTarget(
	ctx context.Context,
	baseCfg Config,
	layout parsedInputLayout,
	vendorCameraID string,
	addressOnly bool,
) (context.Context, Config, *axisSourceFailure) {
	notFound := &axisSourceFailure{sdk.CameraSourceFailureNotFound, "no camera in this assignment matches the requested camera id"}
	vendorCameraID = strings.TrimSpace(vendorCameraID)
	if vendorCameraID == "" {
		return ctx, baseCfg, notFound
	}

	pageSize, _ := effectiveFleetBatchSettings(baseCfg)
	pager := newHostTargetPager(layout, pageSize, baseCfg)
	var maclessCandidates []axisTarget
	var sawAnyTarget bool
	var addressMatch axisTarget
	addressMatches := 0

	for {
		page, ok, err := pager.Next()
		if err != nil {
			return ctx, baseCfg, &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the plugin target pages are not readable"}
		}
		if !ok {
			break
		}
		if len(page.Targets) == 0 {
			continue
		}
		sawAnyTarget = true
		batch := newAxisTargetBatch(page.Targets, baseCfg)
		if addressOnly {
			if target, matches := batch.lookupAddress(vendorCameraID); matches == 1 && addressMatches == 0 {
				addressMatch, addressMatches = target, 1
			} else if matches != 0 {
				addressMatches = 2
			}
		} else {
			if target, found := batch.lookupHardware(vendorCameraID); found {
				return resolveLocatedAxisTarget(ctx, baseCfg, target)
			}
			for _, target := range page.Targets {
				if target.MAC == "" {
					maclessCandidates = append(maclessCandidates, target)
				}
			}
		}
		runtime.GC()
	}

	if !sawAnyTarget {
		return ctx, baseCfg, &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the plugin configuration has no usable camera address"}
	}
	if addressOnly && addressMatches == 1 {
		return resolveLocatedAxisTarget(ctx, baseCfg, addressMatch)
	}
	if addressOnly || len(maclessCandidates) == 0 {
		return ctx, baseCfg, notFound
	}
	return locateAxisFleetTarget(ctx, baseCfg, newAxisTargetBatch(maclessCandidates, baseCfg), vendorCameraID, false)
}

func resolveLocatedAxisTarget(ctx context.Context, baseCfg Config, target axisTarget) (context.Context, Config, *axisSourceFailure) {
	targetCfg, err := resolveTargetConfig(baseCfg, target)
	if err != nil {
		return ctx, baseCfg, &axisSourceFailure{sdk.CameraSourceFailureAuthentication, "no credential binding is configured for this camera"}
	}
	return ctx, targetCfg, nil
}

// locateAxisFleetTarget finds the camera a vendor camera id names inside a
// fleet assignment, and returns the context and config to contact it with. An
// address is matched only when exactly one target has it. Any other id is
// matched by the hardware identity the assignment carries, and otherwise only
// targets it carries no MAC for are probed, within the fleet run budget.
func locateAxisFleetTarget(
	ctx context.Context,
	baseCfg Config,
	batch axisTargetBatch,
	vendorCameraID string,
	addressOnly bool,
) (context.Context, Config, *axisSourceFailure) {
	notFound := &axisSourceFailure{sdk.CameraSourceFailureNotFound, "no camera in this assignment matches the requested camera id"}
	vendorCameraID = strings.TrimSpace(vendorCameraID)
	if vendorCameraID == "" {
		return ctx, baseCfg, notFound
	}
	if addressOnly {
		if target, matches := batch.lookupAddress(vendorCameraID); matches == 1 {
			return resolveLocatedAxisTarget(ctx, baseCfg, target)
		}
		return ctx, baseCfg, notFound
	}
	if target, ok := batch.lookupHardware(vendorCameraID); ok {
		return resolveLocatedAxisTarget(ctx, baseCfg, target)
	}

	candidates := make([]axisTarget, 0, len(batch.Targets))
	for _, target := range batch.Targets {
		if target.MAC == "" {
			candidates = append(candidates, target)
		}
	}

	var anyContacted bool
	var firstFailure *axisSourceFailure
	normNeedle := hardwareNeedle(vendorCameraID)
	budget := newAxisFleetBudget()

	for i, target := range candidates {
		// As in fleet polling, release the previous probe's HTTP buffers.
		if i > 0 {
			runtime.GC()
		}
		targetCfg, resolveErr := resolveTargetConfig(baseCfg, target)
		if resolveErr != nil {
			if firstFailure == nil {
				firstFailure = &axisSourceFailure{sdk.CameraSourceFailureAuthentication, "no credential binding is configured for this camera"}
			}
			continue
		}
		probeCtx, probeCfg, ok := budget.cameraWindow(ctx, targetCfg, len(candidates)-i)
		if !ok {
			break
		}
		client, err := newAxisHTTPClient(probeCfg, 10*time.Second)
		if err != nil {
			continue
		}
		info, endpoints := collectBasicDeviceInfo(probeCtx, client)
		if len(info) == 0 {
			if firstFailure == nil {
				firstFailure = classifyProbeEndpointsFailure(endpoints)
			}
			continue
		}
		anyContacted = true
		if !deviceInfoMatchesVendorCameraID(info, vendorCameraID, normNeedle) {
			continue
		}
		resolveCtx, resolveCfg, ok := budget.cameraWindow(ctx, targetCfg, 1)
		if !ok {
			return ctx, baseCfg, &axisSourceFailure{sdk.CameraSourceFailureConnectTimeout, "the camera did not answer in time"}
		}
		return resolveCtx, resolveCfg, nil
	}

	if !anyContacted && firstFailure != nil {
		return ctx, baseCfg, firstFailure
	}
	return ctx, baseCfg, notFound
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
		if profile, ok := axisDefaultStreamProfileByID(profileID); ok {
			return buildResolvedAxisRTSPURL(cfg, profile)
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
	host := axisRTSPHost(cfg)
	// TinyGo's URL parser rejects bracketed IPv6 authorities. For a validated
	// IP literal, encode the userinfo before assembling the stream URL.
	if strings.HasPrefix(host, "[") && net.ParseIP(stripHostPort(host)) != nil {
		if strings.TrimSpace(cfg.Username) != "" || strings.TrimSpace(cfg.Password) != "" {
			host = url.UserPassword(cfg.Username, cfg.Password).String() + "@" + host
		}
		return buildRTSPURL(host, profile.Parameters), nil
	}
	sourceURL, ok := withAxisStreamCredentials(buildRTSPURL(host, profile.Parameters), cfg.Username, cfg.Password)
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
