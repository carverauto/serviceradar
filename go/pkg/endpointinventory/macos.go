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
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"
)

const (
	// macOS answers with a version that old programs can handle when they read
	// SystemVersion.plist. This link always leads to the real version.
	macOSVersionPath = "/System/Library/CoreServices/.SystemVersionPlatform.plist"

	macOSUsersPath      = "/Users"
	applicationsDirName = "Applications"
	applicationSuffix   = ".app"

	// maxPropertyListBytes is far above any real Info.plist. Files in a user's
	// folder are written by that user and read by the agent as root.
	maxPropertyListBytes = 4 * 1024 * 1024
)

var (
	errPropertyListInvalid  = errors.New("invalid property list")
	errMacOSVersionMissing  = errors.New("macOS version is missing")
	errApplicationNoPlist   = errors.New("application has no readable property list")
	errApplicationNoBundle  = errors.New("application has no bundle identifier")
	errApplicationNotNamed  = errors.New("application has an identifier or version that no package has")
	errPropertyListTooLarge = errors.New("property list is too large")
)

func readMacOSVersion(root string) (string, error) {
	data, err := readPropertyListFile(filepath.Join(root, macOSVersionPath))
	if err != nil {
		return "", err
	}
	values, err := parsePropertyList(data)
	if err != nil {
		return "", err
	}
	version := strings.TrimSpace(values["ProductVersion"])
	if version == "" {
		return "", errMacOSVersionMissing
	}

	return version, nil
}

func collectMacOSPackages(root string) ([]Package, error) {
	version, err := readMacOSVersion(root)
	if err != nil {
		return nil, err
	}

	return []Package{newPackage(PackageSourceMacOS, "macos", []string{"apple"}, "macos", version)}, nil
}

// collectHomebrewPackages lists the formulas in the Homebrew installations of
// Apple silicon and Intel Macs: <prefix>/Cellar/<formula>/<version>. Homebrew
// casks are applications. It also returns how many formulas could not be read.
// One that Homebrew removes during the scan must not take the others with it.
func collectHomebrewPackages(root string, collectPaths bool) ([]Package, int, string, error) {
	// Homebrew adds _1, _2 and so on when it builds the same version again.
	revision := regexp.MustCompile(`_\d+$`)
	cellars := []string{"/opt/homebrew/Cellar", "/usr/local/Cellar"}
	found := ""
	unreadable := 0
	packages := newPackageList(collectPaths)

	for _, cellar := range cellars {
		formulas, err := os.ReadDir(filepath.Join(root, cellar))
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, 0, cellar, err
		}
		found = firstNonEmpty(found, cellar)

		for _, formula := range formulas {
			if !formula.IsDir() {
				continue
			}
			versions, err := os.ReadDir(filepath.Join(root, cellar, formula.Name()))
			if err != nil {
				if !errors.Is(err, os.ErrNotExist) {
					unreadable++
				}
				continue
			}
			for _, version := range versions {
				if !version.IsDir() || strings.HasPrefix(version.Name(), ".") {
					continue
				}
				installed := revision.ReplaceAllString(version.Name(), "")
				if strings.TrimSpace(installed) == "" || !IsCoordinate(formula.Name(), installed) {
					unreadable++
					continue
				}
				packages.add(
					newPackage(PackageSourceHomebrew, "brew", nil, formula.Name(), installed),
					filepath.Join(cellar, formula.Name(), version.Name()),
				)
			}
		}
	}
	if found == "" {
		return nil, 0, cellars[0], fmt.Errorf("homebrew: %w", os.ErrNotExist)
	}

	return packages.packages, unreadable, found, nil
}

// collectApplications lists the applications in /Applications and in the
// Applications folders of the users, by bundle identifier. It also returns how
// many applications or folders could not be read. An error never names a user's
// folder, because the agent sends it to the server.
func collectApplications(ctx context.Context, root string, collectPaths bool) ([]Package, int, error) {
	packages := newPackageList(collectPaths)
	unreadable := 0

	folders := []string{"/" + applicationsDirName}
	users, err := os.ReadDir(filepath.Join(root, macOSUsersPath))
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		unreadable++
	}
	for _, user := range users {
		if user.IsDir() {
			folders = append(folders, filepath.Join(macOSUsersPath, user.Name(), applicationsDirName))
		}
	}

	for _, folder := range folders {
		// WalkDir passes on only what this function returns, and that is the
		// end of the scan.
		err := filepath.WalkDir(filepath.Join(root, folder), func(path string, entry fs.DirEntry, err error) error {
			switch {
			case ctx.Err() != nil:
				return ctx.Err()
			case err != nil:
				if !errors.Is(err, os.ErrNotExist) {
					unreadable++
				}
				return nil
			case !strings.HasSuffix(entry.Name(), applicationSuffix):
				return nil
			}

			pkg, err := readApplication(ctx, path)
			if err != nil {
				unreadable++
			} else {
				packages.add(pkg, strings.TrimPrefix(path, root))
			}
			if entry.IsDir() {
				return fs.SkipDir
			}
			return nil
		})
		if err != nil {
			return nil, unreadable, err
		}
	}

	return packages.packages, unreadable, nil
}

