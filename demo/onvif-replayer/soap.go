package onvifreplayer

import (
	"bytes"
	"encoding/json"
	"encoding/xml"
	"fmt"
	"image"
	"image/color"
	"image/jpeg"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const maxSOAPBodyBytes = 256 * 1024

// Handler serves ONVIF Profile S/T SOAP operations, JPEG snapshots, /healthz, and /playback/state.
type Handler struct {
	cfg     Config
	tracker *PlaybackTracker
}

// NewHandler creates an HTTP handler for the ONVIF replayer facade.
func NewHandler(cfg Config) http.Handler {
	return NewHandlerWithTracker(cfg, NewPlaybackTracker(cfg.Profiles))
}

// NewHandlerWithTracker creates an HTTP handler backed by a live PlaybackTracker.
func NewHandlerWithTracker(cfg Config, tracker *PlaybackTracker) http.Handler {
	h := &Handler{cfg: cfg, tracker: tracker}
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", h.handleHealthz)
	mux.HandleFunc("/playback/state", h.handlePlaybackState)
	mux.HandleFunc("/onvif/device_service", h.handleSOAP)
	mux.HandleFunc("/onvif/media_service", h.handleSOAP)
	mux.HandleFunc("/onvif/media2_service", h.handleSOAP)
	mux.HandleFunc("/snapshot/", h.handleSnapshot)
	return mux
}

func (h *Handler) handleHealthz(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{
		"status":   "ok",
		"service":  "onvif-replayer",
		"profiles": len(h.cfg.Profiles),
	})
}

func (h *Handler) handlePlaybackState(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(h.tracker.Snapshot(time.Now()))
}

func (h *Handler) handleSnapshot(w http.ResponseWriter, r *http.Request) {
	if !authorizeRequest(r, nil, h.cfg.Username, h.cfg.Password) {
		w.Header().Set("WWW-Authenticate", `Basic realm="ONVIF"`)
		http.Error(w, "unauthorized", http.StatusUnauthorized)
		return
	}

	token := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/snapshot/"), ".jpg")
	prof, ok := h.findProfile(token)
	if !ok {
		http.NotFound(w, r)
		return
	}

	width := prof.Width
	height := prof.Height
	if width > 640 {
		width = 640
		height = 360
	}
	img := image.NewRGBA(image.Rect(0, 0, width, height))
	sec := int(time.Now().Unix())
	for y := range height {
		for x := range width {
			rVal := uint8((x*255)/max(width, 1) ^ (sec & 0x1f))
			gVal := uint8((y * 255) / max(height, 1))
			bVal := uint8(((x + y + sec*16) / 4) & 0xff)
			img.SetRGBA(x, y, color.RGBA{R: rVal, G: gVal, B: bVal, A: 255})
		}
	}

	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, img, &jpeg.Options{Quality: 80}); err != nil {
		http.Error(w, "encode snapshot failed", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "image/jpeg")
	w.Header().Set("Content-Length", strconv.Itoa(buf.Len()))
	_, _ = w.Write(buf.Bytes())
}

