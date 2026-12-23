package main

import (
	"fmt"
	"strings"
	"testing"

	"github.com/carverauto/serviceradar-sdk-go/v2/sdk"
)

func mockONVIFHTTP(t *testing.T, wantUser string) httpDoFunc {
	t.Helper()
	return func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		body := string(req.Body)
		if wantUser != "" && !strings.Contains(body, "<wsse:Username>"+wantUser+"</wsse:Username>") {
			return &sdk.HTTPResponse{Status: 401, Body: []byte("unauthorized")}, nil
		}

		switch {
		case strings.Contains(body, "GetDeviceInformation"):
			return &sdk.HTTPResponse{
				Status: 200,
				Body: []byte(`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
					<env:Body><tds:GetDeviceInformationResponse>
						<tds:Manufacturer>ServiceRadar</tds:Manufacturer>
						<tds:Model>Demo-ONVIF-POS-1080</tds:Model>
						<tds:FirmwareVersion>1.0.0-demo</tds:FirmwareVersion>
						<tds:SerialNumber>SR-ONVIF-CHECKOUT-01</tds:SerialNumber>
						<tds:HardwareId>sr-onvif-v1</tds:HardwareId>
					</tds:GetDeviceInformationResponse></env:Body></env:Envelope>`),
			}, nil
		case strings.Contains(body, "GetCapabilities"):
			return &sdk.HTTPResponse{
				Status: 200,
				Body: []byte(`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
					<env:Body><tds:GetCapabilitiesResponse><tds:Capabilities>
						<tt:Media><tt:XAddr>http://127.0.0.1:8080/onvif/media_service</tt:XAddr></tt:Media>
					</tds:Capabilities></tds:GetCapabilitiesResponse></env:Body></env:Envelope>`),
			}, nil
		case strings.Contains(body, "GetNetworkInterfaces"):
			return &sdk.HTTPResponse{
				Status: 200,
				Body: []byte(`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
					<env:Body><tds:GetNetworkInterfacesResponse><tds:NetworkInterfaces token="eth0">
						<tt:Info><tt:HwAddress>02:53:52:00:01:01</tt:HwAddress></tt:Info>
					</tds:NetworkInterfaces></tds:GetNetworkInterfacesResponse></env:Body></env:Envelope>`),
			}, nil
		case strings.Contains(body, "GetProfiles"):
			return &sdk.HTTPResponse{
				Status: 200,
				Body: []byte(`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:trt="http://www.onvif.org/ver10/media/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
					<env:Body><trt:GetProfilesResponse>
						<trt:Profiles token="profile_main">
							<tt:Name>Checkout Main</tt:Name>
							<tt:VideoEncoderConfiguration token="vec_main">
								<tt:Encoding>H264</tt:Encoding>
								<tt:Resolution><tt:Width>1280</tt:Width><tt:Height>720</tt:Height></tt:Resolution>
								<tt:RateControl><tt:FrameRateLimit>30</tt:FrameRateLimit><tt:BitrateLimit>2048</tt:BitrateLimit></tt:RateControl>
							</tt:VideoEncoderConfiguration>
						</trt:Profiles>
						<trt:Profiles token="profile_sub">
							<tt:Name>Checkout Sub</tt:Name>
							<tt:VideoEncoderConfiguration token="vec_sub">
								<tt:Encoding>H264</tt:Encoding>
								<tt:Resolution><tt:Width>640</tt:Width><tt:Height>360</tt:Height></tt:Resolution>
								<tt:RateControl><tt:FrameRateLimit>15</tt:FrameRateLimit><tt:BitrateLimit>512</tt:BitrateLimit></tt:RateControl>
							</tt:VideoEncoderConfiguration>
						</trt:Profiles>
					</trt:GetProfilesResponse></env:Body></env:Envelope>`),
			}, nil
		case strings.Contains(body, "GetStreamUri"):
			path := "checkout-main"
			if strings.Contains(body, "profile_sub") {
				path = "checkout-sub"
			}
			return &sdk.HTTPResponse{
				Status: 200,
				Body: []byte(fmt.Sprintf(`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:trt="http://www.onvif.org/ver10/media/wsdl" xmlns:tt="http://www.onvif.org/ver10/schema">
					<env:Body><trt:GetStreamUriResponse><trt:MediaUri><tt:Uri>rtsp://10.0.0.25:8554/%s</tt:Uri></trt:MediaUri></trt:GetStreamUriResponse></env:Body></env:Envelope>`, path)),
			}, nil
		default:
			return &sdk.HTTPResponse{Status: 400, Body: []byte("unknown action")}, nil
		}
	}
}

