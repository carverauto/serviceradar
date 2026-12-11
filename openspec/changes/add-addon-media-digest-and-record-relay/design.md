# Design: media digest feed, record relay, and device access for native add-ons

## Decisions

### D1. Digests are computed in the shared relay uploader
Both native readers and Wasm streaming plugins go through the shared uploader, so it sees every
relayed access unit. Hashing happens there, inline:
1. Split the Annex B or length-prefixed payload into NAL units.
2. Keep the VCL NAL units: H.264 types 1-5, and H.265 types 0-31.
3. Hash each kept unit's bytes as received, including emulation-prevention bytes, but without
   start codes or length prefixes, in order:
   `digest = SHA-256("sr-au-v1" || codec || n || len_1 || nal_1 || ...)`.

Parameter sets, SEI, AUD and filler are excluded, because recorders may rewrite them. The cost
is a SHA-256 pass over payload slices, with no copies. Golden vectors (H.264 and H.265, Annex B
and AVCC, B-frames) live in `go/pkg/agent/testdata/media_digest/`.

### D2. Feed semantics
`StreamMediaDigests(stream MediaDigestFrame) returns (stream MediaDigestAck)`. The agent is the
client and the producer, as with `StreamMetricFeed`.
- **Frames.** Each frame carries a batch of entries: `camera_source_id`, `stream_profile_id`,
  `relay_session_id`, `pts`, `codec` and `digest`.
- **Flow control.** The agent bounds the unacked frames per add-on. On overflow it drops entries
  and sends a `gap` entry with the count per stream instead. It never blocks or slows the relay.
- **Session events.** Relay session start and stop are sent as entries too, so a consumer can
  tell a stream ending from a stream being lost.

### D3. Record relay semantics
`RelayRecords(stream RecordRelayAck) returns (stream AddonRecordFrame)`, shaped like `RelayOtlp`.
- **Durability.** The add-on owns a durable spool. The agent appends frames to its edge spool as
  `serviceradar.addon.record` v1 records, and acks cumulatively only after appending.
- **Size.** A record is at most 256 KiB.
- **Grant.** A standing grant for the `serviceradar.addon.record` package controls access.
- **Projection.** Core's projector publishes the payload bytes unmodified to
  `addons.records.<addon_id>.v1`. It adds headers for agent ID, add-on ID, add-on version and
  instance, and sets `Nats-Msg-Id`.
- **Stream.** `ADDON_RECORDS` is core-owned, with file storage, a 7-day default `max_age`, and a
  finite `max_bytes` counted in the render-time budget.

### D4. Device access
An add-on manifest field, `devices`, lists required device nodes. The agent checks each against
an allowlist: `/dev/tpmrm0` and the PC/SC socket to start. For systemd-supervised add-ons, the
agent renders `DeviceAllow=` and supplementary groups (`tss`, plus the PC/SC group). An add-on
that declares any other device is refused activation. An add-on that declares nothing gets no
devices.

Implementation details:
- The field is `requires.devices`, beside `requires.os_capabilities`: both are host requirements,
  both are stored in the package's existing `requires` map without a migration, and both reach the
  agent on `AddonAssignmentConfig` (`devices`, field 19).
- Devices are named by the path the add-on opens: `/dev/tpmrm0`, or `/run/pcscd/pcscd.comm` for
  PC/SC, which is a socket rather than a device node. The manifest schema only requires absolute
  paths; the agent owns the allowlist, so there is one copy of it. Paths are matched exactly:
  only wholly blank entries are dropped, and nothing is trimmed, so `"/dev/tpmrm0 "` is refused
  rather than granted as `/dev/tpmrm0`.
- Core rejects a package at import, before mirroring any artifact, when `requires.devices` is not
  a list of unique absolute paths; an explicit `null` is refused, unlike an omitted field. A stored package whose
  `requires.devices` or `requires.agent_capabilities` is malformed anyway (an explicit null, a
  non-list, a non-string capability, a non-blank relative path, or a path repeated once blank
  entries are dropped) is ineligible everywhere core selects
  agents: profile selection, rollout selection and config generation skip it, and only that
  assignment is withheld.
