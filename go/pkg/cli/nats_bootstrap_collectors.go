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
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/carverauto/serviceradar/go/pkg/nats/accounts"
)

var (
	errCollectorCredsOperatorSeedMissing = errors.New("operator seed is required to issue missing collector credentials for an existing platform account")
	errCollectorCredsAccountMissing      = errors.New("existing platform account JWT not found")
	// ErrPoolIDInvalidSubject indicates a pool ID cannot be embedded in a NATS subject.
	ErrPoolIDInvalidSubject = errors.New("pool id contains characters disallowed in NATS subjects")
	// ErrEdgeDomainInvalidSubject indicates an edge domain cannot be embedded in a NATS subject.
	ErrEdgeDomainInvalidSubject = errors.New("edge domain contains characters disallowed in NATS subjects")
)

// NatsCollectorCredsHandler handles flags for the nats-collector-creds subcommand.
type NatsCollectorCredsHandler struct{}

// Parse processes the command-line arguments for the nats-collector-creds subcommand.
func (NatsCollectorCredsHandler) Parse(args []string, cfg *CmdConfig) error {
	fs := flag.NewFlagSet("nats-collector-creds", flag.ExitOnError)
	credsDir := fs.String("creds-dir", defaultNATSCredsDir, "Directory holding operator.seed and the jwt/ account JWTs written by nats-bootstrap")
	account := fs.String("account", defaultPlatformAccount, "Name of the platform account to issue missing collector credentials under")

	if err := fs.Parse(args); err != nil {
		return fmt.Errorf("parsing nats-collector-creds flags: %w", err)
	}

	cfg.NATSOutputDir = strings.TrimSpace(*credsDir)
	cfg.NATSPlatformAccount = strings.TrimSpace(*account)

	return nil
}

// RunNatsCollectorCreds issues missing Core and collector credentials
// by registering an ephemeral signing key on the existing platform account
// JWT. The account public key, existing credentials, and JetStream data
// stay intact.
func RunNatsCollectorCreds(cfg *CmdConfig) error {
	credsDir := cfg.NATSOutputDir
	if credsDir == "" {
		credsDir = defaultNATSCredsDir
	}

	accountName := strings.TrimSpace(cfg.NATSPlatformAccount)
	if accountName == "" {
		accountName = defaultPlatformAccount
	}

	seed := strings.TrimSpace(os.Getenv(natsOperatorSeedEnv))
	if seed == "" {
		data, readErr := os.ReadFile(filepath.Join(credsDir, natsOperatorSeedFile))
		if readErr == nil {
			seed = strings.TrimSpace(string(data))
		}
	}

	return ensureCollectorCredentials(credsDir, accountName, seed, os.Stdout)
}

type collectorCredSpec struct {
	name  string
	issue func(account, accountPublicKey, signingKeySeed string) (*accounts.UserCredentials, error)
}

func collectorCredSpecs() []collectorCredSpec {
	return []collectorCredSpec{
		{"core", generateCoreCredsWithKey},
		{"flow-collector", generateFlowCollectorCredsWithKey},
		{"log-collector", generateLogCollectorCredsWithKey},
		{"trapd", generateTrapdCredsWithKey},
		{"bmp-collector", generateBMPCollectorCredsWithKey},
		{"gnmi-collector", generateGNMICollectorCredsWithKey},
	}
}

// Each collector gets a separate identity in the platform account. The
// platform user cannot publish collector-normalized syslog or SNMP traps.
func writeCollectorCredentials(account, seed string, paths *natsBootstrapPaths) error {
	targets := map[string]*string{
		"core":           &paths.coreCredsPath,
		"flow-collector": &paths.flowCollectorCredsPath,
		"log-collector":  &paths.logCollectorCredsPath,
		"trapd":          &paths.trapdCredsPath,
		"bmp-collector":  &paths.bmpCollectorCredsPath,
		"gnmi-collector": &paths.gnmiCollectorCredsPath,
	}

	for _, service := range collectorCredSpecs() {
		credentials, err := service.issue(account, "", seed)
		if err != nil {
			return fmt.Errorf("issue %s credentials: %w", service.name, err)
		}
		path := filepath.Join(paths.outputDir, service.name+".creds")
		if err := os.WriteFile(path, []byte(credentials.CredsFileContent), 0600); err != nil {
			return fmt.Errorf("write %s credentials: %w", service.name, err)
		}
		*targets[service.name] = path
	}
	return nil
}