func (h *Handler) handleSOAP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	body, err := io.ReadAll(io.LimitReader(r.Body, maxSOAPBodyBytes+1))
	if err != nil {
		h.writeFault(w, http.StatusBadRequest, "env:Sender", "ter:InvalidArgVal", "failed to read request body")
		return
	}
	if len(body) > maxSOAPBodyBytes {
		h.writeFault(w, http.StatusRequestEntityTooLarge, "env:Sender", "ter:InvalidArgVal", "request body too large")
		return
	}

	action, profileToken, err := parseSOAPAction(body)
	if err != nil || action == "" {
		h.writeFault(w, http.StatusBadRequest, "env:Sender", "ter:ActionNotSupported", "missing SOAP Body action")
		return
	}

	// ONVIF Core Specification allows GetSystemDateAndTime without authentication
	// so clients can synchronize clocks before building WS-UsernameToken digests.
	if action != "GetSystemDateAndTime" && !authorizeRequest(r, body, h.cfg.Username, h.cfg.Password) {
		w.Header().Set("WWW-Authenticate", `Basic realm="ONVIF"`)
		h.writeFault(w, http.StatusUnauthorized, "env:Sender", "ter:NotAuthorized", "authentication required")
		return
	}

	switch action {
	case "GetSystemDateAndTime":
		h.writeSOAP(w, h.renderSystemDateAndTime(time.Now().UTC()))
	case "GetDeviceInformation":
		h.writeSOAP(w, h.renderDeviceInformation())
	case "GetCapabilities":
		h.writeSOAP(w, h.renderCapabilities(r))
	case "GetServices":
		h.writeSOAP(w, h.renderServices(r))
	case "GetNetworkInterfaces":
		h.writeSOAP(w, h.renderNetworkInterfaces(r))
	case "GetProfiles":
		h.writeSOAP(w, h.renderProfiles())
	case "GetStreamUri":
		prof, ok := h.findProfile(profileToken)
		if !ok {
			h.writeFault(w, http.StatusBadRequest, "env:Sender", "ter:InvalidArgVal", "unknown ProfileToken")
			return
		}
		h.writeSOAP(w, h.renderStreamURI(r, prof))
	case "GetSnapshotUri":
		prof, ok := h.findProfile(profileToken)
		if !ok {
			h.writeFault(w, http.StatusBadRequest, "env:Sender", "ter:InvalidArgVal", "unknown ProfileToken")
			return
		}
		h.writeSOAP(w, h.renderSnapshotURI(r, prof))
	default:
		h.writeFault(w, http.StatusBadRequest, "env:Sender", "ter:ActionNotSupported", "unsupported ONVIF action: "+action)
	}
}

func parseSOAPAction(body []byte) (string, string, error) {
	dec := xml.NewDecoder(bytes.NewReader(body))
	inBody := false
	action := ""
	profileToken := ""

	for {
		tok, err := dec.Token()
		if err == io.EOF {
			break
		}
		if err != nil {
			return "", "", err
		}
		switch elem := tok.(type) {
		case xml.StartElement:
			local := elem.Name.Local
			if local == "Body" {
				inBody = true
				continue
			}
			if !inBody {
				continue
			}
			if action == "" {
				action = local
				continue
			}
			if local == "ProfileToken" && profileToken == "" {
				var val string
				if err := dec.DecodeElement(&val, &elem); err == nil {
					profileToken = strings.TrimSpace(val)
				}
			}
		case xml.EndElement:
			if elem.Name.Local == "Body" {
				inBody = false
			}
		}
	}
	return action, profileToken, nil
}

func (h *Handler) findProfile(token string) (ProfileSpec, bool) {
	trimmed := strings.TrimSpace(token)
	if trimmed == "" && len(h.cfg.Profiles) > 0 {
		return h.cfg.Profiles[0], true
	}
	for _, p := range h.cfg.Profiles {
		if p.Token == trimmed {
			return p, true
		}
	}
	return ProfileSpec{}, false
}

func (h *Handler) publicHostAndHTTPPort(r *http.Request) (string, string) {
	reqHost := strings.TrimSpace(r.Host)
	host, port, err := net.SplitHostPort(reqHost)
	if err != nil {
		host = reqHost
		port = ""
	}
	if h.cfg.PublicHost != "" {
		host = h.cfg.PublicHost
	}
	if host == "" {
		host = "127.0.0.1"
	}
	if h.cfg.PublicHTTPPort > 0 {
		port = strconv.Itoa(h.cfg.PublicHTTPPort)
	}
	return host, port
}

func (h *Handler) httpBaseURL(r *http.Request) string {
	scheme := "http"
	if r.TLS != nil {
		scheme = "https"
	}
	host, port := h.publicHostAndHTTPPort(r)
	if port != "" && !((scheme == "http" && port == "80") || (scheme == "https" && port == "443")) {
		return fmt.Sprintf("%s://%s", scheme, net.JoinHostPort(host, port))
	}
	return fmt.Sprintf("%s://%s", scheme, host)
}

func (h *Handler) rtspURL(r *http.Request, path string) string {
	host, _ := h.publicHostAndHTTPPort(r)
	port := h.cfg.PublicRTSPPort
	if port <= 0 {
		port = h.cfg.RTSPPort
	}
	if port == 554 {
		return fmt.Sprintf("rtsp://%s/%s", host, strings.TrimPrefix(path, "/"))
	}
	return fmt.Sprintf("rtsp://%s/%s", net.JoinHostPort(host, strconv.Itoa(port)), strings.TrimPrefix(path, "/"))
}