- Agents advertise the `addon_devices` capability only when the installed agent-updater accepts
  `--addon-devices`, probed separately from general systemd support: an updater that predates the
  flag still installs add-ons that declare no devices, and a device-flag refusal does not mark it
  unsupported. The probe result is cached per updater binary identity, so replacing the updater
  re-probes it, and a transient probe failure is retried rather than cached. An `addon_devices`
  capability reported by an add-on is ignored; only the probe advertises it. A package that
  declares devices implicitly requires `addon_devices`, and core reads
  that requirement through one function at profile selection, rollout selection and config
  generation, so an agent without it is never targeted. An older agent ignores field 19 and would
  run the add-on without the grant or the systemd requirement.
- The root-owned updater writes a drop-in for the unit whose processes open the devices: the
  enabled service, or for a timer add-on the bundled service the timer starts. It holds
  `DevicePolicy=closed`, one `DeviceAllow=<node> rw` per device node, and `SupplementaryGroups=`.
  Each device node also gets `BindPaths=-<node>`, so it appears inside the private `/dev` of a
  unit with `PrivateDevices=true` (as the add-on template sets); the device cgroup still confines
  access, and the leading `-` tolerates a host without the node.
  `tss` is required for the TPM, so a host without it refuses activation. The PC/SC group (`pcscd`) is added only when the
  host has it, because pcsc-lite usually authorizes clients through polkit instead. Only an
  unknown-group result means a group is absent; any other lookup failure is a retryable install
  error.
- The timer's target service is resolved once from the signed timer unit, and only when the timer
  is started immediately or granted devices; the same service is used for both.
- The agent owns the drop-in filename across the whole bundle. Every install writes it on the unit
  that opens the devices and removes it from every other bundled unit, so withdrawing a device, or
  moving a timer to another service, withdraws the former grant. When a unit of the bundle still
  carries the drop-in, the agent passes an empty `--addon-devices` even if nothing is declared. A
  drop-in the agent cannot look up (any error other than not-found) counts as present. An updater
  that predates the flag, whatever other flags it lacks, fails that install with a retryable error instead of leaving the old
  grant in place, so the same config version completes the withdrawal once the updater is
  replaced. Each changed drop-in directory is
  snapshotted and rolled back with the unit when activation fails. A running invocation of the
  former timer target finishes with the grant it started with; withdrawal takes effect at that
  unit's next start, exactly as systemd applies any drop-in change. The agent does not stop a
  running job to revoke a device.
- The agent's systemd activation record stores the normalized device list it installed, and an
  activation is current only when that list equals the assignment's. A same-version package
  replacement that changes devices is therefore reinstalled, adding or withdrawing the drop-in. A
  record written before the field existed reads as no devices, so existing installs without
  devices are not reinstalled. The record is removed before the updater runs and rewritten only
  after it succeeds, so a failed install or record write cannot leave a record that matches a
  later assignment. The permanent-failure key and the delivery backoff key include the device list
  JSON-encoded, so list boundaries are unambiguous, and the delivery key also includes supervision,
  so a corrected sidecar assignment is retried at once.
- Known limitation: core stores an agent's capabilities when it enrolls or reconnects. After the
  updater is replaced in place, core places device-bearing packages by the capabilities from the
  agent's last enrollment or reconnection, even though the agent's own probe follows the new
  updater at once.
- An add-on that declares nothing gets no device drop-in. The agent does not impose
  `DevicePolicy=closed` on units that predate this field.
- Only a systemd unit can be granted a device. An add-on with another supervision model that
  declares one is refused before its artifact is fetched.
