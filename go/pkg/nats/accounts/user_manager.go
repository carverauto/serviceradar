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

package accounts

import (
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/nats-io/jwt/v2"
	"github.com/nats-io/nkeys"
)

// UserCredentialType specifies the purpose of the credentials.
type UserCredentialType string

const (
	CredentialTypeCollector UserCredentialType = "collector"
	CredentialTypeService   UserCredentialType = "service"
	CredentialTypeAdmin     UserCredentialType = "admin"
)

// UserPermissions defines publish/subscribe permissions.
type UserPermissions struct {
	PublishAllow   []string `json:"publish_allow"`
	PublishDeny    []string `json:"publish_deny"`
	SubscribeAllow []string `json:"subscribe_allow"`
	SubscribeDeny  []string `json:"subscribe_deny"`
	AllowResponses bool     `json:"allow_responses"`
	MaxResponses   int32    `json:"max_responses"`
}

// UserCredentials contains the generated NATS user credentials.
type UserCredentials struct {
	UserPublicKey    string    `json:"user_public_key"`
	UserJWT          string    `json:"user_jwt"`
	CredsFileContent string    `json:"creds_file_content"`
	ExpiresAt        time.Time `json:"expires_at,omitempty"`
}

// GenerateUserCredentials creates NATS credentials for a user in an account.
// The accountSeed is the account private key (passed from Elixir storage).
func GenerateUserCredentials(
	namespace string,
	accountSeed string,
	userName string,
	credType UserCredentialType,
	permissions *UserPermissions,
	expirationSeconds int64,
) (*UserCredentials, error) {
	return GenerateUserCredentialsWithSigningKey(
		namespace,
		"",
		accountSeed,
		userName,
		credType,
		permissions,
		expirationSeconds,
	)
}

// GenerateUserCredentialsWithSigningKey creates NATS credentials for a user in
// an existing account identified by accountPublicKey, signed by signingKeySeed
// (which may be either the account's primary key or one of its registered
// signing keys). When accountPublicKey is empty, it is derived from
// signingKeySeed.
func GenerateUserCredentialsWithSigningKey(
	namespace string,
	accountPublicKey string,
	signingKeySeed string,
	userName string,
	credType UserCredentialType,
	permissions *UserPermissions,
	expirationSeconds int64,
) (*UserCredentials, error) {
	signingKP, err := nkeys.FromSeed([]byte(signingKeySeed))
	if err != nil {
		return nil, fmt.Errorf("invalid account seed: %w", err)
	}

	accountPublicKey = strings.TrimSpace(accountPublicKey)
	if accountPublicKey == "" {
		accountPublicKey, err = signingKP.PublicKey()
		if err != nil {
			return nil, fmt.Errorf("failed to get account public key: %w", err)
		}
	}

	// Generate user key pair
	userKP, err := nkeys.CreateUser()
	if err != nil {
		return nil, fmt.Errorf("failed to create user key: %w", err)
	}

	userPublicKey, err := userKP.PublicKey()
	if err != nil {
		return nil, fmt.Errorf("failed to get user public key: %w", err)
	}

	userSeed, err := userKP.Seed()
	if err != nil {
		return nil, fmt.Errorf("failed to get user seed: %w", err)
	}

	// Create user claims
	claims := jwt.NewUserClaims(userPublicKey)
	claims.Name = userName
	claims.IssuerAccount = accountPublicKey

	// Apply permissions based on credential type
	if err := validateUserPermissions(namespace, credType, permissions); err != nil {
		return nil, err
	}
	applyUserPermissions(claims, namespace, credType, permissions)

	// Set expiration if specified
	var expiresAt time.Time
	if expirationSeconds > 0 {
		expiresAt = time.Now().Add(time.Duration(expirationSeconds) * time.Second)
		claims.Expires = expiresAt.Unix()
	}

	// Sign the user claims with the account or signing key
	userJWT, err := claims.Encode(signingKP)
	if err != nil {
		return nil, fmt.Errorf("failed to sign user claims: %w", err)
	}

	// Format as .creds file content
	credsContent := formatCredsFile(userJWT, userSeed)

	return &UserCredentials{
		UserPublicKey:    userPublicKey,
		UserJWT:          userJWT,
		CredsFileContent: credsContent,
		ExpiresAt:        expiresAt,
	}, nil
}