func ensureCollectorCredentials(credsDir, accountName, operatorSeed string, out io.Writer) error {
	var missing []collectorCredSpec
	for _, spec := range collectorCredSpecs() {
		path := filepath.Join(credsDir, spec.name+".creds")
		if _, err := os.Stat(path); errors.Is(err, os.ErrNotExist) {
			missing = append(missing, spec)
		} else if err != nil {
			return fmt.Errorf("stat %s: %w", path, err)
		}
	}
	if len(missing) == 0 {
		return nil
	}

	if strings.TrimSpace(operatorSeed) == "" {
		return fmt.Errorf("%w (%s or %s)", errCollectorCredsOperatorSeedMissing, natsOperatorSeedEnv, filepath.Join(credsDir, natsOperatorSeedFile))
	}

	operator, err := accounts.NewOperator(&accounts.OperatorConfig{
		Name:         defaultNATSOperatorName,
		OperatorSeed: operatorSeed,
	})
	if err != nil {
		return fmt.Errorf("load operator: %w", err)
	}

	jwtPath, currentJWT, err := findAccountJWT(filepath.Join(credsDir, natsAccountJWTSubdir), accountName, operator.PublicKey(), out)
	if err != nil {
		return err
	}
	if jwtPath == "" {
		return fmt.Errorf("%w for %q under %s", errCollectorCredsAccountMissing, accountName, credsDir)
	}

	signingSeed, signingPub, err := accounts.GenerateAccountKey()
	if err != nil {
		return fmt.Errorf("generate collector signing key: %w", err)
	}

	signer := accounts.NewAccountSigner(operator)
	accountPub, updatedJWT, err := signer.AddAccountSigningKey(currentJWT, signingPub)
	if err != nil {
		return fmt.Errorf("register signing key on account %q: %w", accountName, err)
	}

	if err := writeFileAtomic(jwtPath, []byte(updatedJWT), natsAccountJWTFileMode); err != nil {
		return err
	}

	for _, spec := range missing {
		credentials, err := spec.issue(accountName, accountPub, signingSeed)
		if err != nil {
			return fmt.Errorf("issue %s credentials: %w", spec.name, err)
		}
		path := filepath.Join(credsDir, spec.name+".creds")
		if err := writeFileAtomic(path, []byte(credentials.CredsFileContent), 0600); err != nil {
			return fmt.Errorf("write %s credentials: %w", spec.name, err)
		}
		_, _ = fmt.Fprintf(out, "issued %s credentials under existing account %q (%s)\n", spec.name, accountName, accountPub)
	}

	return nil
}

// Bucket readers need a direct lookup, an ordered consumer and flow control.
func readCollectorBucket(stream string) []string {
	return []string{
		"$JS.API.STREAM.INFO." + stream,
		"$JS.API.DIRECT.GET." + stream + ".>",
		"$JS.API.CONSUMER.CREATE." + stream,
		"$JS.API.CONSUMER.CREATE." + stream + ".>",
		"$JS.API.CONSUMER.DELETE." + stream + ".>",
		"$JS.FC." + stream + ".>",
	}
}