func (h *Handler) renderSystemDateAndTime(now time.Time) string {
	return fmt.Sprintf(`<tds:GetSystemDateAndTimeResponse>
  <tds:SystemDateAndTime>
    <tt:DateTimeType>NTP</tt:DateTimeType>
    <tt:DaylightSavings>false</tt:DaylightSavings>
    <tt:UTCDateTime>
      <tt:Time><tt:Hour>%d</tt:Hour><tt:Minute>%d</tt:Minute><tt:Second>%d</tt:Second></tt:Time>
      <tt:Date><tt:Year>%d</tt:Year><tt:Month>%d</tt:Month><tt:Day>%d</tt:Day></tt:Date>
    </tt:UTCDateTime>
  </tds:SystemDateAndTime>
</tds:GetSystemDateAndTimeResponse>`,
		now.Hour(), now.Minute(), now.Second(),
		now.Year(), int(now.Month()), now.Day(),
	)
}

func (h *Handler) renderDeviceInformation() string {
	return fmt.Sprintf(`<tds:GetDeviceInformationResponse>
  <tds:Manufacturer>%s</tds:Manufacturer>
  <tds:Model>%s</tds:Model>
  <tds:FirmwareVersion>%s</tds:FirmwareVersion>
  <tds:SerialNumber>%s</tds:SerialNumber>
  <tds:HardwareId>%s</tds:HardwareId>
</tds:GetDeviceInformationResponse>`,
		xmlEscape(h.cfg.Manufacturer),
		xmlEscape(h.cfg.Model),
		xmlEscape(h.cfg.FirmwareVersion),
		xmlEscape(h.cfg.SerialNumber),
		xmlEscape(h.cfg.HardwareID),
	)
}

func (h *Handler) renderCapabilities(r *http.Request) string {
	base := h.httpBaseURL(r)
	return fmt.Sprintf(`<tds:GetCapabilitiesResponse>
  <tds:Capabilities>
    <tt:Device>
      <tt:XAddr>%s/onvif/device_service</tt:XAddr>
    </tt:Device>
    <tt:Media>
      <tt:XAddr>%s/onvif/media_service</tt:XAddr>
      <tt:StreamingCapabilities>
        <tt:RTPMulticast>false</tt:RTPMulticast>
        <tt:RTP_TCP>true</tt:RTP_TCP>
        <tt:RTP_RTSP_TCP>true</tt:RTP_RTSP_TCP>
      </tt:StreamingCapabilities>
    </tt:Media>
  </tds:Capabilities>
</tds:GetCapabilitiesResponse>`, xmlEscape(base), xmlEscape(base))
}

func (h *Handler) renderServices(r *http.Request) string {
	base := h.httpBaseURL(r)
	return fmt.Sprintf(`<tds:GetServicesResponse>
  <tds:Service>
    <tds:Namespace>http://www.onvif.org/ver10/device/wsdl</tds:Namespace>
    <tds:XAddr>%s/onvif/device_service</tds:XAddr>
    <tds:Version><tt:Major>2</tt:Major><tt:Minor>6</tt:Minor></tds:Version>
  </tds:Service>
  <tds:Service>
    <tds:Namespace>http://www.onvif.org/ver10/media/wsdl</tds:Namespace>
    <tds:XAddr>%s/onvif/media_service</tds:XAddr>
    <tds:Version><tt:Major>2</tt:Major><tt:Minor>6</tt:Minor></tds:Version>
  </tds:Service>
</tds:GetServicesResponse>`, xmlEscape(base), xmlEscape(base))
}

func (h *Handler) renderNetworkInterfaces(r *http.Request) string {
	host, _ := h.publicHostAndHTTPPort(r)
	ipAddr := host
	if net.ParseIP(host) == nil {
		ipAddr = "127.0.0.1"
	}
	return fmt.Sprintf(`<tds:GetNetworkInterfacesResponse>
  <tds:NetworkInterfaces token="eth0">
    <tt:Enabled>true</tt:Enabled>
    <tt:Info>
      <tt:Name>eth0</tt:Name>
      <tt:HwAddress>%s</tt:HwAddress>
    </tt:Info>
    <tt:IPv4>
      <tt:Enabled>true</tt:Enabled>
      <tt:Config>
        <tt:Manual><tt:Address>%s</tt:Address><tt:PrefixLength>24</tt:PrefixLength></tt:Manual>
      </tt:Config>
    </tt:IPv4>
  </tds:NetworkInterfaces>
</tds:GetNetworkInterfacesResponse>`, xmlEscape(h.cfg.MACAddress), xmlEscape(ipAddr))
}

