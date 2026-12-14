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

package scalibrinventory

import (
	"fmt"
	"maps"
	"slices"
	"strings"

	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
	cpb "github.com/google/osv-scalibr/binary/proto/config_go_proto"
	scalibrfilesystem "github.com/google/osv-scalibr/extractor/filesystem"
	"github.com/google/osv-scalibr/extractor/filesystem/language/dart/pubspec"
	"github.com/google/osv-scalibr/extractor/filesystem/language/dotnet/depsjson"
	"github.com/google/osv-scalibr/extractor/filesystem/language/dotnet/packagesconfig"
	"github.com/google/osv-scalibr/extractor/filesystem/language/dotnet/packageslockjson"
	"github.com/google/osv-scalibr/extractor/filesystem/language/elixir/mixlock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/erlang/rebarlock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/golang/gobinary"
	"github.com/google/osv-scalibr/extractor/filesystem/language/golang/gomod"
	"github.com/google/osv-scalibr/extractor/filesystem/language/haskell/cabalconf"
	"github.com/google/osv-scalibr/extractor/filesystem/language/haskell/stacklock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/java/archive"
	"github.com/google/osv-scalibr/extractor/filesystem/language/java/gradlelockfile"
	"github.com/google/osv-scalibr/extractor/filesystem/language/java/pomxml"
	"github.com/google/osv-scalibr/extractor/filesystem/language/javascript/bunlock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/javascript/electronasar"
	"github.com/google/osv-scalibr/extractor/filesystem/language/javascript/packagejson"
	"github.com/google/osv-scalibr/extractor/filesystem/language/javascript/packagelockjson"
	"github.com/google/osv-scalibr/extractor/filesystem/language/javascript/pnpmlock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/javascript/yarnlock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/julia/manifesttoml"
	"github.com/google/osv-scalibr/extractor/filesystem/language/php/composerlock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/python/pdmlock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/python/pipfilelock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/python/poetrylock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/python/requirements"
	"github.com/google/osv-scalibr/extractor/filesystem/language/python/uvlock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/python/wheelegg"
	"github.com/google/osv-scalibr/extractor/filesystem/language/r/renvlock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/r/rpkg"
	"github.com/google/osv-scalibr/extractor/filesystem/language/ruby/gemfilelock"
	"github.com/google/osv-scalibr/extractor/filesystem/language/ruby/gemspec"
	"github.com/google/osv-scalibr/extractor/filesystem/language/rust/cargoauditable"
	"github.com/google/osv-scalibr/extractor/filesystem/language/rust/cargolock"
	"github.com/google/osv-scalibr/extractor/filesystem/misc/vscodeextensions"
	"github.com/google/osv-scalibr/extractor/filesystem/os/apk"
	"github.com/google/osv-scalibr/extractor/filesystem/os/dpkg"
	"github.com/google/osv-scalibr/extractor/filesystem/os/rpm"
)

type newReader func(*cpb.PluginConfig) (scalibrfilesystem.Extractor, error)

// systemReaders read the package databases of the operating system.
func systemReaders() map[string]newReader {
	return map[string]newReader{
		dpkg.Name: dpkg.New,
		rpm.Name:  rpm.New,
		apk.Name:  apk.New,
	}
}

// isSystemPackage tells the packages of the operating system, its kernel
// included, from application libraries.
func isSystemPackage(pkg endpointinventory.Package) bool {
	return slices.Contains([]string{"dpkg", "rpm", "apk", kernelPURLType}, pkg.Manager)
}

// installedSoftwareReaders find libraries that are installed or deployed on the
// host. The lock files among them belong to ecosystems that leave no other
// record of a deployment.
func installedSoftwareReaders() map[string]newReader {
	return map[string]newReader{
		archive.Name:          archive.New,
		cabalconf.Name:        cabalconf.New,
		cargoauditable.Name:   cargoauditable.New,
		composerlock.Name:     composerlock.New,
		depsjson.Name:         depsjson.New,
		electronasar.Name:     electronasar.New,
		gemspec.Name:          gemspec.New,
		gobinary.Name:         gobinary.New,
		manifesttoml.Name:     manifesttoml.New,
		mixlock.Name:          mixlock.New,
		packagejson.Name:      packagejson.New,
		rebarlock.Name:        rebarlock.New,
		rpkg.Name:             rpkg.New,
		vscodeextensions.Name: vscodeextensions.New,
		wheelegg.Name:         wheelegg.New,
	}
}

// projectFileReaders read what a source checkout asks for, which need not be
// installed. They run only when the configuration names them.
func projectFileReaders() map[string]newReader {
	return map[string]newReader{
		bunlock.Name:          bunlock.New,
		cargolock.Name:        cargolock.New,
		gemfilelock.Name:      gemfilelock.New,
		gomod.Name:            gomod.New,
		gradlelockfile.Name:   gradlelockfile.New,
		packagelockjson.Name:  packagelockjson.New,
		packagesconfig.Name:   packagesconfig.New,
		packageslockjson.Name: packageslockjson.New,
		pdmlock.Name:          pdmlock.New,
		pipfilelock.Name:      pipfilelock.New,
		pnpmlock.Name:         pnpmlock.New,
		poetrylock.Name:       poetrylock.New,
		pomxml.Name:           pomxml.New,
		pubspec.Name:          pubspec.New,
		renvlock.Name:         renvlock.New,
		requirements.Name:     requirements.New,
		stacklock.Name:        stacklock.New,
		uvlock.Name:           uvlock.New,
		yarnlock.Name:         yarnlock.New,
	}
}

// selectedReaders returns the names of the readers that the configuration
// selects, for the package databases of the operating system and for application
// libraries.
func selectedReaders(cfg Config) (system, applications []string, err error) {
	databases, installed, projects := systemReaders(), installedSoftwareReaders(), projectFileReaders()

	for _, configured := range cfg.ScaLibrPlugins {
		name := strings.TrimSpace(configured)
		switch {
		case name == "" || name == "os":
			system = slices.AppendSeq(system, maps.Keys(databases))
		case databases[name] != nil:
			system = append(system, name)
		case installed[name] != nil || projects[name] != nil:
			applications = append(applications, name)
		default:
			return nil, nil, fmt.Errorf("%w: %q", errUnsupportedScaLibrPlugin, name)
		}
	}
	if cfg.ApplicationPackages {
		applications = slices.AppendSeq(applications, maps.Keys(installed))
	}
	slices.Sort(system)
	slices.Sort(applications)

	return slices.Compact(system), slices.Compact(applications), nil
}

func buildReaders(names []string) ([]scalibrfilesystem.Extractor, error) {
	cfg := &cpb.PluginConfig{PluginSpecific: []*cpb.PluginSpecificConfig{{
		Config: &cpb.PluginSpecificConfig_JavaArchive{JavaArchive: &cpb.JavaArchiveConfig{
			MaxOpenedBytes: applicationMaxArchiveBytes,
			HashJars:       new(bool),
		}},
	}}}

	extractors := make([]scalibrfilesystem.Extractor, 0, len(names))
	for _, known := range []map[string]newReader{systemReaders(), installedSoftwareReaders(), projectFileReaders()} {
		for _, name := range names {
			if create := known[name]; create != nil {
				extractor, err := create(cfg)
				if err != nil {
					return nil, fmt.Errorf("create reader %q: %w", name, err)
				}
				extractors = append(extractors, extractor)
			}
		}
	}

	return extractors, nil
}
