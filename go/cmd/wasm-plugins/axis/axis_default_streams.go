package main

import (
	"context"
	"net/http"
	"strconv"
	"strings"

	"github.com/carverauto/serviceradar/contrib/plugins/go/axis/internal/axisref"
)

// axisParamImageSizePath reads the picture size video channel 1 sends when a
// request names none, and the sizes the camera can send instead.
const axisParamImageSizePath = "/axis-cgi/param.cgi?action=list&group=Image.I0.Appearance.Resolution,Properties.Image.Resolution"

const (
	// axisTileStreamMaxWidth keeps the smaller stream sharp in a tile of a
	// four camera grid.
	axisTileStreamMaxWidth = 1280

	// axisTileProfilePrefix starts the id of the smaller stream. The size
	// follows, so the id alone is enough to rebuild the stream's address.
	axisTileProfilePrefix = "medium-"
)

// axisPictureSize is a picture's width and height in pixels.
type axisPictureSize struct {
	width, height int
}

func (s axisPictureSize) String() string {
	return strconv.Itoa(s.width) + "x" + strconv.Itoa(s.height)
}

func parseAxisPictureSize(raw string) (axisPictureSize, bool) {
	width, height, ok := strings.Cut(strings.TrimSpace(raw), "x")
	size := axisPictureSize{positiveInt(width), positiveInt(height)}
	return size, ok && size.width > 0 && size.height > 0
}

// axisDefaultStreams are the streams of a camera without stream profiles: the
// full size stream and, when sizes, the answer to axisParamImageSizePath, names
// a suitable size, a smaller one for tiles. The smaller stream is left out when
// the full size is unknown, because a choice between streams of unknown size
// could take the small one for the large one.
func axisDefaultStreams(sizes EndpointResult) []axisDefaultStream {
	full := axisDefaultStream{profile: defaultAxisStreamProfile()}
	if sizes.Error != "" || sizes.Status != http.StatusOK {
		return []axisDefaultStream{full}
	}
	params := parseAxisParams(sizes.Body)
	size, ok := parseAxisPictureSize(params["Image.I0.Appearance.Resolution"])
	if !ok {
		return []axisDefaultStream{full}
	}
	full.size = size

	tile, ok := axisTileSize(size, strings.Split(params["Properties.Image.Resolution"], ","))
	if !ok {
		return []axisDefaultStream{full}
	}
	return []axisDefaultStream{full, {profile: axisTileStreamProfile(tile), size: tile}}
}

type axisDefaultStream struct {
	profile axisref.StreamProfile
	size    axisPictureSize
}

// axisTileSize is the largest offered size that is smaller than full, has its
// shape and is no wider than axisTileStreamMaxWidth.
func axisTileSize(full axisPictureSize, offered []string) (axisPictureSize, bool) {
	var best axisPictureSize
	for _, raw := range offered {
		size, ok := parseAxisPictureSize(raw)
		if !ok || size.width >= full.width || size.width > axisTileStreamMaxWidth ||
			size.width*full.height != size.height*full.width {
			continue
		}
		if size.width > best.width {
			best = size
		}
	}
	return best, best.width > 0
}

func axisTileStreamProfile(size axisPictureSize) axisref.StreamProfile {
	profile := defaultAxisStreamProfile()
	profile.ID = axisTileProfilePrefix + size.String()
	profile.Name = profile.ID
	profile.Description = "Smaller AXIS H.264 RTSP stream"
	profile.Parameters["resolution"] = size.String()
	return profile
}

// axisDefaultStreamProfileByID is the profile a camera without stream profiles
// reported under id. An empty id means the full size stream.
func axisDefaultStreamProfileByID(id string) (axisref.StreamProfile, bool) {
	if id == "" || strings.EqualFold(id, axisDefaultProfileID) {
		return defaultAxisStreamProfile(), true
	}
	raw, ok := strings.CutPrefix(id, axisTileProfilePrefix)
	if !ok {
		return axisref.StreamProfile{}, false
	}
	size, ok := parseAxisPictureSize(raw)
	if !ok || size.String() != raw {
		return axisref.StreamProfile{}, false
	}
	return axisTileStreamProfile(size), true
}

func buildDefaultStreams(sizes EndpointResult, rtspHost, authMode, credentialReferenceID string) []StreamInfo {
	defaults := axisDefaultStreams(sizes)
	streams := make([]StreamInfo, 0, len(defaults))
	for _, stream := range defaults {
		info := newStreamInfo(stream.profile, rtspHost, authMode, credentialReferenceID, "default")
		info.size = stream.size
		streams = append(streams, info)
	}
	return streams
}

// readDefaultStreamSizes asks a single camera without stream profiles for its
// picture sizes. The answer is optional, so it is not reported as an endpoint.
func readDefaultStreamSizes(ctx context.Context, client cameraHTTPGetter) EndpointResult {
	return getEndpoint(ctx, client, axisParamImageSizePath)
}