func (h *Handler) renderProfiles() string {
	var b strings.Builder
	b.WriteString("<trt:GetProfilesResponse>\n")
	for _, p := range h.cfg.Profiles {
		fmt.Fprintf(&b, `  <trt:Profiles token="%s" fixed="true">
    <tt:Name>%s</tt:Name>
    <tt:VideoEncoderConfiguration token="vec_%s">
      <tt:Name>%s</tt:Name>
      <tt:Encoding>H264</tt:Encoding>
      <tt:Resolution><tt:Width>%d</tt:Width><tt:Height>%d</tt:Height></tt:Resolution>
      <tt:RateControl>
        <tt:FrameRateLimit>%d</tt:FrameRateLimit>
        <tt:EncodingInterval>1</tt:EncodingInterval>
        <tt:BitrateLimit>%d</tt:BitrateLimit>
      </tt:RateControl>
    </tt:VideoEncoderConfiguration>
  </trt:Profiles>
`, xmlEscape(p.Token), xmlEscape(p.Name), xmlEscape(p.Token), xmlEscape(p.Name), p.Width, p.Height, p.Framerate, p.Bitrate)
	}
	b.WriteString("</trt:GetProfilesResponse>")
	return b.String()
}

func (h *Handler) renderStreamURI(r *http.Request, p ProfileSpec) string {
	uri := h.rtspURL(r, p.Path)
	return fmt.Sprintf(`<trt:GetStreamUriResponse>
  <trt:MediaUri>
    <tt:Uri>%s</tt:Uri>
    <tt:InvalidAfterConnect>false</tt:InvalidAfterConnect>
    <tt:InvalidAfterReboot>false</tt:InvalidAfterReboot>
    <tt:Timeout>PT60S</tt:Timeout>
  </trt:MediaUri>
</trt:GetStreamUriResponse>`, xmlEscape(uri))
}

func (h *Handler) renderSnapshotURI(r *http.Request, p ProfileSpec) string {
	uri := fmt.Sprintf("%s/snapshot/%s.jpg", h.httpBaseURL(r), p.Token)
	return fmt.Sprintf(`<trt:GetSnapshotUriResponse>
  <trt:MediaUri>
    <tt:Uri>%s</tt:Uri>
    <tt:InvalidAfterConnect>false</tt:InvalidAfterConnect>
    <tt:InvalidAfterReboot>false</tt:InvalidAfterReboot>
    <tt:Timeout>PT60S</tt:Timeout>
  </trt:MediaUri>
</trt:GetSnapshotUriResponse>`, xmlEscape(uri))
}

func (h *Handler) writeSOAP(w http.ResponseWriter, body string) {
	w.Header().Set("Content-Type", "application/soap+xml; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = fmt.Fprintf(w, `<?xml version="1.0" encoding="UTF-8"?>
<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope"
              xmlns:tds="http://www.onvif.org/ver10/device/wsdl"
              xmlns:trt="http://www.onvif.org/ver10/media/wsdl"
              xmlns:tt="http://www.onvif.org/ver10/schema">
  <env:Body>
%s
  </env:Body>
</env:Envelope>
`, body)
}

func (h *Handler) writeFault(w http.ResponseWriter, status int, code, subcode, reason string) {
	w.Header().Set("Content-Type", "application/soap+xml; charset=utf-8")
	w.WriteHeader(status)
	_, _ = fmt.Fprintf(w, `<?xml version="1.0" encoding="UTF-8"?>
<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope"
              xmlns:ter="http://www.onvif.org/ver10/error">
  <env:Body>
    <env:Fault>
      <env:Code>
        <env:Value>%s</env:Value>
        <env:Subcode><env:Value>%s</env:Value></env:Subcode>
      </env:Code>
      <env:Reason><env:Text xml:lang="en">%s</env:Text></env:Reason>
    </env:Fault>
  </env:Body>
</env:Envelope>
`, xmlEscape(code), xmlEscape(subcode), xmlEscape(reason))
}

func xmlEscape(s string) string {
	var buf bytes.Buffer
	_ = xml.EscapeText(&buf, []byte(s))
	return buf.String()
}