func generateFlowCollectorCredsWithKey(account, accountPublicKey, signingKeySeed string) (*accounts.UserCredentials, error) {
	permissions := &accounts.UserPermissions{
		PublishAllow: append([]string{
			"flow.host-slice.>",
			"flow.raw.>",
			"flows.raw.>",
		}, flowCollectorStreamPermissions()...),
		PublishDeny:    []string{"$SYS.>", "flow.attributed.>"},
		SubscribeAllow: []string{"_INBOX.>", "config.flow-collector.>"},
		SubscribeDeny:  []string{"$SYS.>", "flow.host-slice.>", "flow.attributed.>"},
		AllowResponses: true,
		MaxResponses:   16,
	}

	return accounts.GenerateUserCredentialsWithSigningKey(
		account,
		accountPublicKey,
		signingKeySeed,
		"flow-collector",
		accounts.CredentialTypeService,
		permissions,
		0,
	)
}

func generateLogCollectorCredsWithKey(account, accountPublicKey, signingKeySeed string) (*accounts.UserCredentials, error) {
	permissions := &accounts.UserPermissions{
		PublishAllow: append([]string{
			"logs.normalized.syslog", "logs.otel", "otel.>",
			"rum.beacons.>", "metrics.rum.>", "config.rum.policy.snapshot",
			"$JS.API.STREAM.INFO.events", "$JS.API.STREAM.CREATE.events", "$JS.API.STREAM.UPDATE.events",
		}, readCollectorBucket("KV_serviceradar-zen-rules")...),
		SubscribeAllow: []string{"_INBOX.>", "config.rum.policy.updates"},
	}
	return accounts.GenerateUserCredentialsWithSigningKey(account, accountPublicKey, signingKeySeed, "log-collector", accounts.CredentialTypeService, permissions, 0)
}

func generateTrapdCredsWithKey(account, accountPublicKey, signingKeySeed string) (*accounts.UserCredentials, error) {
	// Core creates SNMP_TRAPS. The receiver only publishes its own batches
	// and metrics and reads MIBs from the two operator-managed buckets.
	allow := slices.Concat(
		[]string{"traps.snmp.v1.default.*", "metrics.trapd.*", "$JS.API.STREAM.MSG.GET.OBJ_serviceradar-snmp-mibs-operator"},
		readCollectorBucket("KV_serviceradar-snmp-mibs"),
		readCollectorBucket("OBJ_serviceradar-snmp-mibs-operator"),
	)
	permissions := &accounts.UserPermissions{PublishAllow: allow, SubscribeAllow: []string{"_INBOX.>"}}
	return accounts.GenerateUserCredentialsWithSigningKey(account, accountPublicKey, signingKeySeed, "trapd", accounts.CredentialTypeService, permissions, 0)
}

func generateBMPCollectorCredsWithKey(account, accountPublicKey, signingKeySeed string) (*accounts.UserCredentials, error) {
	permissions := &accounts.UserPermissions{
		PublishAllow: []string{
			"arancini.updates.>", "arancini.peers.>", "arancini.routers.>",
			"$JS.API.STREAM.INFO.ARANCINI_CAUSAL", "$JS.API.STREAM.CREATE.ARANCINI_CAUSAL",
			"$JS.API.STREAM.UPDATE.ARANCINI_CAUSAL",
		},
		SubscribeAllow: []string{"_INBOX.>"},
	}
	return accounts.GenerateUserCredentialsWithSigningKey(account, accountPublicKey, signingKeySeed, "bmp-collector", accounts.CredentialTypeService, permissions, 0)
}

func generateGNMICollectorCredsWithKey(account, accountPublicKey, signingKeySeed string) (*accounts.UserCredentials, error) {
	return GenerateGNMICollectorCredsWithSigningKey(account, accountPublicKey, signingKeySeed, "", "")
}

// GenerateGNMICollectorCredsWithSigningKey issues least-privilege hub NATS user
// credentials for serviceradar-gnmi-collector, optionally scoped to a specific
// pool ID.
func GenerateGNMICollectorCredsWithSigningKey(account, accountPublicKey, signingKeySeed, poolID, edgeDomain string) (*accounts.UserCredentials, error) {
	permissions, userName, err := GNMICollectorPermissions(poolID, edgeDomain)
	if err != nil {
		return nil, err
	}
	return accounts.GenerateUserCredentialsWithSigningKey(
		account,
		accountPublicKey,
		signingKeySeed,
		userName,
		accounts.CredentialTypeService,
		permissions,
		0,
	)
}

