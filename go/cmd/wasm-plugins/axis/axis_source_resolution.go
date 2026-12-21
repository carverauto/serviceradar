package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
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
	cfg, err := decodeConfig(raw)
	if err != nil {
		return "", &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the plugin configuration is not readable"}
	}
	cfg.Host = strings.TrimSpace(cfg.Host)
	client, err := newAxisHTTPClient(cfg, 10*time.Second)
	if err != nil {
		return "", &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the plugin configuration has no usable camera address"}
	}

	return resolveAxisSourceFromCamera(ctx, client, cfg, request.VendorProfileID)
}

// resolveAxisSourceFromCamera rebuilds the RTSP address the inventory reports
// for one stream profile. It reads the stream profile list via modern JSON-RPC
// POST (with Digest/Basic auth) and falls back to legacy key=value endpoints
// when needed, then adds the plugin's credentials as percent-encoded userinfo.
// An empty profile id selects the first profile (or the default H.264 stream
// when the camera has no custom profiles configured).
func resolveAxisSourceFromCamera(
	ctx context.Context,
	client cameraHTTPGetter,
	cfg Config,
	profileID string,
) (string, *axisSourceFailure) {
	profiles, failure := fetchProfilesForResolution(ctx, client)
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

func fetchProfilesForResolution(ctx context.Context, client cameraHTTPGetter) ([]axisref.StreamProfile, *axisSourceFailure) {
	if poster, ok := client.(cameraVAPIXClient); ok {
		resp, err := poster.PostJSONContext(ctx, axisStreamProfilePath, streamProfileListBody)
		if err != nil {
			return nil, classifyAxisTransportError(err)
		}
		if resp.Status == http.StatusUnauthorized || resp.Status == http.StatusForbidden {
			return nil, &axisSourceFailure{
				sdk.CameraSourceFailureAuthentication,
				fmt.Sprintf("the camera rejected the plugin credentials (HTTP %d)", resp.Status),
			}
		}
		if resp.Status == http.StatusOK {
			profiles, parsed, parseErr := parseStreamProfileJSON(string(resp.Body))
			if parseErr == nil && parsed {
				return profiles, nil
			}
		}
		if resp.Status != http.StatusNotFound && resp.Status != http.StatusMethodNotAllowed && resp.Status != http.StatusOK {
			return nil, &axisSourceFailure{
				sdk.CameraSourceFailureConnectFailed,
				fmt.Sprintf("the camera answered the stream profile request with HTTP %d", resp.Status),
			}
		}
	}

	resp, err := client.GetContext(ctx, axisStreamProfileListPath)
	if err != nil {
		return nil, classifyAxisTransportError(err)
	}
	if resp.Status == http.StatusUnauthorized || resp.Status == http.StatusForbidden {
		return nil, &axisSourceFailure{
			sdk.CameraSourceFailureAuthentication,
			fmt.Sprintf("the camera rejected the plugin credentials (HTTP %d)", resp.Status),
		}
	}
	if resp.Status == http.StatusOK {
		kv, parseErr := axisref.ParseKeyValueBody(string(resp.Body))
		if parseErr != nil {
			return nil, &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the camera returned an unreadable stream profile list"}
		}
		return axisref.ParseStreamProfiles(kv), nil
	}
	if resp.Status == http.StatusNotFound || resp.Status == http.StatusMethodNotAllowed {
		paramResp, paramErr := client.GetContext(ctx, axisParamStreamPath)
		if paramErr != nil {
			return nil, classifyAxisTransportError(paramErr)
		}
		if paramResp.Status == http.StatusUnauthorized || paramResp.Status == http.StatusForbidden {
			return nil, &axisSourceFailure{
				sdk.CameraSourceFailureAuthentication,
				fmt.Sprintf("the camera rejected the plugin credentials (HTTP %d)", paramResp.Status),
			}
		}
		if paramResp.Status == http.StatusOK {
			kv, parseErr := axisref.ParseKeyValueBody(string(paramResp.Body))
			if parseErr != nil {
				return nil, &axisSourceFailure{sdk.CameraSourceFailureConnectFailed, "the camera returned an unreadable stream profile list"}
			}
			return axisref.ParseStreamProfiles(kv), nil
		}
		return nil, &axisSourceFailure{
			sdk.CameraSourceFailureConnectFailed,
			fmt.Sprintf("the camera answered the stream profile request with HTTP %d", paramResp.Status),
		}
	}
	return nil, &axisSourceFailure{
		sdk.CameraSourceFailureConnectFailed,
		fmt.Sprintf("the camera answered the stream profile request with HTTP %d", resp.Status),
	}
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
