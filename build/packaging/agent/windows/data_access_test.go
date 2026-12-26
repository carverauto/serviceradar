package main

import (
	"encoding/xml"
	"regexp"
	"slices"
	"strings"
	"testing"
)

func renderedWXS(t *testing.T) *wxsNode {
	t.Helper()

	src, err := renderWXS(wxsValues{MSIVersion: "1.2.3", UpgradeCode: upgradeCodes["amd64"], AgentPath: `C:\in\a.exe`, SrctlPath: `C:\in\srctl.exe`, ConfigPath: `C:\in\agent.json`})
	if err != nil {
		t.Fatal(err)
	}

	var root wxsNode
	if err := xml.Unmarshal(src, &root); err != nil {
		t.Fatalf("rendered WiX is not XML: %v", err)
	}

	return &root
}

// The installer creates the data folder with access for SYSTEM and
// Administrators only, blocks what ProgramData would hand down, and passes the
// same access on to everything created below it.
func TestWXSCreatesDataFolderForSystemAndAdministratorsOnly(t *testing.T) {
	root := renderedWXS(t)

	var sddl string
	root.walk(nil, func(component, group *wxsNode) {
		if component.XMLName.Local != "Component" || group.attr("Id") != "AgentComponents" ||
			directoryPath(t, root, component.attr("Directory")) != "CommonAppDataFolder/ServiceRadar" {
			return
		}

		component.walk(nil, func(node, parent *wxsNode) {
			if node.XMLName.Local == "PermissionEx" && parent.XMLName.Local == "CreateFolder" {
				sddl = node.attr("Sddl")
			}
		})
	})

	control, _, _ := strings.Cut(sddl, "(")
	if !strings.HasPrefix(control, "D:P") {
		t.Errorf("the data folder must not inherit access from ProgramData: %q", sddl)
	}

	var trustees []string
	for _, entry := range regexp.MustCompile(`\(([^)]*)\)`).FindAllStringSubmatch(sddl, -1) {
		fields := strings.Split(entry[1], ";")
		if fields[0] != "A" || fields[1] != "OICI" {
			t.Errorf("entry %q must allow access and apply to files and folders below", entry[1])
		}
		trustees = append(trustees, fields[len(fields)-1])
	}
	slices.Sort(trustees)

	if !slices.Equal(trustees, []string{"BA", "SY"}) {
		t.Errorf("data folder grants access to %v, want only Administrators (BA) and SYSTEM (SY)", trustees)
	}
}

// An upgrade finds files that an older version left with inherited access. They
// must be restricted by SYSTEM, after the new agent binary is in place, and an
// install that cannot do it must fail. An uninstall has no binary left to run.
func TestWXSRestrictsExistingDataOnInstallAndUpgrade(t *testing.T) {
	root := renderedWXS(t)

	var action, scheduled *wxsNode
	root.walk(nil, func(node, parent *wxsNode) {
		if node.XMLName.Local == "CustomAction" && node.attr("ExeCommand") == "--restrict-data-dir" {
			action = node
		}
	})
	if action == nil {
		t.Fatal("no custom action restricts the existing data folder")
	}

	root.walk(nil, func(node, parent *wxsNode) {
		if node.XMLName.Local == "Custom" && parent.XMLName.Local == "InstallExecuteSequence" && node.attr("Action") == action.attr("Id") {
			scheduled = node
		}
	})
	if scheduled == nil {
		t.Fatal("the restriction is never scheduled")
	}

	if action.attr("FileRef") != "AgentExe" || action.attr("Execute") != "deferred" || action.attr("Impersonate") != "no" || action.attr("Return") != "check" {
		t.Errorf("the restriction must run the installed agent as SYSTEM and fail the install on error: %+v", action.Attrs)
	}
	if scheduled.attr("After") != "InstallFiles" || scheduled.attr("Condition") != "NOT REMOVE" {
		t.Errorf("the restriction must run after the agent is installed and not on uninstall: %+v", scheduled.Attrs)
	}
}
