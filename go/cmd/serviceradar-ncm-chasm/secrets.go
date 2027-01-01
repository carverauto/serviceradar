/*
 * Copyright 2026 Carver Automation Corporation.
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

package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
)

var (
	errInvalidEnvelopeKeyLength   = errors.New("invalid_envelope_key_length")
	errMissingSealedSecrets       = errors.New("missing_sealed_secrets")
	errMissingEnvelopeKey         = errors.New("missing_envelope_key")
	errInvalidEnvelopeKey         = errors.New("invalid_envelope_key")
	errInvalidEnvelopeNonce       = errors.New("invalid_envelope_nonce")
	errInvalidEnvelopeCiphertext  = errors.New("invalid_envelope_ciphertext")
	errInvalidEnvelopeTag         = errors.New("invalid_envelope_tag")
	errInvalidEnvelopeCipher      = errors.New("invalid_envelope_cipher")
	errInvalidEnvelopeGCM         = errors.New("invalid_envelope_gcm")
	errInvalidEnvelopeSizes       = errors.New("invalid_envelope_sizes")
	errSealedSecretsDecryptFailed = errors.New("sealed_secrets_decrypt_failed")
	errInvalidSealedSecretsJSON   = errors.New("invalid_sealed_secrets_json")
	errUnsupportedEnvelopeAlg     = errors.New("unsupported_envelope_alg")
)

const aadPrefix = "ncm-return:"

type sealedSecretsEnvelope struct {
	Alg           string `json:"alg"`
	NonceB64      string `json:"nonce_b64"`
	CiphertextB64 string `json:"ciphertext_b64"`
	TagB64        string `json:"tag_b64"`
}

type secretBundle struct {
	SecretVariables map[string]string `json:"secret_variables"`
	Username        string            `json:"username"`
	Password        string            `json:"password"`
	PrivateKeyPEM   string            `json:"private_key_pem"`
}

func appendEnvelopeAAD(dst []byte, returnID string) []byte {
	dst = append(dst, aadPrefix...)
	return append(dst, returnID...)
}

func sealSecrets(key []byte, returnID string, bundle secretBundle) (*sealedSecretsEnvelope, error) {
	if len(key) != 32 {
		return nil, errInvalidEnvelopeKeyLength
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return nil, err
	}
	plaintext, err := json.Marshal(bundle)
	if err != nil {
		return nil, err
	}
	var aadStack [128]byte
	aad := appendEnvelopeAAD(aadStack[:0], returnID)
	sealed := gcm.Seal(nil, nonce, plaintext, aad)
	tagLen := gcm.Overhead()
	ct := sealed[:len(sealed)-tagLen]
	tag := sealed[len(sealed)-tagLen:]
	return &sealedSecretsEnvelope{
		Alg:           "A256GCM",
		NonceB64:      base64.StdEncoding.EncodeToString(nonce),
		CiphertextB64: base64.StdEncoding.EncodeToString(ct),
		TagB64:        base64.StdEncoding.EncodeToString(tag),
	}, nil
}

// compileEnvelopeKeys decodes unique valid 32-byte AES-256-GCM keys once
// during Configure so hot-path return handling avoids base64 and cipher setup.
func compileEnvelopeKeys(keysB64 []string) ([]cipher.AEAD, error) {
	var aeads []cipher.AEAD
	var seen [4]string
	seenCount := 0
	var seenOverflow map[string]struct{}
	var lastErr error
	foundAny := false

	for _, k := range keysB64 {
		if k == "" {
			continue
		}
		foundAny = true
		dup := false
		for i := 0; i < seenCount; i++ {
			if seen[i] == k {
				dup = true
				break
			}
		}
		if dup {
			continue
		}
		if seenCount < len(seen) {
			seen[seenCount] = k
			seenCount++
		} else {
			if seenOverflow == nil {
				seenOverflow = map[string]struct{}{}
			}
			if _, ok := seenOverflow[k]; ok {
				continue
			}
			seenOverflow[k] = struct{}{}
		}

		gcm, err := decodeAEAD(k)
		if err != nil {
			lastErr = err
			continue
		}
		aeads = append(aeads, gcm)
	}
	if !foundAny {
		return nil, errMissingEnvelopeKey
	}
	if len(aeads) == 0 {
		return nil, lastErr
	}
	return aeads, nil
}

func decodeAEAD(keyB64 string) (cipher.AEAD, error) {
	key, err := base64.StdEncoding.DecodeString(keyB64)
	if err != nil || len(key) != 32 {
		return nil, errInvalidEnvelopeKey
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, errInvalidEnvelopeCipher
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, errInvalidEnvelopeGCM
	}
	return gcm, nil
}

func unsealSecretsWithKeys(keysB64 []string, returnID string, env *sealedSecretsEnvelope) (secretBundle, error) {
	if env == nil {
		return secretBundle{}, errMissingSealedSecrets
	}
	if env.Alg != "A256GCM" {
		return secretBundle{}, fmt.Errorf("%w: %s", errUnsupportedEnvelopeAlg, env.Alg)
	}
	aeads, err := compileEnvelopeKeys(keysB64)
	if err != nil {
		return secretBundle{}, err
	}
	return unsealSecretsWithAEADs(aeads, returnID, env)
}

func unsealSecretsWithAEADs(aeads []cipher.AEAD, returnID string, env *sealedSecretsEnvelope) (secretBundle, error) {
	if env == nil {
		return secretBundle{}, errMissingSealedSecrets
	}
	if env.Alg != "A256GCM" {
		return secretBundle{}, fmt.Errorf("%w: %s", errUnsupportedEnvelopeAlg, env.Alg)
	}
	if len(aeads) == 0 {
		return secretBundle{}, errMissingEnvelopeKey
	}

	nonceLen := base64.StdEncoding.DecodedLen(len(env.NonceB64))
	ctMaxLen := base64.StdEncoding.DecodedLen(len(env.CiphertextB64))
	tagMaxLen := base64.StdEncoding.DecodedLen(len(env.TagB64))

	nonceBuf := make([]byte, nonceLen)
	nn, err := base64.StdEncoding.Decode(nonceBuf, []byte(env.NonceB64))
	if err != nil {
		return secretBundle{}, errInvalidEnvelopeNonce
	}
	nonce := nonceBuf[:nn]

	combined := make([]byte, ctMaxLen+tagMaxLen)
	cn, err := base64.StdEncoding.Decode(combined, []byte(env.CiphertextB64))
	if err != nil {
		return secretBundle{}, errInvalidEnvelopeCiphertext
	}
	tn, err := base64.StdEncoding.Decode(combined[cn:], []byte(env.TagB64))
	if err != nil {
		return secretBundle{}, errInvalidEnvelopeTag
	}
	combined = combined[:cn+tn]

	var aadStack [128]byte
	aad := appendEnvelopeAAD(aadStack[:0], returnID)

	var plaintext []byte
	var ptBuf []byte
	if len(aeads) > 1 {
		ptBuf = make([]byte, 0, len(combined))
	}
	var lastErr error
	for _, gcm := range aeads {
		if nn != gcm.NonceSize() || tn != gcm.Overhead() {
			lastErr = errInvalidEnvelopeSizes
			continue
		}
		dst := combined[:0]
		if len(aeads) > 1 {
			dst = ptBuf[:0]
		}
		pt, err := gcm.Open(dst, nonce, combined, aad)
		if err == nil {
			plaintext = pt
			break
		}
		lastErr = errSealedSecretsDecryptFailed
	}
	if plaintext == nil {
		if lastErr == nil {
			return secretBundle{}, errMissingEnvelopeKey
		}
		return secretBundle{}, lastErr
	}

	var bundle secretBundle
	if err := json.Unmarshal(plaintext, &bundle); err != nil {
		return secretBundle{}, errInvalidSealedSecretsJSON
	}
	if bundle.SecretVariables == nil {
		bundle.SecretVariables = map[string]string{}
	}
	return bundle, nil
}
