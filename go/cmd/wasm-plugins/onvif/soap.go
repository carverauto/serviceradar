package main

import (
	"bytes"
	"crypto/rand"
	"crypto/sha1" //nolint:gosec // OASIS WS-Security UsernameToken PasswordDigest requires SHA-1.
	"encoding/base64"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
	"time"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

type httpDoFunc func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error)

type onvifDeviceInfo struct {
	Manufacturer    string
	Model           string
	FirmwareVersion string
	SerialNumber    string
	HardwareID      string
}

type onvifProfile struct {
	Token     string
	Name      string
	Encoding  string
	Width     int
	Height    int
	Framerate int
	Bitrate   int
}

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

func buildSOAPEnvelope(username, password, body string) string {
	header := ""
	if username != "" {
		nonce := make([]byte, 16)
		_, _ = rand.Read(nonce)
		created := time.Now().UTC().Format(time.RFC3339)
		h := sha1.New() //nolint:gosec // ONVIF WS-UsernameToken PasswordDigest requires SHA-1.
		_, _ = h.Write(nonce)
		_, _ = h.Write([]byte(created))
		_, _ = h.Write([]byte(password))
		digest := base64.StdEncoding.EncodeToString(h.Sum(nil))
		nonceB64 := base64.StdEncoding.EncodeToString(nonce)

		header = fmt.Sprintf(`<env:Header>
  <wsse:Security xmlns:wsse="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-secext-1.0.xsd"
                 xmlns:wsu="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd">
    <wsse:UsernameToken>
      <wsse:Username>%s</wsse:Username>
      <wsse:Password Type="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-username-token-profile-1.0#PasswordDigest">%s</wsse:Password>
      <wsse:Nonce EncodingType="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-soap-message-security-1.0#Base64Binary">%s</wsse:Nonce>
      <wsu:Created>%s</wsu:Created>
    </wsse:UsernameToken>
  </wsse:Security>
</env:Header>`, xmlEscapeText(username), digest, nonceB64, created)
	}

	return fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope"
              xmlns:tds="http://www.onvif.org/ver10/device/wsdl"
              xmlns:trt="http://www.onvif.org/ver10/media/wsdl"
              xmlns:tt="http://www.onvif.org/ver10/schema">
%s
<env:Body>%s</env:Body>
</env:Envelope>`, header, body)
}

func soapRequest(do httpDoFunc, target onvifTarget, endpointURL, soapBody string, timeout time.Duration) ([]byte, int, error) {
	envelope := buildSOAPEnvelope(target.Username, target.Password, soapBody)
	headers := map[string]string{
		"Content-Type": "application/soap+xml; charset=utf-8",
	}
	if target.Username != "" {
		creds := base64.StdEncoding.EncodeToString([]byte(target.Username + ":" + target.Password))
		headers["Authorization"] = "Basic " + creds
	}

	resp, err := do(sdk.HTTPRequest{
		Method:             "POST",
		URL:                endpointURL,
		Headers:            headers,
		Body:               []byte(envelope),
		ResponseMode:       sdk.ResponseModeEnvelope,
		TimeoutMS:          int(timeout.Milliseconds()),
		InsecureSkipVerify: target.InsecureSkipVerify,
	})
	if err != nil {
		return nil, 0, err
	}
	if resp.Status == 401 || resp.Status == 403 {
		return resp.Body, resp.Status, errUnauthorized
	}
	if resp.Status < 200 || resp.Status >= 300 {
		return resp.Body, resp.Status, fmt.Errorf("onvif soap HTTP %d", resp.Status)
	}
	return resp.Body, resp.Status, nil
}

func parseDeviceInfoXML(data []byte) (onvifDeviceInfo, error) {
	dec := xml.NewDecoder(bytes.NewReader(data))
	dec.CharsetReader = latin1CharsetReader
	var info onvifDeviceInfo
	for {
		tok, err := dec.Token()
		if err != nil {
			return onvifDeviceInfo{}, fmt.Errorf("no complete GetDeviceInformationResponse: %w", err)
		}
		if end, ok := tok.(xml.EndElement); ok && end.Name.Local == "GetDeviceInformationResponse" {
			return info, nil
		}
		elem, ok := tok.(xml.StartElement)
		if !ok {
			continue
		}
		switch elem.Name.Local {
		case "Manufacturer":
			info.Manufacturer = decodeCharData(dec, elem)
		case "Model":
			info.Model = decodeCharData(dec, elem)
		case "FirmwareVersion":
			info.FirmwareVersion = decodeCharData(dec, elem)
		case "SerialNumber":
			info.SerialNumber = decodeCharData(dec, elem)
		case "HardwareId":
			info.HardwareID = decodeCharData(dec, elem)
		}
	}
}

func latin1CharsetReader(label string, input io.Reader) (io.Reader, error) {
	if !strings.EqualFold(label, "us-ascii") && !strings.EqualFold(label, "iso-8859-1") {
		return nil, fmt.Errorf("unsupported charset %q", label)
	}
	raw, err := io.ReadAll(input)
	if err != nil {
		return nil, err
	}
	runes := make([]rune, len(raw))
	for i, b := range raw {
		runes[i] = rune(b)
	}
	return strings.NewReader(string(runes)), nil
}

func parseMediaXAddrXML(data []byte) string {
	dec := xml.NewDecoder(bytes.NewReader(data))
	inMedia := false
	for {
		tok, err := dec.Token()
		if err != nil {
			break
		}
		switch elem := tok.(type) {
		case xml.StartElement:
			switch elem.Name.Local {
			case "Media":
				inMedia = true
			case "XAddr":
				if inMedia {
					return decodeCharData(dec, elem)
				}
			}
		case xml.EndElement:
			if elem.Name.Local == "Media" {
				inMedia = false
			}
		}
	}
	return ""
}

func parseNetworkMACXML(data []byte) string {
	dec := xml.NewDecoder(bytes.NewReader(data))
	for {
		tok, err := dec.Token()
		if err != nil {
			break
		}
		elem, ok := tok.(xml.StartElement)
		if !ok {
			continue
		}
		if elem.Name.Local == "HwAddress" {
			if mac := decodeCharData(dec, elem); mac != "" {
				return mac
			}
		}
	}
	return ""
}

func parseProfilesXML(data []byte) []onvifProfile {
	dec := xml.NewDecoder(bytes.NewReader(data))
	var profiles []onvifProfile
	var cur *onvifProfile
	inVideoEncoder := false

	for {
		tok, err := dec.Token()
		if err != nil {
			break
		}
		switch elem := tok.(type) {
		case xml.StartElement:
			local := elem.Name.Local
			if local == "Profiles" {
				p := onvifProfile{}
				for _, attr := range elem.Attr {
					if attr.Name.Local == "token" {
						p.Token = strings.TrimSpace(attr.Value)
					}
				}
				profiles = append(profiles, p)
				cur = &profiles[len(profiles)-1]
				inVideoEncoder = false
				continue
			}
			if cur == nil {
				continue
			}
			switch local {
			case "VideoEncoderConfiguration":
				inVideoEncoder = true
			case "Name":
				if !inVideoEncoder && cur.Name == "" {
					cur.Name = decodeCharData(dec, elem)
				}
			case "Encoding":
				if inVideoEncoder && cur.Encoding == "" {
					cur.Encoding = strings.ToLower(decodeCharData(dec, elem))
				}
			case "Width":
				if inVideoEncoder && cur.Width == 0 {
					if v, err := strconv.Atoi(decodeCharData(dec, elem)); err == nil {
						cur.Width = v
					}
				}
			case "Height":
				if inVideoEncoder && cur.Height == 0 {
					if v, err := strconv.Atoi(decodeCharData(dec, elem)); err == nil {
						cur.Height = v
					}
				}
			case "FrameRateLimit":
				if inVideoEncoder && cur.Framerate == 0 {
					if v, err := strconv.Atoi(decodeCharData(dec, elem)); err == nil {
						cur.Framerate = v
					}
				}
			case "BitrateLimit":
				if inVideoEncoder && cur.Bitrate == 0 {
					if v, err := strconv.Atoi(decodeCharData(dec, elem)); err == nil {
						cur.Bitrate = v
					}
				}
			}
		case xml.EndElement:
			if elem.Name.Local == "VideoEncoderConfiguration" {
				inVideoEncoder = false
			} else if elem.Name.Local == "Profiles" {
				cur = nil
				inVideoEncoder = false
			}
		}
	}
	return profiles
}

func parseMediaURIXML(data []byte) string {
	dec := xml.NewDecoder(bytes.NewReader(data))
	for {
		tok, err := dec.Token()
		if err != nil {
			break
		}
		elem, ok := tok.(xml.StartElement)
		if !ok {
			continue
		}
		if elem.Name.Local == "Uri" {
			if uri := decodeCharData(dec, elem); uri != "" {
				return uri
			}
		}
	}
	return ""
}

func decodeCharData(dec *xml.Decoder, _ xml.StartElement) string {
	var b strings.Builder
	depth := 1
	for depth > 0 {
		tok, err := dec.Token()
		if err == io.EOF || err != nil {
			break
		}
		switch t := tok.(type) {
		case xml.StartElement:
			depth++
		case xml.EndElement:
			depth--
		case xml.CharData:
			if depth == 1 {
				b.Write(t)
			}
		}
	}
	return strings.TrimSpace(b.String())
}

func getStreamURIForProfile(do httpDoFunc, target onvifTarget, mediaURL, profileToken string, timeout time.Duration) (string, error) {
	body := fmt.Sprintf(`<trt:GetStreamUri>
  <trt:StreamSetup>
    <tt:Stream>RTP-Unicast</tt:Stream>
    <tt:Transport><tt:Protocol>RTSP</tt:Protocol></tt:Transport>
  </trt:StreamSetup>
  <trt:ProfileToken>%s</trt:ProfileToken>
</trt:GetStreamUri>`, xmlEscapeText(profileToken))

	raw, _, err := soapRequest(do, target, mediaURL, body, timeout)
	if err != nil {
		return "", err
	}
	uri := parseMediaURIXML(raw)
	if uri == "" {
		return "", errSourceNotFound
	}
	return uri, nil
}

func queryTargetONVIF(do httpDoFunc, target onvifTarget, timeout time.Duration) (onvifDeviceInfo, string, string, []onvifProfile, error) {
	devURL := target.deviceServiceURL()

	devRaw, _, err := soapRequest(do, target, devURL, `<tds:GetDeviceInformation/>`, timeout)
	if err != nil {
		return onvifDeviceInfo{}, "", "", nil, fmt.Errorf("%w: GetDeviceInformation: %w", errDeviceInfoUnread, err)
	}
	devInfo, err := parseDeviceInfoXML(devRaw)
	if err != nil {
		return onvifDeviceInfo{}, "", "", nil, fmt.Errorf("%w: GetDeviceInformation: %w", errDeviceInfoUnread, err)
	}

	mediaURL := buildHTTPURL(target.Scheme, target.Host, target.HTTPPort, "/onvif/media_service")
	if capRaw, _, capErr := soapRequest(do, target, devURL, `<tds:GetCapabilities><tds:Category>Media</tds:Category></tds:GetCapabilities>`, timeout); capErr == nil {
		if xaddr := parseMediaXAddrXML(capRaw); xaddr != "" {
			mediaURL = normalizeMediaXAddr(target, xaddr)
		}
	}

	mac := target.MAC
	if mac == "" {
		if netRaw, _, netErr := soapRequest(do, target, devURL, `<tds:GetNetworkInterfaces/>`, timeout); netErr == nil {
			mac = parseNetworkMACXML(netRaw)
		}
	}

	profRaw, _, err := soapRequest(do, target, mediaURL, `<trt:GetProfiles/>`, timeout)
	if err != nil {
		return devInfo, mediaURL, mac, nil, fmt.Errorf("GetProfiles: %w", err)
	}
	profiles := parseProfilesXML(profRaw)
	return devInfo, mediaURL, mac, profiles, nil
}

func normalizeVendor(manufacturer string) string {
	v := strings.ToLower(strings.TrimSpace(manufacturer))
	if v == "" {
		return "onvif"
	}
	return v
}

func deriveONVIFCameraID(target onvifTarget, info onvifDeviceInfo, mac string) string {
	return firstNonEmpty(info.SerialNumber, target.Serial, mac, target.DeviceUID, target.Host)
}

func collectInventory(cfg Config, omitAddresses bool, do httpDoFunc) (InventoryDetails, int, int, error) {
	targets, err := cfg.resolveTargets()
	if err != nil {
		return InventoryDetails{}, 0, 0, err
	}

	timeout := cfg.parseTimeout()
	descriptors := make([]CameraDescriptor, 0, len(targets))
	availableCount := 0
	allHealthy := true
	var unread []string

	for _, target := range targets {
		devInfo, mediaURL, mac, profiles, err := queryTargetONVIF(do, target, timeout)
		if errors.Is(err, errDeviceInfoUnread) {
			// The serial number and manufacturer that identify the camera come from
			// this call. Without them the descriptor would name a different camera,
			// and one outage would add a duplicate, so report nothing: an incomplete
			// inventory leaves the known camera as it is.
			allHealthy = false
			unread = append(unread, target.Host+": "+err.Error())
			continue
		}
		camID := deriveONVIFCameraID(target, devInfo, mac)
		deviceUID := firstNonEmpty(target.DeviceUID, "onvif:"+camID)
		vendor := normalizeVendor(devInfo.Manufacturer)
		displayName := firstNonEmpty(target.DisplayName, devInfo.Model, target.Host)

		if err != nil {
			allHealthy = false
			descriptors = append(descriptors, CameraDescriptor{
				DeviceUID:          deviceUID,
				Vendor:             vendor,
				CameraID:           camID,
				IP:                 target.IP,
				DisplayName:        displayName,
				AvailabilityStatus: "unavailable",
				AvailabilityReason: err.Error(),
				SourceOrigin:       originFromURL(target.deviceServiceURL()),
				StreamProfiles:     []CameraStreamProfile{},
				Metadata: map[string]any{
					"plugin_id":            "onvif-camera",
					"camera_host":          target.Host,
					"insecure_skip_verify": target.InsecureSkipVerify,
				},
			})
			continue
		}

		streamProfiles := make([]CameraStreamProfile, 0, len(profiles))
		primaryURL := ""
		primaryOrigin := ""
		for i, p := range profiles {
			uri, uriErr := getStreamURIForProfile(do, target, mediaURL, p.Token, timeout)
			if uriErr != nil {
				continue
			}
			cleanURI := stripURLCredentials(uri)
			origin := originFromURL(cleanURI)
			if i == 0 || primaryURL == "" {
				primaryURL = cleanURI
				primaryOrigin = origin
			}

			codec := strings.ToLower(strings.TrimSpace(p.Encoding))
			if codec == "" {
				codec = "h264"
			}
			meta := map[string]any{
				"source":               "onvif-camera",
				"protocol":             "rtsp",
				"insecure_skip_verify": target.InsecureSkipVerify,
			}
			if p.Width > 0 {
				meta["width"] = p.Width
			}
			if p.Height > 0 {
				meta["height"] = p.Height
			}
			if p.Framerate > 0 {
				meta["fps"] = p.Framerate
			}
			if p.Bitrate > 0 {
				meta["bitrate"] = p.Bitrate
			}
			if target.Username != "" {
				meta["auth_mode"] = "wsse"
			} else {
				meta["auth_mode"] = "none"
			}

			sp := CameraStreamProfile{
				ProfileName:     firstNonEmpty(p.Name, p.Token),
				VendorProfileID: p.Token,
				SourceOrigin:    origin,
				RTSPTransport:   "tcp",
				CodecHint:       codec,
				RelayEligible:   codec == "h264",
				Metadata:        meta,
			}
			if !omitAddresses {
				sp.SourceURLOverride = cleanURI
			}
			streamProfiles = append(streamProfiles, sp)
		}

		status := "available"
		reason := ""
		if len(streamProfiles) > 0 {
			availableCount++
		} else {
			allHealthy = false
			status = "unavailable"
			reason = "no playable ONVIF media profiles returned"
		}

		identity := map[string]any{}
		if mac != "" {
			identity["mac"] = mac
		}
		if devInfo.SerialNumber != "" {
			identity["serial"] = devInfo.SerialNumber
		}
		meta := map[string]any{
			"plugin_id":            "onvif-camera",
			"camera_host":          target.Host,
			"insecure_skip_verify": target.InsecureSkipVerify,
		}
		if devInfo.Model != "" {
			meta["model"] = devInfo.Model
		}
		if devInfo.FirmwareVersion != "" {
			meta["firmware_version"] = devInfo.FirmwareVersion
		}
		if devInfo.HardwareID != "" {
			meta["hardware_id"] = devInfo.HardwareID
		}

		desc := CameraDescriptor{
			DeviceUID:          deviceUID,
			Vendor:             vendor,
			CameraID:           camID,
			IP:                 target.IP,
			DisplayName:        displayName,
			AvailabilityStatus: status,
			AvailabilityReason: reason,
			SourceOrigin:       firstNonEmpty(primaryOrigin, originFromURL(target.deviceServiceURL())),
			StreamProfiles:     streamProfiles,
			Metadata:           meta,
		}
		if len(identity) > 0 {
			desc.Identity = identity
		}
		if !omitAddresses && primaryURL != "" {
			desc.SourceURL = primaryURL
		}
		descriptors = append(descriptors, desc)
	}

	return InventoryDetails{
		CameraDescriptors: descriptors,
		InventoryComplete: allHealthy && len(descriptors) > 0,
		CollectionError:   strings.Join(unread, "; "),
	}, len(targets), availableCount, nil
}

func resolveONVIFCameraSource(cfg Config, req sdk.CameraSourceResolutionRequest, do httpDoFunc) (string, string, error) {
	targets, err := cfg.resolveTargets()
	if err != nil {
		return "", sdk.CameraSourceFailureNotFound, err
	}

	timeout := cfg.parseTimeout()
	wantCam := strings.TrimSpace(req.VendorCameraID)
	wantProfile := strings.TrimSpace(req.VendorProfileID)

	for _, target := range targets {
		devInfo, mediaURL, mac, profiles, queryErr := queryTargetONVIF(do, target, timeout)
		if queryErr != nil {
			if queryErr == errUnauthorized || strings.Contains(queryErr.Error(), errUnauthorized.Error()) {
				return "", sdk.CameraSourceFailureAuthentication, queryErr
			}
			continue
		}

		camID := deriveONVIFCameraID(target, devInfo, mac)
		if camID != wantCam && target.Host != wantCam {
			continue
		}
		if len(profiles) == 0 {
			return "", sdk.CameraSourceFailureNotFound, errSourceNotFound
		}

		chosen := profiles[0].Token
		if wantProfile != "" {
			found := false
			for _, p := range profiles {
				if p.Token == wantProfile || p.Name == wantProfile {
					chosen = p.Token
					found = true
					break
				}
			}
			if !found {
				return "", sdk.CameraSourceFailureNotFound, errSourceNotFound
			}
		}

		uri, uriErr := getStreamURIForProfile(do, target, mediaURL, chosen, timeout)
		if uriErr != nil {
			return "", sdk.CameraSourceFailureNotFound, uriErr
		}
		return injectURLCredentials(uri, target.Username, target.Password), "", nil
	}

	return "", sdk.CameraSourceFailureNotFound, errSourceNotFound
}

func xmlEscapeText(s string) string {
	var buf bytes.Buffer
	_ = xml.EscapeText(&buf, []byte(s))
	return buf.String()
}