func TestONVIFInventoryAndOmitAddresses(t *testing.T) {
	cfg, err := decodeConfig([]byte(`{
		"host": "10.0.0.25",
		"scheme": "http",
		"http_port": 8080,
		"username": "admin",
		"password": "example-credential"
	}`))
	if err != nil {
		t.Fatalf("decodeConfig: %v", err)
	}

	details, total, available, err := collectInventory(cfg, true, mockONVIFHTTP(t, "admin"))
	if err != nil {
		t.Fatalf("collectInventory: %v", err)
	}
	if total != 1 || available != 1 || !details.InventoryComplete {
		t.Fatalf("unexpected inventory summary: total=%d available=%d complete=%v", total, available, details.InventoryComplete)
	}

	cam := details.CameraDescriptors[0]
	if cam.CameraID != "SR-ONVIF-CHECKOUT-01" || cam.Vendor != "serviceradar" || cam.AvailabilityStatus != "available" {
		t.Fatalf("unexpected camera descriptor: %+v", cam)
	}
	if cam.SourceURL != "" || cam.SourceOrigin != "rtsp://10.0.0.25:8554" {
		t.Fatalf("unexpected source fields with omit=true: url=%q origin=%q", cam.SourceURL, cam.SourceOrigin)
	}
	if cam.Identity["mac"] != "02:53:52:00:01:01" || cam.Identity["serial"] != "SR-ONVIF-CHECKOUT-01" {
		t.Fatalf("unexpected identity: %+v", cam.Identity)
	}
	if len(cam.StreamProfiles) != 2 {
		t.Fatalf("expected 2 profiles, got %d", len(cam.StreamProfiles))
	}
	if cam.StreamProfiles[0].VendorProfileID != "profile_main" || cam.StreamProfiles[0].SourceURLOverride != "" || cam.StreamProfiles[0].Metadata["width"] != 1280 {
		t.Fatalf("unexpected main profile: %+v", cam.StreamProfiles[0])
	}
}

// An outage must not change which camera is reported: the serial number and vendor
// come from GetDeviceInformation, and a descriptor built without them is taken for
// another camera.
func TestONVIFInventoryNeverReportsACameraUnderAnotherIdentity(t *testing.T) {
	healthy := mockONVIFHTTP(t, "admin")
	for _, tc := range []struct {
		name, failing string
		status        int
		body          string
		wantCameras   int
	}{
		{"camera unreachable", "GetDeviceInformation", 503, "unavailable", 0},
		{"identity call answers a SOAP fault", "GetDeviceInformation", 200, `<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope">
			<env:Body><env:Fault><env:Code><env:Value>env:Receiver</env:Value></env:Code>
			<env:Reason><env:Text xml:lang="en">Service busy</env:Text></env:Reason></env:Fault></env:Body></env:Envelope>`, 0},
		{"identity call answers an HTML page", "GetDeviceInformation", 200, `<html><body><h1>Device is starting</h1></body></html>`, 0},
		{"identity call answers a truncated reply", "GetDeviceInformation", 200, `<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
			<env:Body><tds:GetDeviceInformationResponse>
				<tds:Manufacturer>ServiceRadar</tds:Manufacturer>
				<tds:Model>Demo-ONVIF-POS-1080</tds:Model>`, 0},
		{"media service down", "GetProfiles", 503, "unavailable", 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg, err := decodeConfig([]byte(`{
				"host": "camera01.example.com",
				"username": "admin",
				"password": "example-credential"
			}`))
			if err != nil {
				t.Fatalf("decodeConfig: %v", err)
			}

			details, total, available, err := collectInventory(cfg, true, func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
				if strings.Contains(string(req.Body), tc.failing) {
					return &sdk.HTTPResponse{Status: tc.status, Body: []byte(tc.body)}, nil
				}
				return healthy(req)
			})
			if err != nil {
				t.Fatalf("collectInventory: %v", err)
			}
			if total != 1 || available != 0 || details.InventoryComplete {
				t.Fatalf("total=%d available=%d complete=%v, want 1, 0, false", total, available, details.InventoryComplete)
			}
			if len(details.CameraDescriptors) != tc.wantCameras {
				t.Fatalf("reported %d cameras, want %d: %+v", len(details.CameraDescriptors), tc.wantCameras, details.CameraDescriptors)
			}
			for _, cam := range details.CameraDescriptors {
				if cam.CameraID != "SR-ONVIF-CHECKOUT-01" || cam.Vendor != "serviceradar" || cam.AvailabilityStatus != "unavailable" {
					t.Fatalf("reported under another identity: %+v", cam)
				}
			}
			if tc.wantCameras == 0 && !strings.Contains(details.CollectionError, "camera01.example.com") {
				t.Fatalf("collection error %q does not name the unread camera", details.CollectionError)
			}
		})
	}
}

