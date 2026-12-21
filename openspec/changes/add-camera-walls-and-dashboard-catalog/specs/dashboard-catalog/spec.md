## ADDED Requirements

### Requirement: Dashboards are organised in a folder tree
The system SHALL provide a hierarchical dashboard catalog of folders of unbounded depth, and SHALL let authored dashboards and dashboard package instances be placed in any folder or at the root.
A folder SHALL have a name, a position among its siblings, an owner, a visibility and optional variables. Moving a dashboard or folder SHALL NOT change its identity, its route, or links to it.

#### Scenario: Airport operator builds a catalog
- **GIVEN** a user with dashboard edit permission
- **WHEN** they create folders Region, then Airport under it, then Terminal under that, and place camera walls and other dashboards in them
- **THEN** the dashboard hub shows that tree
- **AND** each dashboard opens at its existing route

#### Scenario: Package instances share the tree
- **WHEN** a dashboard package instance is placed in a folder
- **THEN** it is listed in that folder beside authored dashboards

### Requirement: Folder access is inherited
The system SHALL authorize access to a shared dashboard as the union of the dashboard's own grants and the grants of every ancestor folder, and SHALL reuse the existing dashboard visibility and user/group grant model rather than introduce a second one.
A private dashboard (authored or package instance) SHALL stay private regardless of its folder: folder grants MUST NOT extend access to it, and the same rule SHALL apply to folder listings, template listings, search results and subtree export.
A user SHALL NOT see a folder, or anything under it, unless some grant or visibility rule allows it. Removing a folder grant MUST take effect on the user's next request.

#### Scenario: Grant on a regional folder
- **GIVEN** a user group granted view on folder "Region West"
- **WHEN** a member opens the hub
- **THEN** they see "Region West" and every folder and dashboard under it
- **AND** they do not see sibling regions

#### Scenario: Private dashboard in a granted folder
- **GIVEN** a private dashboard package instance placed in folder "Region West"
- **AND** a user group granted view on "Region West" whose member is neither its owner nor an administrative-bypass holder
- **WHEN** the member lists the folder, searches for the dashboard, opens it, or exports the folder subtree
- **THEN** the dashboard is not listed, returned, opened or exported

#### Scenario: Grant revoked
- **WHEN** an admin removes the group's grant on "Region West"
- **THEN** the member's next hub request no longer lists it and its dashboards refuse to open

### Requirement: Folder variables are inherited
The system SHALL resolve a dashboard's variables from its own variables overlaid by those of its folder chain, where a nearer folder's value wins over a farther one.

#### Scenario: Nested sites
- **GIVEN** folder "ORD" sets `site` to the ORD device group and child folder "T1" sets `terminal` to `T1`
- **WHEN** a dashboard in "T1" renders a panel querying `$site` and `$terminal`
- **THEN** the query runs with both values

### Requirement: Folder templates render per folder
The system SHALL let a dashboard be marked as a folder template, SHALL list a template at every descendant folder to users who may view the template, and SHALL render a template opened at a folder with that folder's resolved variables without copying the dashboard.
Editing a template SHALL change it at every folder. Before saving a template, the editor SHALL preview what its queries resolve to at a folder the user picks.

#### Scenario: One gate wall for every gate
- **GIVEN** a "Gate wall" template at the root whose camera panel queries `in:cameras group:$gate`
- **AND** 300 gate folders each setting `gate`
- **WHEN** a user opens "Gate wall" in gate folder B12
- **THEN** the wall shows B12's cameras
- **AND** no per-gate copy of the dashboard exists

### Requirement: The catalog scales without loading the whole tree
The dashboard hub SHALL load one folder level at a time and SHALL provide search across every dashboard and folder the user can see, returning results with their folder path, paged.

#### Scenario: Large catalog
- **GIVEN** a catalog with thousands of dashboards in hundreds of folders
- **WHEN** a user opens the hub and searches "B12"
- **THEN** the hub lists matching folders and dashboards with their paths
- **AND** the initial page load did not fetch the full tree

### Requirement: Folder trees import and export
The system SHALL export a folder subtree, including folder variables, template flags and the definitions of the authored dashboards in it that the exporting user may view (private dashboards of other users excluded), to a portable document, and SHALL import such a document without overwriting existing folders or dashboards.

#### Scenario: Generate a catalog from a site list
- **GIVEN** a document describing 40 airports, their terminals and their gates as folders with variables
- **WHEN** an admin imports it
- **THEN** the folders are created with their variables
- **AND** re-importing the same document changes nothing
