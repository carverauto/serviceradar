package turnrelay

import (
	"testing"

	"github.com/stretchr/testify/require"
)

func TestParseCPUStat(t *testing.T) {
	status, err := parseCPUStat([]byte("usage_usec 5000\nnr_periods 10\nnr_throttled 2\nthrottled_usec 300\n"))
	require.NoError(t, err)
	require.Equal(t, cpuStatus{UsageUsec: 5000, Periods: 10, ThrottledPeriods: 2, ThrottledUsec: 300}, status)

	_, err = parseCPUStat([]byte("some avg10=0.00\n"))
	require.ErrorIs(t, err, errNoCPUUsage)
}