func TestONVIFInventoryReadsIdentityDeclaredAsLatin1(t *testing.T) {
	healthy := mockONVIFHTTP(t, "admin")
	cfg, err := decodeConfig([]byte(`{
		"host": "camera02.example.com",
		"username": "admin",
		"password": "example-credential"
	}`))
	if err != nil {
		t.Fatalf("decodeConfig: %v", err)
	}

	details, total, available, err := collectInventory(cfg, true, func(req sdk.HTTPRequest) (*sdk.HTTPResponse, error) {
		if strings.Contains(string(req.Body), "GetDeviceInformation") {
			return &sdk.HTTPResponse{Status: 200, Body: []byte("<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?>\n" +
				`<env:Envelope xmlns:env="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
					<env:Body><tds:GetDeviceInformationResponse>
						<tds:Manufacturer>Exampl` + "\xe9" + `</tds:Manufacturer>
						<tds:Model>EX-100</tds:Model>
						<tds:SerialNumber>EX-LATIN1-0001</tds:SerialNumber>
					</tds:GetDeviceInformationResponse></env:Body></env:Envelope>`)}, nil
		}
		return healthy(req)
	})
	if err != nil {
		t.Fatalf("collectInventory: %v", err)
	}
	if total != 1 || available != 1 || len(details.CameraDescriptors) != 1 {
		t.Fatalf("total=%d available=%d cameras=%d, want 1, 1, 1", total, available, len(details.CameraDescriptors))
	}
	if cam := details.CameraDescriptors[0]; cam.CameraID != "EX-LATIN1-0001" || cam.Vendor != "exampl\u00e9" {
		t.Fatalf("reported %+v, want camera EX-LATIN1-0001 from vendor exampl\u00e9", cam)
	}
}

func TestONVIFResolveCameraSource(t *testing.T) {
	const (
		testUser = "admin"
		testPass = "example-credential"
	)
	cfg, err := decodeConfig([]byte(fmt.Sprintf(`{
		"host": "10.0.0.25",
		"scheme": "http",
		"http_port": 8080,
		"username": %q,
		"password": %q
	}`, testUser, testPass)))
	if err != nil {
		t.Fatalf("decodeConfig: %v", err)
	}

	resolved, failClass, err := resolveONVIFCameraSource(cfg, sdk.CameraSourceResolutionRequest{
		Schema:          sdk.CameraSourceResolutionRequestSchemaV1,
		VendorCameraID:  "SR-ONVIF-CHECKOUT-01",
		VendorProfileID: "profile_sub",
	}, mockONVIFHTTP(t, testUser))
	if err != nil || failClass != "" {
		t.Fatalf("resolveONVIFCameraSource failed: err=%v class=%q", err, failClass)
	}
	want := fmt.Sprintf("rtsp://%s:%s@10.0.0.25:8554/checkout-sub", testUser, testPass)
	if resolved != want {
		t.Fatalf("resolved = %q, want %q", resolved, want)
	}

	_, failClass, err = resolveONVIFCameraSource(cfg, sdk.CameraSourceResolutionRequest{
		Schema:          sdk.CameraSourceResolutionRequestSchemaV1,
		VendorCameraID:  "SR-ONVIF-CHECKOUT-01",
		VendorProfileID: "missing_profile",
	}, mockONVIFHTTP(t, "admin"))
	if err == nil || failClass != sdk.CameraSourceFailureNotFound {
		t.Fatalf("expected source_not_found, got err=%v class=%q", err, failClass)
	}
}
