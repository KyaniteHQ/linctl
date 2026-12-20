//go:build !windows

package config

import (
	"flag"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"syscall"
	"testing"

	"github.com/stretchr/testify/require"
)

// childTestEnv holds the name of the test a child test process runs. RLIMIT_FSIZE applies to the whole process,
// so lowering it can also break the test log and coverage files go test writes; only a child process lowers it.
const childTestEnv = "LINCTL_TEST_CHILD"

// runInChildProcess runs body in a copy of the test binary that runs only the current test, so body may call
// limitFileSizeToZero. The test fails with the child's output when the child fails.
func runInChildProcess(t *testing.T, body func(t *testing.T)) {
	t.Helper()
	if os.Getenv(childTestEnv) == t.Name() {
		body(t)
		return
	}

	patterns := strings.Split(t.Name(), "/")
	for i, name := range patterns {
		patterns[i] = "^" + regexp.QuoteMeta(name) + "$"
	}
	args := []string{"-test.run=" + strings.Join(patterns, "/"), "-test.v"}
	// The child's coverage counters join the parent's profile, which covers the error paths body reaches.
	if coverDir := flag.Lookup("test.gocoverdir"); coverDir != nil && coverDir.Value.String() != "" {
		args = append(args, "-test.gocoverdir="+coverDir.Value.String())
	}
	cmd := exec.CommandContext(t.Context(), os.Args[0], args...)
	cmd.Env = append(os.Environ(), childTestEnv+"="+t.Name())
	output, err := cmd.CombinedOutput()

	require.NoError(t, err, "child test process failed:\n%s", output)
	require.Contains(t, string(output), "--- PASS: "+t.Name()+" ", "child test process did not run the test:\n%s", output)
}

// limitFileSizeToZero makes the process's file writes fail with EFBIG until the returned restore runs.
func limitFileSizeToZero(t *testing.T) func() {
	t.Helper()
	require.Equal(t, t.Name(), os.Getenv(childTestEnv), "lower the file size limit only inside runInChildProcess")
	var original syscall.Rlimit
	require.NoError(t, syscall.Getrlimit(syscall.RLIMIT_FSIZE, &original))
	limited := original
	limited.Cur = 0
	require.NoError(t, syscall.Setrlimit(syscall.RLIMIT_FSIZE, &limited))
	restore := func() { require.NoError(t, syscall.Setrlimit(syscall.RLIMIT_FSIZE, &original)) }
	t.Cleanup(restore)

	return restore
}
