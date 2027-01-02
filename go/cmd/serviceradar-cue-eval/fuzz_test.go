package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"testing"
)

func FuzzDecodeAndEval(f *testing.F) {
	seedReq, _ := json.Marshal(Request{ID: "seed-1", Method: "health"})
	var framed bytes.Buffer
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(seedReq)))
	framed.Write(hdr[:])
	framed.Write(seedReq)

	f.Add(framed.Bytes())
	f.Add([]byte{0, 0, 0, 2, '{', '}'})
	f.Add([]byte{0, 0, 0, 5, 'n', 'o', 't', '-', 'j'})
	f.Add([]byte{0x7f, 0xff, 0xff, 0xff})

	f.Fuzz(func(t *testing.T, data []byte) {
		var out bytes.Buffer
		_ = serveStream(bytes.NewReader(data), &out, workerConfig{
			maxPayloadBytes: 64 * 1024,
			maxEvals:        4,
		})

		// Also fuzz raw CUE text passed as pack.cue through sandboxed validate_pack.
		if len(data) <= 4096 {
			ev := newEvaluator()
			rawParams, _ := json.Marshal(map[string]any{
				"pack_files": map[string]string{
					"cue.mod/module.cue":       testModuleCue,
					"schema/device_config.cue": testSchemaCue,
					"pack.cue":                 string(data),
				},
			})
			_, _, _ = ev.handle(Request{
				ID:        "fuzz",
				Method:    "validate_pack",
				TimeoutMS: 200,
				Params:    rawParams,
			})
		}
	})
}
