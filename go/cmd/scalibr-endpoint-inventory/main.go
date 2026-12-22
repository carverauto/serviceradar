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
	"context"
	"flag"
	"fmt"
	"os"

	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
	"github.com/carverauto/serviceradar/go/pkg/scalibrinventory"
)

const defaultConfigPath = "/etc/serviceradar/scalibr-endpoint-inventory.json"

func main() {
	configPath := flag.String("config", defaultConfigPath, "path to ScaLibr endpoint inventory config")
	applicationScan := flag.Bool(scalibrinventory.ApplicationScanFlag, false,
		"do only the search for application libraries; the scanner starts itself with this flag")
	flag.Parse()

	ctx := context.Background()
	scan := func() error { return run(ctx, *configPath) }
	if *applicationScan {
		scan = func() error { return scalibrinventory.ServeApplicationScan(ctx, os.Stdin, os.Stdout) }
	}

	if err := scan(); err != nil {
		fmt.Fprintf(os.Stderr, "serviceradar-scalibr-endpoint-inventory: %v\n", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, configPath string) error {
	cfg, err := scalibrinventory.LoadConfig(configPath)
	if err != nil {
		return err
	}

	runner := scalibrinventory.NewRunner(cfg)
	payload, err := runner.Run(ctx)
	if err != nil {
		return err
	}

	if err := endpointinventory.WriteSpool(cfg.Config, payload); err != nil {
		return err
	}

	if scalibrinventory.IsScanFailed(payload) {
		return scalibrinventory.ScanFailedError()
	}

	return nil
}
