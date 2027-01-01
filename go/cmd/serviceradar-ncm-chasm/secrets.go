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

type sealedSecretsEnvelope struct {
	Alg           string `json:"alg"`
	NonceB64      string `json:"nonce_b64"`
	CiphertextB64 string `json:"ciphertext_b64"`
	TagB64        string `json:"tag_b64"`
}

type secretBundle struct {
	Username        string            `json:"username"`
	Password        string            `json:"password"`
	PrivateKeyPEM   string            `json:"private_key_pem"`
	SecretVariables map[string]string `json:"secret_variables"`
}

func envelopeAAD(returnID string) []byte {
	return []byte("ncm-return:" + returnID)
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
	sealed := gcm.Seal(nil, nonce, plaintext, envelopeAAD(returnID))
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

func unsealSecretsWithKeys(keysB64 []string, returnID string, env *sealedSecretsEnvelope) (secretBundle, error) {
	if env == nil {
		return secretBundle{}, errMissingSealedSecrets
	}
	if env.Alg != "A256GCM" {
		return secretBundle{}, fmt.Errorf("%w: %s", errUnsupportedEnvelopeAlg, env.Alg)
	}

	var candidates []string
	seen := map[string]struct{}{}
	for _, k := range keysB64 {
		if k == "" {
			continue
		}
		if _, ok := seen[k]; ok {
			continue
		}
		seen[k] = struct{}{}
		candidates = append(candidates, k)
	}
	if len(candidates) == 0 {
		return secretBundle{}, errMissingEnvelopeKey
	}

	var lastErr error
	for _, keyB64 := range candidates {
		bundle, err := unsealSecrets(keyB64, returnID, env)
		if err == nil {
			return bundle, nil
		}
		lastErr = err
	}
	return secretBundle{}, lastErr
}

func unsealSecrets(keyB64 string, returnID string, env *sealedSecretsEnvelope) (secretBundle, error) {
	if env == nil {
		return secretBundle{}, errMissingSealedSecrets
	}
	if env.Alg != "A256GCM" {
		return secretBundle{}, fmt.Errorf("%w: %s", errUnsupportedEnvelopeAlg, env.Alg)
	}
	if keyB64 == "" {
		return secretBundle{}, errMissingEnvelopeKey
	}
	key, err := base64.StdEncoding.DecodeString(keyB64)
	if err != nil || len(key) != 32 {
		return secretBundle{}, errInvalidEnvelopeKey
	}
	nonce, err := base64.StdEncoding.DecodeString(env.NonceB64)
	if err != nil {
		return secretBundle{}, errInvalidEnvelopeNonce
	}
	ct, err := base64.StdEncoding.DecodeString(env.CiphertextB64)
	if err != nil {
		return secretBundle{}, errInvalidEnvelopeCiphertext
	}
	tag, err := base64.StdEncoding.DecodeString(env.TagB64)
	if err != nil {
		return secretBundle{}, errInvalidEnvelopeTag
	}

	block, err := aes.NewCipher(key)
	if err != nil {
		return secretBundle{}, errInvalidEnvelopeCipher
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return secretBundle{}, errInvalidEnvelopeGCM
	}
	if len(nonce) != gcm.NonceSize() || len(tag) != gcm.Overhead() {
		return secretBundle{}, errInvalidEnvelopeSizes
	}

	combined := make([]byte, 0, len(ct)+len(tag))
	combined = append(combined, ct...)
	combined = append(combined, tag...)

	plaintext, err := gcm.Open(nil, nonce, combined, envelopeAAD(returnID))
	if err != nil {
		return secretBundle{}, errSealedSecretsDecryptFailed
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
