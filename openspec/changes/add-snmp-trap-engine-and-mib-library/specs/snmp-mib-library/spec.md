## ADDED Requirements

### Requirement: MIB source collection
MIB sources SHALL be kept in the public repository `carverauto/serviceradar-mibs` with a manifest that records the origin, revision, digest and notice class of every file. ServiceRadar SHALL pin a release of that repository by digest.

#### Scenario: Unlisted or changed file
- **WHEN** a file is absent from the manifest or its digest differs
- **THEN** the repository's check fails and names the file

#### Scenario: Pinned release changes
- **WHEN** the downloaded release does not match the pinned digest
- **THEN** the ServiceRadar build fails

### Requirement: One compiler and catalog format
One compiler SHALL produce the MIB catalog for releases and for operator uploads. The same sources SHALL produce the same bytes in any file order. Every compile SHALL run in a separate process with memory, time, stack and output limits.

#### Scenario: Repeatable build
- **WHEN** the same sources are compiled twice in a different file order
- **THEN** both catalogs have the same digest

#### Scenario: Two packs reuse a module name
- **WHEN** two packs contain different modules named `SYSTEM-MIB`
- **THEN** each pack's imports resolve against its own copy and the objects of both are in the catalog

#### Scenario: Several names for one OID
- **WHEN** several modules name one OID
- **THEN** the name is chosen in this order: operator module, standard module, the pack that declares the enterprise number, other packs in manifest order, newest revision
- **AND** the other names are listed in the conflict report

### Requirement: Nothing fails to load silently
The compiler SHALL report every file that contributes no objects, every import that cannot be resolved, every object without an OID and every name defined more than once in a module, with the file, line and reason. One bad module SHALL NOT prevent the others from loading.

#### Scenario: Typing error in a module
- **WHEN** a module contains a stray token between two definitions
- **THEN** the definitions after it are still loaded and the report names the line

#### Scenario: File is not recognised
- **WHEN** an uploaded file holds no module that the compiler accepts
- **THEN** the UI says that nothing was loaded from it and why

### Requirement: Preloaded catalog
Every trap daemon, core and web image and every trap daemon package SHALL contain the compiled catalog of the pinned release, covering all of its packs, the enterprise number registry and the shipped severities. Translation SHALL work with no network access and no configuration.

#### Scenario: Disconnected installation
- **WHEN** a new installation without internet access receives a vendor trap that is defined in the pinned release
- **THEN** the trap is stored and shown with its name

#### Scenario: Pack missing from the build
- **WHEN** the catalog lacks a pack listed in the pinned release
- **THEN** the build fails and names the pack

### Requirement: Operator MIB uploads
An authorised operator SHALL be able to upload single MIB files and archives in the UI and activate them without restarting a component. The UI SHALL list every loaded module with its source, revision and status, and SHALL let the operator replace or remove an uploaded module. Uploads SHALL be bounded and audited.

#### Scenario: Import of a shipped module
- **WHEN** an uploaded module imports a module that ServiceRadar ships
- **THEN** the import resolves without a second upload

#### Scenario: Missing import
- **WHEN** an uploaded module imports a module that is not loaded
- **THEN** the UI names the missing module before activation

#### Scenario: Redefined object
- **WHEN** an uploaded module changes the name of an existing OID
- **THEN** the UI lists the conflict and the operator confirms it before activation

#### Scenario: Remove an uploaded module
- **WHEN** an operator removes a module that they uploaded
- **THEN** the UI lists the modules that depend on it, and after confirmation the catalog is rebuilt without it
- **AND** other uploads and shipped modules are unchanged

#### Scenario: Hostile input
- **WHEN** an upload exceeds a compiler resource limit on file size, module count, name length, repeated names or OIDs, memory, CPU time, stack or output size
- **THEN** it is refused with the limit that was exceeded, and core stays available

### Requirement: Catalog distribution
The shipped catalog SHALL be part of the trap daemon, core and web images and SHALL NOT be stored in NATS by default. Core SHALL publish only the operator layer, uploaded modules and severities, as an immutable object named by its digest, within a size limit per version, and the bucket SHALL keep the current and the previous version. Each trap daemon SHALL load the shipped hot file and the operator layer, SHALL look the operator layer up first, and SHALL verify a new file completely before replacing the active one between batches. Each record SHALL carry the digests of the files that translated it.

#### Scenario: Operator layer too large
- **WHEN** an upload would make the operator layer larger than its size limit
- **THEN** the upload page refuses it and names the limit

#### Scenario: Corrupt catalog
- **WHEN** a downloaded catalog does not match its digest or cannot be read
- **THEN** the daemon keeps its current catalog and reports the failure

#### Scenario: Start while disconnected
- **WHEN** a daemon starts without a broker connection
- **THEN** it uses the catalog it last activated if that file is still valid, and otherwise the one it was shipped with

#### Scenario: Roll back
- **WHEN** an operator selects the previous operator layer
- **THEN** every connected daemon activates it and reports its digest

### Requirement: Catalog updates from the public repository
Core SHALL be able to update the shipped catalog between releases from a signed index published by `carverauto/serviceradar-mibs`, and SHALL accept the same signed files as an offline upload. Core SHALL use an update at once. Trap daemons SHALL receive an update through NATS only in profiles that reserve room for it, `small` and larger; in `tenant-2g` and `compact` they SHALL receive it with the next image, and the update page SHALL say so. Operator uploads and severities SHALL be kept across updates.

#### Scenario: Update available
- **WHEN** a newer signed index is found
- **THEN** core downloads the changed files and uses them at once, with the operator layer still looked up first

#### Scenario: Update in a small profile
- **WHEN** an update is activated on a `tenant-2g` or `compact` installation
- **THEN** trap daemons keep their shipped catalog, rows are translated further when read, and the update page says that trap daemons get it with the next image

#### Scenario: Invalid signature
- **WHEN** an index is unsigned, altered or older than the active one
- **THEN** core refuses it and the active catalog does not change

#### Scenario: Host is not reachable
- **WHEN** the egress proxy refuses the download host
- **THEN** the UI names the host that must be allowed and offers the offline upload
