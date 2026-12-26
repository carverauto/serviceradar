package main

import (
	"bytes"
	"fmt"
	"strings"
	"text/template"
)

// serviceName must match go/cmd/agent's Windows service name.
const serviceName = "ServiceRadarAgent"

type wxsValues struct{ MSIVersion, UpgradeCode, AgentPath, SrctlPath, ConfigPath string }

// The service is installed to start automatically but a fresh install does not
// start it: the default config names a placeholder gateway and certificates, so
// the operator configures it first. A major upgrade stops and removes the old
// service, so the StartAfterUpgrade component, installed only when an upgrade
// is detected, starts the new one again. Restart-on-failure uses the Util
// extension's ServiceConfig: the core ServiceConfigFailureActions element made
// installs fail with Error 1939 on the hosted Windows runner. The config
// component is NeverOverwrite and
// Permanent, so upgrades and uninstall keep the operator's configuration.
//
// Only SYSTEM and Administrators may access the data folder. PermissionEx covers
// a folder the installer creates. RestrictDataFolder runs the installed agent to
// apply the same access to a folder that already exists and to everything in it,
// before any service starts. Its argument must match go/cmd/agent. The entries in
// PermissionEx are in the order of startedDescriptor in go/pkg/winacl, so the
// folder counts as unfinished until RestrictDataFolder succeeds.
var wxsTemplate = template.Must(template.New("agent.wxs").Parse(`<?xml version="1.0" encoding="utf-8"?>
<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs" xmlns:util="http://wixtoolset.org/schemas/v4/wxs/util">
  <Package Name="ServiceRadar Agent" Manufacturer="Carver Automation" Version="{{.MSIVersion}}" UpgradeCode="{{.UpgradeCode}}" Scope="perMachine">
    <MajorUpgrade AllowSameVersionUpgrades="yes" DowngradeErrorMessage="A newer version of [ProductName] is already installed." />
    <MediaTemplate EmbedCab="yes" />
    <Feature Id="Main">
      <ComponentGroupRef Id="AgentComponents" />
    </Feature>
    <CustomAction Id="RestrictDataFolder" FileRef="AgentExe" ExeCommand="--restrict-data-dir" Execute="deferred" Impersonate="no" Return="check" />
    <InstallExecuteSequence>
      <Custom Action="RestrictDataFolder" After="InstallFiles" Condition="NOT REMOVE" />
    </InstallExecuteSequence>
  </Package>

  <Fragment>
    <StandardDirectory Id="ProgramFiles64Folder">
      <Directory Id="INSTALLFOLDER" Name="ServiceRadar" />
    </StandardDirectory>
    <StandardDirectory Id="CommonAppDataFolder">
      <Directory Id="DATAFOLDER" Name="ServiceRadar">
        <Directory Id="CONFIGFOLDER" Name="config" />
        <Directory Id="STATEDATAFOLDER" Name="data">
          <Directory Id="RUNTIMEDATAFOLDER" Name="agent" />
        </Directory>
      </Directory>
    </StandardDirectory>
  </Fragment>

  <Fragment>
    <ComponentGroup Id="AgentComponents">
      <Component Directory="INSTALLFOLDER">
        <File Id="AgentExe" Source="{{.AgentPath}}" Name="serviceradar-agent.exe" KeyPath="yes" />
        <ServiceInstall Name="` + serviceName + `" DisplayName="ServiceRadar Agent" Description="Collects monitoring data and pushes it to the ServiceRadar gateway." Type="ownProcess" Start="auto" ErrorControl="normal" Account="LocalSystem" Arguments="--config &quot;[CONFIGFOLDER]agent.json&quot;">
          <util:ServiceConfig FirstFailureActionType="restart" SecondFailureActionType="restart" ThirdFailureActionType="restart" RestartServiceDelayInSeconds="10" ResetPeriodInDays="1" />
        </ServiceInstall>
        <ServiceControl Id="StopAndRemove" Name="` + serviceName + `" Stop="both" Remove="uninstall" Wait="yes" />
      </Component>
      <Component Id="Srctl" Directory="INSTALLFOLDER">
        <File Id="SrctlExe" Source="{{.SrctlPath}}" Name="srctl.exe" KeyPath="yes" />
        <Environment Id="SrctlOnPath" Name="PATH" Value="[INSTALLFOLDER]" Action="set" Part="last" System="yes" Permanent="no" />
      </Component>
      <Component Id="StartAfterUpgrade" Directory="INSTALLFOLDER" Condition="WIX_UPGRADE_DETECTED">
        <RegistryValue Root="HKLM" Key="Software\ServiceRadar\Agent" Name="StartAfterUpgrade" Type="integer" Value="1" KeyPath="yes" />
        <ServiceControl Id="StartAfterUpgrade" Name="` + serviceName + `" Start="install" Wait="no" />
      </Component>
      <Component Id="AgentDataDir" Directory="DATAFOLDER" Permanent="yes">
        <CreateFolder>
          <PermissionEx Id="DataFolderAccess" Sddl="D:PAI(A;OICI;FA;;;BA)(A;OICI;FA;;;SY)" />
        </CreateFolder>
        <RegistryValue Root="HKLM" Key="Software\ServiceRadar\Agent" Name="DataDir" Type="integer" Value="1" KeyPath="yes" />
      </Component>
      <Component Directory="CONFIGFOLDER" NeverOverwrite="yes" Permanent="yes">
        <File Id="AgentConfig" Source="{{.ConfigPath}}" Name="agent.json" KeyPath="yes" />
      </Component>
      <Component Id="AgentRuntimeDir" Directory="RUNTIMEDATAFOLDER" Permanent="yes">
        <CreateFolder />
        <RegistryValue Root="HKLM" Key="Software\ServiceRadar\Agent" Name="RuntimeDir" Type="integer" Value="1" KeyPath="yes" />
      </Component>
    </ComponentGroup>
  </Fragment>
</Wix>
`))

func renderWXS(v wxsValues) ([]byte, error) {
	for _, value := range []string{v.MSIVersion, v.UpgradeCode, v.AgentPath, v.SrctlPath, v.ConfigPath} {
		if value == "" || strings.ContainsAny(value, "\"&<>'\r\n") {
			return nil, fmt.Errorf("%w: WiX template value %q is empty or needs escaping", errInvalidPackage, value)
		}
	}

	var buf bytes.Buffer
	if err := wxsTemplate.Execute(&buf, v); err != nil {
		return nil, err
	}

	return buf.Bytes(), nil
}
