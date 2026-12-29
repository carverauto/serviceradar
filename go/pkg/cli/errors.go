/*
 * Copyright 2025 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package cli

import (
	"errors"
	"fmt"
)

var (
	errConfigReadFailed      = errors.New("failed to read config file")
	errConfigMarshalFailed   = errors.New("failed to serialize config")
	errConfigWriteFailed     = errors.New("failed to write config file")
	errInvalidAuthFormat     = errors.New("invalid auth configuration format")
	errCoreAPIError          = errors.New("core API error")
	errEmptyPassword         = fmt.Errorf("password cannot be empty")
	errInvalidCost           = fmt.Errorf("cost must be a number between %d and %d", minCost, maxCost)
	errHashFailed            = fmt.Errorf("failed to generate hash")
	errNotRegularFile        = errors.New("path exists but is not a regular file")
	errEmptyCredential       = errors.New("credential file is empty; restore it or remove it to generate a new one")
	errNullCoreConfig        = errors.New("core config must be a JSON object, not null")
	errOrphanedAdminHash     = errors.New("admin password hash exists without its password; restore admin-password or remove admin-password-hash")
	errRequiresFileAndHash   = errors.New("update-config requires -file and -admin-hash")
	errUpdatingConfig        = errors.New("failed to update config file")
	errRequiresGatewayFile   = errors.New("update-gateway requires -file")
	errUpdatingGatewayConfig = errors.New("failed to update gateway config file")
	errAgentNotFound         = errors.New("specified agent not found in gateway configuration")
	errUnsupportedAction     = errors.New("unsupported action (supported: add, remove)")
	errNoDefaultDetails      = errors.New("no default details for service type %s")
	errServiceTypeRequired   = errors.New("service type is required (use -type)")
	errCheckerNotFound       = errors.New("checker %s no found for agent %s")
	// ErrInvalidIPFormat indicates an invalid IP address format was provided.
	ErrInvalidIPFormat            = errors.New("invalid IP address format")
	ErrRootCAExists               = errors.New("root CA already exists")
	ErrInvalidIPAddress           = errors.New("invalid IP address")
	ErrSettingOwnership           = errors.New("failed to set ownership")
	ErrInvalidUIDGID              = errors.New("failed to get UID/GID for user")
	ErrChownFailed                = errors.New("failed to set file ownership")
	ErrCertNotFound               = errors.New("no existing certificate found")
	ErrDecodeCertPEM              = errors.New("failed to decode certificate PEM")
	ErrDecodeRootCAKeyPEM         = errors.New("failed to decode root CA key PEM")
	errCantExtractPassword        = errors.New("failed to extract password")
	errCoreURLRequired            = errors.New("core URL is required")
	errEdgePackageID              = errors.New("edge package id is required")
	errDownloadToken              = errors.New("edge package download token is required")
	errEnrollSource               = errors.New("enroll requires exactly one of --token or --collector-bundle")
	errEnrollBundleConfig         = errors.New("--collector-bundle requires --config-file naming the primary collector configuration")
	errEnrollCollectorToken       = errors.New("--config-file requires a collector enrollment token, not an agent token")
	errEdgeCommandRequired        = errors.New("edge command requires a resource (e.g. package)")
	errEdgePackageAction          = errors.New("edge package command requires an action (create, list, show, download, revoke, token)")
	errEdgePackageLabel           = errors.New("edge package label is required")
	errEdgeUnknownResource        = errors.New("unknown edge resource")
	errEdgeUnknownAction          = errors.New("unknown edge package action")
	errDurationNotPositive        = errors.New("duration must be positive")
	errInvalidOutputFormat        = errors.New("output must be text or json")
	errInvalidPackageFormat       = errors.New("format must be tar or json")
	errMetadataJSONInvalid        = errors.New("metadata-json must be valid JSON")
	errNATSTokenRequired          = errors.New("NATS bootstrap token is required")
	errAdminNatsCommandRequired   = errors.New("admin nats command requires an action (generate-bootstrap-token, status, accounts)")
	errAdminNatsUnknownAction     = errors.New("unknown admin nats action")
	errUnknownAdminResource       = errors.New("unknown admin resource")
	errAdminResourceRequired      = errors.New("admin command requires a resource (e.g., nats)")
	errBootstrapMissingResult     = errors.New("bootstrap operator locally: missing result")
	errPlatformNoOperatorSeed     = errors.New("platform account requested but operator seed not available")
	errSystemAccountSeedReq       = errors.New("system account seed is required")
	errNATSConfigNotFound         = errors.New("NATS config not found")
	errNATSVerifyFailed           = errors.New("NATS bootstrap verification failed")
	errAuthActionRequired         = errors.New("auth command requires an action (login, status, logout)")
	errAuthAmbiguousLogout        = errors.New("multiple credentials stored, pass --instance to disambiguate")
	errAuthUnknownAction          = errors.New("unknown auth action")
	errCredentialNotDir           = errors.New("credential path is not a directory")
	errCredentialDirUnsafe        = errors.New("credential directory is group- or world-writable")
	errAuthInstanceRequired       = errors.New("auth instance is required")
	errAuthPasswordRequired       = errors.New("auth bcrypt-gen requires --password")
	errAuthInstanceURL            = errors.New("auth instance must be an absolute http(s) URL")
	errAuthFlowFailed             = errors.New("device-code login failed")
	errAuthDenied                 = errors.New("device-code login denied")
	errAuthExpired                = errors.New("device-code login expired")
	errAuthDisabled               = errors.New("CLI authentication is disabled on this instance")
	errCollectorActionRequired    = errors.New("collector command requires an action (enroll, renew, render, create)")
	errCollectorUnknownAction     = errors.New("unknown collector action")
	errCollectorModeInvalid       = errors.New("invalid --mode")
	errCollectorTypeRequired      = errors.New("--collector-type is required")
	errCollectorTypeInvalid       = errors.New("invalid --collector-type")
	errCollectorInsecureURL       = errors.New("--core-url must use https:// for non-loopback hosts")
	errCollectorTokenRequired     = errors.New("enrollment token is required (set --token-file or --token)")
	errCollectorInstanceIDReq     = errors.New("--instance-id (or POD_UID) is required in kubernetes mode")
	errCollectorCertNameReq       = errors.New("--cert-name or --collector-type is required")
	errCollectorEmptyCert         = errors.New("core response contained an empty certificate_pem")
	errCollectorSignalInvalid     = errors.New("unsupported --reload-signal")
	errCollectorCoreURLHost       = errors.New("invalid --core-url: missing host")
	errCollectorCoreURLScheme     = errors.New("invalid --core-url scheme (expected https)")
	errCollectorCAParseFailed     = errors.New("no valid PEM certificates found in CA file")
	errCollectorCertPEMMissing    = errors.New("no PEM block found in certificate")
	errCollectorTokenFileEmpty    = errors.New("enrollment token file is empty")
	errCollectorInvalidPID        = errors.New("invalid PID")
	errCollectorAuthRequired      = errors.New("collector create requires --api-key or --bearer")
	errCollectorUnsupportedRender = errors.New("collector render currently supports --collector-type gnmi or gnmi-collector")
	errCollectorUnsupportedCreate = errors.New("collector create currently supports --collector-type gnmi or gnmi-collector")
	errGNMIInvalidTargetNATS      = errors.New("invalid --target-nats value")
	errGNMIEdgeSiteRequired       = errors.New("--edge-site is required when --target-nats local-leaf")
	errGNMIEdgeSiteRequiresLeaf   = errors.New("--edge-site cannot be used with --target-nats hub")
	errGNMIEdgeSiteNotFound       = errors.New("edge site not found")
	errGNMIReplicasInvalid        = errors.New("--replicas must be at least 1")
	errGNMIHAPairReplicasConflict = errors.New("--ha-pair conflicts with --replicas other than 2")
	errGNMIInvalidIdentifier      = errors.New("identifier contains characters disallowed in NATS subjects")
	errGNMIInvalidNATSURL         = errors.New("invalid --nats-url value")
	errGNMIInvalidOutputFormat    = errors.New("output must be text, json, or env")
	errGNMIBundleFileExists       = errors.New("gNMI collector bundle file already exists")
)

// ErrUnknownAdminResource returns a wrapped error for unknown admin resources.
func ErrUnknownAdminResource(resource string) error {
	return fmt.Errorf("%w: %s", errUnknownAdminResource, resource)
}