func validateUserPermissions(
	namespace string,
	credType UserCredentialType,
	custom *UserPermissions,
) error {
	if custom == nil {
		return nil
	}

	leafDomain := serviceLeafDomain(credType, custom)
	collectorSite, collectorAllowed := collectorPublishScope(credType, custom)
	for _, subject := range custom.PublishAllow {
		if allowedLeafLinkSubject(leafDomain, subject) {
			continue
		}
		// Core provisions SNMP_TRAPS on leaf domains. Keep these API
		// requests publish-only, with no access to other stream operations.
		if credType == CredentialTypeService && (subject == "$JS.*.API.STREAM.INFO.SNMP_TRAPS" ||
			subject == "$JS.*.API.STREAM.CREATE.SNMP_TRAPS") {
			continue
		}
		if collectorAllowed && allowedCollectorPublishSystemSubject(collectorSite, subject) {
			continue
		}
		if !userSubjectWithinApprovedScope(namespace, credType, subject) {
			return fmt.Errorf("%w: publish subject %q", ErrSubjectOutOfScope, subject)
		}
	}
	for _, subject := range custom.PublishDeny {
		if !userSubjectWithinApprovedScope(namespace, credType, subject) {
			return fmt.Errorf("%w: publish deny subject %q", ErrSubjectOutOfScope, subject)
		}
	}
	for _, subject := range custom.SubscribeAllow {
		if allowedLeafLinkSubject(leafDomain, subject) {
			continue
		}
		if !userSubjectWithinApprovedScope(namespace, credType, subject) {
			return fmt.Errorf("%w: subscribe subject %q", ErrSubjectOutOfScope, subject)
		}
	}
	for _, subject := range custom.SubscribeDeny {
		if !userSubjectWithinApprovedScope(namespace, credType, subject) {
			return fmt.Errorf("%w: subscribe deny subject %q", ErrSubjectOutOfScope, subject)
		}
	}

	return nil
}

const hubJetStreamDomain = "hub"

func collectorPublishScope(credType UserCredentialType, custom *UserPermissions) (string, bool) {
	if credType != CredentialTypeCollector {
		return "", false
	}
	var site string
	var defaultDomain, hubRules bool
	for _, subject := range custom.PublishAllow {
		domain, op, ok := splitJetStreamAPISubject(subject)
		if !ok {
			continue
		}
		switch {
		case isCollectorStreamOp(op):
			if domain == "" {
				defaultDomain = true
			} else if isEdgeJetStreamDomain(domain) {
				if site != "" && site != domain {
					return "", false
				}
				site = domain
			}
		case isRuleBucketRead(op):
			switch domain {
			case "":
				defaultDomain = true
			case hubJetStreamDomain:
				hubRules = true
			}
		}
	}
	if defaultDomain && (site != "" || hubRules) {
		return "", false
	}
	return site, true
}

func allowedCollectorPublishSystemSubject(site, subject string) bool {
	if subject == "$JS.FC.KV_serviceradar-zen-rules.>" {
		return true
	}

	domain, op, ok := splitJetStreamAPISubject(subject)
	if !ok {
		return false
	}

	if isCollectorStreamOp(op) {
		return domain == site
	}

	if isRuleBucketRead(op) {
		if site != "" {
			return domain == hubJetStreamDomain
		}
		return domain == "" || domain == hubJetStreamDomain
	}

	return false
}

func isCollectorStreamOp(op string) bool {
	switch op {
	case "STREAM.INFO.events",
		"STREAM.CREATE.events",
		"STREAM.UPDATE.events",
		"STREAM.INFO.flows",
		"STREAM.CREATE.flows",
		"STREAM.UPDATE.flows":
		return true
	}
	return false
}

func isRuleBucketRead(op string) bool {
	switch op {
	case "STREAM.INFO.KV_serviceradar-zen-rules",
		"DIRECT.GET.KV_serviceradar-zen-rules.>",
		"CONSUMER.CREATE.KV_serviceradar-zen-rules",
		"CONSUMER.CREATE.KV_serviceradar-zen-rules.>",
		"CONSUMER.DELETE.KV_serviceradar-zen-rules.>":
		return true
	}
	return false
}

// A leaf relays requests and replies in both directions. Only its symmetric
// service grant can carry a single site API and the hub rule-bucket requests.
func serviceLeafDomain(credType UserCredentialType, custom *UserPermissions) string {
	if credType != CredentialTypeService || !slices.Equal(custom.PublishAllow, custom.SubscribeAllow) {
		return ""
	}
	var site string
	for _, subject := range custom.PublishAllow {
		domain, op, ok := splitJetStreamAPISubject(subject)
		if ok && op == ">" && isEdgeJetStreamDomain(domain) {
			if site != "" && site != domain {
				return ""
			}
			site = domain
		}
	}
	return site
}

