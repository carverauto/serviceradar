// Package k8s_test checks what run.sh would send to a cluster. Nothing here talks
// to one.
package k8s_test

import (
	"bytes"
	"errors"
	"io"
	"os/exec"
	"testing"

	"github.com/bazelbuild/rules_go/go/runfiles"
	"github.com/stretchr/testify/require"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	"k8s.io/apimachinery/pkg/runtime/serializer"
	"k8s.io/apimachinery/pkg/util/yaml"
	"k8s.io/client-go/kubernetes/scheme"
)

const namespace = "uplink-bench-test"

func command(t *testing.T, args ...string) *exec.Cmd {
	t.Helper()
	script, err := runfiles.Rlocation("_main/go/tools/camera-uplink-bench/k8s/run.sh")
	require.NoError(t, err)
	command := exec.CommandContext(t.Context(), "bash", append([]string{script}, args...)...)
	command.Env = []string{
		"PATH=/usr/bin:/bin", "NAMESPACE=" + namespace,
		"BENCH_IMAGE=registry.example.com/bench:test", "GATEWAY_IMAGE=registry.example.com/gateway:test",
		"CORE_IMAGE=registry.example.com/core:test",
		"GATEWAY_NODE=host01", "CORE_NODE=host02", "GENERATOR_NODE=host03", "AGENT_NODE=host04",
	}
	return command
}

func TestManifestsStayInTheirNamespace(t *testing.T) {
	decoder := serializer.NewCodecFactory(scheme.Scheme, serializer.EnableStrict).UniversalDeserializer()
	for _, kind := range []string{"generator-only", "rtsp-only", "gateway", "upload", "agent"} {
		t.Run(kind, func(t *testing.T) {
			rendered, err := command(t, "render", kind).Output()
			require.NoError(t, err)

			pods := 0
			documents := yaml.NewDocumentDecoder(io.NopCloser(bytes.NewReader(rendered)))
			defer func() { _ = documents.Close() }()
			for {
				document := make([]byte, len(rendered))
				size, err := documents.Read(document)
				if errors.Is(err, io.EOF) {
					break
				}
				require.NoError(t, err)
				object, _, err := decoder.Decode(document[:size], nil, nil)
				require.NoError(t, err, "%s", document[:size])
				accessor, err := meta.Accessor(object)
				require.NoError(t, err)
				if _, ok := object.(*corev1.Namespace); ok {
					require.Equal(t, namespace, accessor.GetName())
					continue
				}
				require.Equal(t, namespace, accessor.GetNamespace(), accessor.GetName())
				if pod, ok := object.(*corev1.Pod); ok {
					pods++
					require.False(t, *pod.Spec.AutomountServiceAccountToken, pod.Name)
					require.NotEmpty(t, pod.Spec.NodeSelector["kubernetes.io/hostname"], pod.Name)
				}
			}
			require.GreaterOrEqual(t, pods, 4)
		})
	}
}

// The clean-up deletes the namespace, so it must refuse any that is not the bench's.
func TestCleanRefusesOtherNamespaces(t *testing.T) {
	refused := command(t, "clean")
	refused.Env = append(refused.Env, "NAMESPACE=other")
	output, err := refused.CombinedOutput()
	require.Error(t, err)
	require.Contains(t, string(output), "NAMESPACE must start with uplink-bench")
}
