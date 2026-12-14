//go:build !windows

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

package endpointinventory

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

const macTestUser = "casey-example"

func writeMacTestFile(t *testing.T, root, path, content string) {
	t.Helper()

	path = filepath.Join(root, path)
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0600); err != nil {
		t.Fatal(err)
	}
}

func macTestPropertyList(values ...string) string {
	var builder strings.Builder
	builder.WriteString(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Nested</key><dict><key>CFBundleIdentifier</key><string>nested.value</string></dict>
`)
	for index := 0; index+1 < len(values); index += 2 {
		fmt.Fprintf(&builder, "<key>%s</key><string>%s</string>\n", values[index], values[index+1])
	}
	builder.WriteString("</dict></plist>\n")

	return builder.String()
}

func macTestApplication(identifier, version string) string {
	return macTestPropertyList("CFBundleIdentifier", identifier, "CFBundleShortVersionString", version)
}

// macTestRoot is a Mac with macOS 99.4, two builds of one Homebrew formula, and
// applications in the shared folder and in a user's folder.
func macTestRoot(t *testing.T) string {
	t.Helper()

	root := t.TempDir()
	writeMacTestFile(t, root, macOSVersionPath, macTestPropertyList("ProductName", "macOS", "ProductVersion", "99.4"))
	writeMacTestFile(t, root, "/opt/homebrew/Cellar/starforge@3/3.5.0/INSTALL_RECEIPT.json", "{}")
	writeMacTestFile(t, root, "/opt/homebrew/Cellar/starforge@3/3.5.0_2/INSTALL_RECEIPT.json", "{}")
	writeMacTestFile(t, root, "/Applications/Orbit.app/Contents/Info.plist", macTestApplication("com.example.orbit", "7.1"))
	writeMacTestFile(t, root, "/Applications/Orbit.app/Contents/Helpers/Inner.app/Contents/Info.plist",
		macTestApplication("com.example.inner", "1.0"))
	writeMacTestFile(t, root, "/Applications/Example Suite/Comet.app/WrappedBundle/Info.plist",
		macTestPropertyList("CFBundleIdentifier", "com.example.comet", "CFBundleVersion", "42"))
	writeMacTestFile(t, root, "/Users/"+macTestUser+"/Applications/Orbit.app/Contents/Info.plist",
		macTestApplication("com.example.orbit", "7.1"))
	writeMacTestFile(t, root, "/Users/"+macTestUser+"/Applications/Nebula.app/Contents/Info.plist",
		macTestApplication("com.example.nebula", "0.9"))

	return root
}

func runMacTestScan(t *testing.T, root string, collectPaths bool) *ScanPayload {
	t.Helper()

	state := t.TempDir()
	cfg := DefaultConfig()
	cfg.Enabled = true
	cfg.AgentID = endpointInventoryTestAgentID
	cfg.Sources = PlatformSources("darwin")
	cfg.SpoolDir = filepath.Join(state, "spool")
	cfg.CacheDir = filepath.Join(state, "cache")
	cfg.TmpDir = filepath.Join(state, "tmp")
	cfg.CollectPaths = collectPaths
	cfg.root = root

	payload, err := NewRunner(cfg).Run(context.Background())
	if err != nil {
		t.Fatal(err)
	}

	return payload
}

func macTestPURLs(payload *ScanPayload) []string {
	purls := make([]string, 0, payload.PackageCount)
	for _, component := range payload.SBOM.Components {
		purls = append(purls, component.PURL)
	}
	slices.Sort(purls)

	return purls
}

func TestRunnerReportsMacOSHomebrewAndApplications(t *testing.T) {
	t.Parallel()

	payload := runMacTestScan(t, macTestRoot(t), false)
	if payload.CoverageState != coverageComplete {
		t.Fatalf("coverage = %q, diagnostics = %+v", payload.CoverageState, payload.Diagnostics)
	}

	want := []string{
		"pkg:brew/starforge%403@3.5.0",
		"pkg:macapps/com.example.comet@42",
		"pkg:macapps/com.example.nebula@0.9",
		"pkg:macapps/com.example.orbit@7.1",
		"pkg:macos/apple/macos@99.4",
	}
	if got := macTestPURLs(payload); !slices.Equal(got, want) {
		t.Fatalf("packages = %q, want %q", got, want)
	}
	if payload.OS.ID != "macos" || payload.OS.VersionID != "99.4" {
		t.Fatalf("os = %+v", payload.OS)
	}
}

func TestRunnerReportsUserFoldersOnlyWhenPathsAreCollected(t *testing.T) {
	t.Parallel()

	root := macTestRoot(t)
	// An unreadable application must not put its folder into an error message.
	writeMacTestFile(t, root, "/Users/"+macTestUser+"/Applications/Broken.app/Contents/Info.plist", "not a property list")

	for _, collectPaths := range []bool{false, true} {
		encoded, err := json.Marshal(runMacTestScan(t, root, collectPaths))
		if err != nil {
			t.Fatal(err)
		}
		if got := strings.Contains(string(encoded), macTestUser); got != collectPaths {
			t.Errorf("collect paths = %t: payload names the user's folder = %t", collectPaths, got)
		}
	}
}

func TestRunnerKeepsTheScanWhenAnApplicationCannotBeRead(t *testing.T) {
	t.Parallel()

	root := macTestRoot(t)
	// The agent runs as root and would wait forever for a writer.
	pipe := filepath.Join(root, "Users", macTestUser, "Applications", "Pipe.app", "Contents", "Info.plist")
	if err := os.MkdirAll(filepath.Dir(pipe), 0700); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(pipe, 0600); err != nil {
		t.Fatal(err)
	}
	writeMacTestFile(t, root, "/Applications/Nameless.app/Contents/Info.plist", macTestPropertyList("CFBundleName", "Nameless"))
	writeMacTestFile(t, root, "/Applications/Endless.app/Contents/Info.plist",
		macTestApplication("com.example.endless", strings.Repeat("9", 4096)))

	payload := runMacTestScan(t, root, false)
	if payload.CoverageState != coverageComplete || payload.PackageCount != 5 {
		t.Fatalf("coverage = %q, packages = %d", payload.CoverageState, payload.PackageCount)
	}
	for _, diagnostic := range payload.Diagnostics {
		if diagnostic.Name == PackageSourceApplications && diagnostic.Reason != "3 applications or folders could not be read" {
			t.Fatalf("reason = %q", diagnostic.Reason)
		}
	}
}

func TestRunnerKeepsTheOtherFormulasWhenOneCannotBeRead(t *testing.T) {
	t.Parallel()

	if os.Geteuid() == 0 {
		t.Skip("root can read every folder")
	}
	root := macTestRoot(t)
	closed := filepath.Join(root, "opt/homebrew/Cellar/example-closed")
	if err := os.Mkdir(closed, 0); err != nil {
		t.Fatal(err)
	}

	payload := runMacTestScan(t, root, false)
	if payload.CoverageState != coverageComplete || !slices.Contains(macTestPURLs(payload), "pkg:brew/starforge%403@3.5.0") {
		t.Fatalf("coverage = %q, diagnostics = %+v", payload.CoverageState, payload.Diagnostics)
	}
	if !slices.ContainsFunc(payload.Diagnostics, func(diagnostic SourceSummary) bool {
		return diagnostic.Name == PackageSourceHomebrew && diagnostic.Reason == "1 formulas could not be read"
	}) {
		t.Fatalf("diagnostics = %+v", payload.Diagnostics)
	}
}

// The Cellar belongs to a user, and core must be able to store every name in it.
func TestRunnerLeavesOutFormulasWithANameThatNoPackageHas(t *testing.T) {
	t.Parallel()

	root := macTestRoot(t)
	for _, folder := range []string{"example-bell/1.0\a", "example\tTab/1.0", "example-empty/_1"} {
		if err := os.MkdirAll(filepath.Join(root, "opt/homebrew/Cellar", folder), 0700); err != nil {
			t.Fatal(err)
		}
	}

	payload := runMacTestScan(t, root, false)
	formulas := slices.DeleteFunc(macTestPURLs(payload), func(purl string) bool { return !strings.HasPrefix(purl, "pkg:brew/") })
	if want := []string{"pkg:brew/starforge%403@3.5.0"}; !slices.Equal(formulas, want) {
		t.Fatalf("formulas = %q, want %q", formulas, want)
	}
	if !slices.ContainsFunc(payload.Diagnostics, func(diagnostic SourceSummary) bool {
		return diagnostic.Name == PackageSourceHomebrew && diagnostic.Reason == "3 formulas could not be read"
	}) {
		t.Fatalf("diagnostics = %+v", payload.Diagnostics)
	}
}

func TestPropertyListOutputStopsACommandThatPrintsTooMuch(t *testing.T) {
	t.Parallel()

	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()

	data, err := propertyListOutput(exec.CommandContext(ctx, "sh", "-c", "printf list"))
	if err != nil || string(data) != "list" {
		t.Fatalf("small output = %q, err = %v", data, err)
	}

	_, err = propertyListOutput(exec.CommandContext(ctx, "sh", "-c", "head -c 5242880 /dev/zero; exec sleep 60"))
	if !errors.Is(err, errPropertyListTooLarge) {
		t.Fatalf("large output: err = %v", err)
	}
	if ctx.Err() != nil {
		t.Fatal("the command was not stopped")
	}
}

func TestRunnerReportsAMacWithoutHomebrewOrApplications(t *testing.T) {
	t.Parallel()

	root := t.TempDir()
	writeMacTestFile(t, root, macOSVersionPath, macTestPropertyList("ProductVersion", "99.4"))

	payload := runMacTestScan(t, root, false)
	if payload.CoverageState != coverageComplete || payload.PackageCount != 1 {
		t.Fatalf("coverage = %q, packages = %d, diagnostics = %+v", payload.CoverageState, payload.PackageCount, payload.Diagnostics)
	}
}