func allowedLeafLinkSubject(site, subject string) bool {
	if site == "" {
		return false
	}
	if subject == "$JS.S.>" || subject == "$JSC.R.>" {
		return true
	}
	domain, op, ok := splitJetStreamAPISubject(subject)
	return ok && ((domain == site && op == ">") || (domain == hubJetStreamDomain && isRuleBucketRead(op)))
}

func splitJetStreamAPISubject(subject string) (string, string, bool) {
	if rest, found := strings.CutPrefix(subject, "$JS.API."); found && rest != "" {
		return "", rest, true
	}
	rest, found := strings.CutPrefix(subject, "$JS.")
	if !found {
		return "", "", false
	}
	domain, op, found := strings.Cut(rest, ".API.")
	if !found || domain == "" || op == "" {
		return "", "", false
	}
	return domain, op, true
}

func isEdgeJetStreamDomain(domain string) bool {
	id, ok := strings.CutPrefix(domain, "edge_")
	if !ok || len(id) != 32 {
		return false
	}
	for _, r := range id {
		if (r < 'a' || r > 'f') && (r < '0' || r > '9') {
			return false
		}
	}
	return true
}

// applyUserPermissions sets permissions on user claims based on credential type.
func applyUserPermissions(
	claims *jwt.UserClaims,
	namespace string,
	credType UserCredentialType,
	custom *UserPermissions,
) {
	// Start with type-based defaults
	switch credType {
	case CredentialTypeCollector:
		// Collectors can publish to subjects (mapped by account to namespace-prefixed)
		// and subscribe to responses
		claims.Pub.Allow.Add("logs.>")
		claims.Pub.Allow.Add("otel.traces.>")
		claims.Pub.Allow.Add("otel.metrics.>")
		claims.Pub.Allow.Add("telemetry.>")
		claims.Pub.Allow.Add("netflow.>")
		claims.Pub.Allow.Add("arancini.updates.>")
		claims.Sub.Allow.Add("_INBOX.>")
		claims.Resp = &jwt.ResponsePermission{
			MaxMsgs: 1,
			Expires: time.Minute,
		}

	case CredentialTypeService:
		// Internal services have broader permissions within namespace scope
		claims.Pub.Allow.Add(fmt.Sprintf("%s.>", namespace))
		claims.Sub.Allow.Add(fmt.Sprintf("%s.>", namespace))
		claims.Sub.Allow.Add("_INBOX.>")
		claims.Resp = &jwt.ResponsePermission{
			MaxMsgs: 100,
			Expires: time.Minute * 5,
		}

	case CredentialTypeAdmin:
		// Admin can read from namespace subjects but not publish
		claims.Sub.Allow.Add(fmt.Sprintf("%s.>", namespace))
		claims.Sub.Allow.Add("_INBOX.>")
		// Limited publish for admin operations
		claims.Pub.Allow.Add(fmt.Sprintf("%s.admin.>", namespace))
	}

	// Override with custom permissions if provided
	if custom != nil {
		if len(custom.PublishAllow) > 0 {
			claims.Pub.Allow = jwt.StringList{}
			for _, p := range custom.PublishAllow {
				claims.Pub.Allow.Add(p)
			}
		}
		if len(custom.PublishDeny) > 0 {
			for _, p := range custom.PublishDeny {
				claims.Pub.Deny.Add(p)
			}
		}
		if len(custom.SubscribeAllow) > 0 {
			claims.Sub.Allow = jwt.StringList{}
			for _, p := range custom.SubscribeAllow {
				claims.Sub.Allow.Add(p)
			}
		}
		if len(custom.SubscribeDeny) > 0 {
			for _, p := range custom.SubscribeDeny {
				claims.Sub.Deny.Add(p)
			}
		}
		if custom.AllowResponses {
			maxMsgs := 1
			if custom.MaxResponses > 0 {
				maxMsgs = int(custom.MaxResponses)
			}
			claims.Resp = &jwt.ResponsePermission{
				MaxMsgs: maxMsgs,
				Expires: time.Minute,
			}
		}
	}
}

// formatCredsFile creates the content of a NATS .creds file.
func formatCredsFile(jwt string, seed []byte) string {
	return fmt.Sprintf(`-----BEGIN NATS USER JWT-----
%s
------END NATS USER JWT------

************************* IMPORTANT *************************
NKEY Seed printed below can be used to sign and prove identity.
NKEYs are sensitive and should be treated as secrets.

-----BEGIN USER NKEY SEED-----
%s
------END USER NKEY SEED------

*************************************************************
`, jwt, string(seed))
}