// GNMICollectorPermissions builds least-privilege NATS permissions for
// serviceradar-gnmi-collector on either the hub JetStream API ($JS.API) or an
// edge leaf domain ($JS.<edgeDomain>.API).
func GNMICollectorPermissions(poolID, edgeDomain string) (*accounts.UserPermissions, string, error) {
	trimmedPool := strings.TrimSpace(poolID)
	if trimmedPool != "" && !isSafeSubjectToken(trimmedPool) {
		return nil, "", fmt.Errorf("%w: %q", ErrPoolIDInvalidSubject, poolID)
	}

	trimmedDomain := strings.TrimSpace(edgeDomain)
	if trimmedDomain != "" && !isSafeSubjectToken(trimmedDomain) {
		return nil, "", fmt.Errorf("%w: %q", ErrEdgeDomainInvalidSubject, edgeDomain)
	}

	apiPrefix := "$JS.API"
	if trimmedDomain != "" {
		apiPrefix = "$JS." + trimmedDomain + ".API"
	}

	probeSubject := "serviceradar.control.gnmi.probe.>"
	userName := "gnmi-collector"
	if trimmedPool != "" {
		probeSubject = "serviceradar.control.gnmi.probe." + trimmedPool
		userName = "gnmi-collector-" + trimmedPool
	}

	publishAllow := slices.Concat(
		[]string{
			"metrics.v1.*.gnmi.>",
			"metrics.optical.dom",
			"events.ocsf.gnmi.v1",
			"events.ocsf.gnmi.>",
			"events.v1.*.ocsf.gnmi",
			"serviceradar.control.gnmi.credentials.redeem",
			apiPrefix + ".INFO",
			apiPrefix + ".STREAM.INFO.metrics",
			apiPrefix + ".STREAM.CREATE.metrics",
			apiPrefix + ".STREAM.UPDATE.metrics",
			apiPrefix + ".STREAM.INFO.events",
			apiPrefix + ".STREAM.CREATE.events",
			apiPrefix + ".STREAM.UPDATE.events",
			apiPrefix + ".STREAM.CREATE.KV_gnmi_block_leases",
			apiPrefix + ".STREAM.UPDATE.KV_gnmi_block_leases",
			"$KV.gnmi_block_leases.>",
		},
		gnmiCollectorBucketSubjects(apiPrefix, "KV_serviceradar-gnmi-desired"),
		gnmiCollectorBucketSubjects(apiPrefix, "KV_gnmi_block_leases"),
	)

	permissions := &accounts.UserPermissions{
		PublishAllow: publishAllow,
		PublishDeny: []string{
			"$SYS.>",
			"$KV.serviceradar-gnmi-desired.>",
			"logs.>",
			"traps.>",
			"flows.>",
			"arancini.>",
		},
		SubscribeAllow: []string{
			"_INBOX.>",
			probeSubject,
			"$KV.gnmi_block_leases.>",
		},
		SubscribeDeny:  []string{"$SYS.>"},
		AllowResponses: true,
		MaxResponses:   16,
	}

	return permissions, userName, nil
}

func gnmiCollectorBucketSubjects(apiPrefix, stream string) []string {
	return []string{
		apiPrefix + ".STREAM.INFO." + stream,
		apiPrefix + ".STREAM.MSG.GET." + stream,
		apiPrefix + ".DIRECT.GET." + stream + ".>",
		apiPrefix + ".CONSUMER.CREATE." + stream,
		apiPrefix + ".CONSUMER.CREATE." + stream + ".>",
		apiPrefix + ".CONSUMER.DELETE." + stream + ".>",
		"$JS.FC." + stream + ".>",
		"$JS.ACK." + stream + ".>",
	}
}