func readApplication(ctx context.Context, path string) (Package, error) {
	// Applications for iPhone and iPad are wrapped.
	for _, location := range []string{"Contents/Info.plist", "WrappedBundle/Info.plist"} {
		data, err := readPropertyListFile(filepath.Join(path, location))
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return Package{}, err
		}
		if strings.HasPrefix(string(data), "bplist") {
			if data, err = convertBinaryPropertyList(ctx, data); err != nil {
				return Package{}, err
			}
		}
		values, err := parsePropertyList(data)
		if err != nil {
			return Package{}, err
		}
		identifier := strings.TrimSpace(values["CFBundleIdentifier"])
		if identifier == "" {
			return Package{}, errApplicationNoBundle
		}
		version := firstNonEmpty(
			strings.TrimSpace(values["CFBundleShortVersionString"]),
			strings.TrimSpace(values["CFBundleVersion"]),
		)
		if !IsCoordinate(identifier, version) {
			return Package{}, errApplicationNotNamed
		}

		return newPackage(PackageSourceApplications, "macapps", nil, identifier, version), nil
	}

	return Package{}, errApplicationNoPlist
}

func readPropertyListFile(path string) ([]byte, error) {
	// Opening a named pipe would wait for a writer.
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer func() { _ = file.Close() }()

	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, errPropertyListInvalid
	}

	return readPropertyList(file)
}

func readPropertyList(reader io.Reader) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(reader, maxPropertyListBytes+1))
	if err != nil {
		return nil, err
	}
	if len(data) > maxPropertyListBytes {
		return nil, errPropertyListTooLarge
	}

	return data, nil
}

// convertBinaryPropertyList has macOS's own tool rewrite a binary property list
// as XML.
func convertBinaryPropertyList(ctx context.Context, data []byte) ([]byte, error) {
	cmd := exec.CommandContext(ctx, "/usr/bin/plutil", "-convert", "xml1", "-o", "-", "-")
	cmd.Stdin = strings.NewReader(string(data))

	return propertyListOutput(cmd)
}

func propertyListOutput(cmd *exec.Cmd) ([]byte, error) {
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}

	data, err := readPropertyList(stdout)
	if err != nil {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()

		return nil, err
	}
	if err := cmd.Wait(); err != nil {
		return nil, err
	}

	return data, nil
}

// parsePropertyList returns the text values of an XML property list's
// outermost dictionary.
func parsePropertyList(data []byte) (map[string]string, error) {
	var document struct {
		Dict struct {
			Values []struct {
				XMLName xml.Name
				Text    string `xml:",chardata"`
			} `xml:",any"`
		} `xml:"dict"`
	}
	if err := xml.Unmarshal(data, &document); err != nil {
		return nil, fmt.Errorf("%w: %w", errPropertyListInvalid, err)
	}

	values := make(map[string]string)
	key := ""
	for _, value := range document.Dict.Values {
		switch value.XMLName.Local {
		case "key":
			key = value.Text
		case "string":
			values[key] = value.Text
		}
	}

	return values, nil
}

// packageList holds each package once, with the places where it was found when
// these are collected.
type packageList struct {
	packages     []Package
	index        map[string]int
	collectPaths bool
}

func newPackageList(collectPaths bool) *packageList {
	return &packageList{index: make(map[string]int), collectPaths: collectPaths}
}

func (l *packageList) add(pkg Package, path string) {
	position, known := l.index[pkg.PURL]
	if !known {
		position = len(l.packages)
		l.index[pkg.PURL] = position
		l.packages = append(l.packages, pkg)
	}
	if l.collectPaths && !slices.Contains(l.packages[position].Paths, path) {
		l.packages[position].Paths = append(l.packages[position].Paths, path)
	}
}