- The updater resolves the grant, including the group lookups, before it publishes the verified
  artifact, so a refused or retried grant leaves the installed binary and units untouched. Every
  other check that can refuse the candidate (bundled units, timer target, exec paths, file
  capabilities) runs on it in its extraction directory, before it is published, and the request
  itself (resource slice, state snapshot path) is validated before the candidate is extracted, so
  the installed units never run a refused binary. Known window: a timer that fires between
  publication and the following daemon-reload runs that one invocation under the previous device
  policy; the next invocation gets the new one. Closing it would mean suspending timer starts
  during installs, which is not done here. A same-version replacement keeps the installed version directory aside until the install commits
  and restores it on any later failure (drop-in, reload, activation). The agent likewise stages
  every systemd bundle into a fresh directory, so a same-version bundle that drops a unit is not
  offered that unit again; other add-ons keep per-file publication so a registered binary never
  disappears. The agent keeps a durable per-add-on record of every systemd unit that may be
  installed: a unit is added before the updater installs it and dropped only after the updater
  confirms its removal (a unit already gone counts as removed) or refuses the install outright.
  An install of unknown outcome keeps the record. A confirmed removal, or a refused first
  install, leaves an empty record rather than none, and a present record, even an empty one, is
  authoritative and read without consulting the staged bundle. Until that record is written,
  the wider set stays tracked and the disable or refusal is retried, not acknowledged. At
  startup, before any assignment is applied, an add-on with no record that was installed before
  the record existed gets one from its current bundle, whatever it is supervised as now.
  Startup discovery runs once per process under the same lock as the in-memory unit tracking,
  whether a status report or an apply reaches it first. Startup discovery, stale-unit cleanup
  and disable all read the record; an
  add-on whose units cannot be established (an unreadable record or bundle) is held and retried,
  and blocks the configuration acknowledgement. Teardown is confirmed, after the updater runs, by
  asking systemd that each unit is inactive and checking that its unit file and drop-ins are
  gone; this also covers an older updater that ignores stop failures. A teardown that is not
  confirmed fails stale-unit cleanup or disable; a failed disable or unassignment is reported as
  a transient section failure naming the add-on, so the configuration is not acknowledged and
  the teardown is retried. Before
  the updater runs, the agent drops the activation record of the new and the previous bundle, so a
  failed install is always reinstalled rather than trusted. A
  refused reinstall of the running version keeps its running status and reports the outstanding
  apply failure until reconciliation clears it.
- Tracking the latest approved release does not authorize new device access. Automatic
  approval of a first-party build, rollout candidate selection and managed-policy recovery all
  require the release's devices to be a subset of the devices declared by the profile's current
  package, and only while that package is still approved. Approval is the record of the
  approved device set: a rebuild restaged in place is no longer approved, so it approves none of
  its own devices. A release that adds a device, or whose approved device set cannot be
  established, is treated like a capability expansion and waits for explicit approval. Declaring
  the same devices or fewer stays automatic. When a paused rollout's failed candidate is
  replaced, the failed candidate sets the version floor and the stable source package sets the
  device baseline. An operator who approves a package and manually selects it for an assignment
  has explicitly approved its devices, so manual selection is not bound by the baseline; a retry
  of a failed rollout is. Approval by add-on ID (`autoApproveAddonIds`) does not cover device
  expansion: a listed build is approved automatically only when its devices are within those of
  the newest other approved package of that add-on, and stays pending otherwise; such a pending
  build does not make the release sync again until that baseline would approve it. The review
  screen shows the requested devices beside the approval controls, and an approval applies only
  to the revision the reviewer saw: a package changed since it was displayed is refused. A
  revoked package repaired in place is approved and revoked again in one transaction, so no
  reader ever sees it approved. A manual assignment counts an agent as compatible only when it
  reports the capabilities the package requires, including `addon_devices` for a package that
  declares devices.
- A timer that names more than one `Unit=` is refused at preflight: systemd triggers only the
  first, so a later one must never receive the add-on's grants. When a timer is granted devices,
  the updater also asks systemd, after installing the units, which unit the timer starts with
  every drop-in already on the host loaded, and refuses the install permanently unless it is the
  bundled service it would grant. A timer that grants no device is not checked.
- The installed-unit record marks each unit owned (installed by the updater, or still to be
  removed) or tentative (an install of unknown outcome). The record is created, empty when
  nothing is installed, before a systemd delivery stages anything, so a bundle staged and then
  interrupted is never taken for an install that predates the record. A candidate's units are
  recorded tentative only after the updater preflight succeeds, immediately before the updater
  runs; an install that fails before then, or whose updater never starts, records nothing. A
  successful install makes its units owned; a permanent refusal puts back the record read
  before that attempt. Ownership is never inferred from a unit file being present on the host.
  An add-on staged by an agent that predates the record is migrated from its activation record:
  a unit that record names becomes owned only when the unit file installed on the host is
  byte-identical to the staged one, and any other staged unit is tentative, since its staging
  may have been interrupted before the install or another add-on may have installed the same
  name since. An activation record that cannot be read or decoded fails the migration, which
  is retried without recording anything. Only owned units
  are reported as an installed add-on and drive health, PID and circuit decisions; tentative
  units are tracked for teardown alone.
- The updater writes a `serviceradar-addon-owner` file, holding the add-on ID, in the drop-in
  directory of every unit it installs. It has no `.conf` suffix, so systemd never loads it, and
  the add-on ID is refused unless it is a single path segment free of control characters.
  The marker is published by an atomic rename. Only a complete marker naming a valid add-on ID
  establishes an owner; an incomplete one keeps the unit unresolved. Before any updater runs,
  the agent refuses an install of a unit whose marker names another add-on, or, for a unit with
  no complete marker, that another add-on's installed-unit record lists, so an updater that
  cannot transfer ownership never overwrites another add-on's unit. The refusal is retried, so a
  unit handed from one add-on to another installs once the first releases it. A unit whose marker names another add-on is excluded
  from this add-on's health, PID and circuit view.
  Teardown, on disable or of units an update no longer ships, leaves a unit whose marker names
  another add-on in place and drops it from this add-on's record, even when the record owns it.
  Otherwise it removes owned units as before, and a tentative unit only when that marker names
  the add-on. A tentative unit is dropped
  from the record only once its unit file and drop-in directory are gone and systemd reports it
  inactive (or failed); a missing file alone does not show it stopped. Any other tentative unit is unresolved: it is
  neither removed nor forgotten, it stays in the record, and the add-on reports `unresolved
  unit <name>: remove it on the host or reinstall`. A disable with an unresolved unit is not
  acknowledged; every reconcile checks again and clears the record once the unit is gone. The
  operator resolves it by removing the unit on the host if the add-on installed it (stop and
  disable it, delete the unit file and its drop-in directory, then `systemctl daemon-reload`),
  or by assigning the add-on again so a successful install takes ownership. An update that
  leaves an unresolved stale unit keeps it in the record and logs the same report. An updater
  that predates the marker needs no new flag: its units become owned once their install
  succeeds.
- The installed bundle's version directory stays root-owned and only the bundle's service
  identity may traverse it. When the services run as a non-root `User=`, its group is the
  group they run under (`Group=`, else the primary group of `User=`) with mode 0750. A service
  launched as root, with no `User=` or `User=root`, grants no group access whatever its
  `Group=`, so group members never gain execution rights to a root-launched binary outside
  the unit; a bundle with only such services stays 0700, and root services naming different
  groups do not conflict. A bundle is refused permanently before it is published when its
  non-root services run under different groups, since one directory group cannot serve them,
  or when it pairs a root-launched service with a non-root one, since granting the non-root
  group would expose the root-launched binary.
- Whole-directory (systemd) staging marks its receipt with a format version, meaning the
  directory holds exactly what the archive ships. Only systemd unit discovery requires that
  marker: a receipt without it, from an agent that overlaid a rebuild onto an existing
  directory or from per-file staging, is not trusted once, so the archive is fetched again and
  the whole directory restaged. Per-file (sidecar and ephemeral) staging never writes the
  marker and its cache ignores it, and it removes the existing receipt before its first
  in-place write and writes a new one only once staging succeeds, so an interrupted overlay
  leaves no receipt to trust. The archive is not re-read on later checks.
- An in-place rebuild under an existing package ID that declares a device the revision it
  replaces did not (or replaces a revision itself awaiting that review) is flagged for device
  review in the same update that stores its new requirements, and published only by an
  explicit approval: every assignment of that package would receive it without passing
  candidate selection again, so neither approval by add-on ID nor a tracking profile may
  approve it.
- A paused rollout whose only newer candidate is blocked, such as by a device expansion beyond
  the stable baseline, is not replaced; its own recovery continues as if no candidate existed.
- A manual single-agent assignment is accepted only for an agent the preview resolves and finds
  compatible; an unresolved agent is refused like an empty selection, and the submit control is
  disabled whenever the preview blocks the assignment.
- Known limits: an approval click racing a background reimport of the same package, and a
  concurrent catalog sync during a revoked or denied package's repair download, are not
  serialized. Both need an operator action and a reimport within the same few seconds, and the
  in-place rebuild rule above already forces review for any device expansion.
- Refusals are permanent install errors: the agent records them and does not retry until the
  assignment changes. A recorded refusal is cleared when the assignment is disabled or corrected
  to a compiled-in capability, so the agent stops reporting it.

### D5. Consumers
`addonRecords.consumers` in chart values maps NATS identities to the add-on IDs whose subjects
they may consume. The chart renders consumer-create grants on `ADDON_RECORDS`, filtered to those
subjects. With no entries, only core can read the stream.

## Risks / Trade-offs

- **Normalization mismatch with recorders.** Golden vectors pin the agent's behavior, and
  consumers validate the recorded media against them.
- **Device access widens the add-on surface.** This is limited to an allowlist and to explicit
  manifest declarations. Add-on artifacts are already signed, so the declarations can be audited.
