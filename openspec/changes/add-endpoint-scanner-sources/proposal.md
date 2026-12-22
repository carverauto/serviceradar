# Change: Read application libraries, kernels, macOS and Windows

## Why

The endpoint inventory lists only what the package databases of a Linux host
contain. The libraries of installed applications, the kernel that is running, and
all software of macOS and Windows hosts are missing.

## What Changes

- The scanner add-on can report the libraries of installed applications (Python,
  Node.js, Java, Go, Rust, Ruby, .NET, PHP, Erlang, Elixir, Haskell, Julia and
  R). This is off by default.
- The readers for lock files and manifests of source checkouts (Python, Node.js,
  Java, Go, Rust, Ruby, .NET, Haskell, R and Dart) run only when
  `scalibr_plugins` names them.
- The search for libraries runs in a process of its own, with its own time and
  memory limits. The packages of the operating system are reported whatever
  happens to it.
- The scanner add-on marks the packages that contain a kernel image, reports
  kernels that no package installed, and reports the running kernel with every
  report.
- For a Proxmox VE kernel, the package URL also has the qualifier `ubuntu_kernel`
  with the version of the Ubuntu kernel that it is built from.
- The agent itself reports the version of macOS, Homebrew formulas and
  applications on a Mac, and the version of Windows on a Windows host.
- Core stores the running kernel with the current scan of the host.

## Impact

- Affected specs: `endpoint-software-inventory`
- Affected code: `go/pkg/scalibrinventory`, `go/pkg/endpointinventory`,
  `go/pkg/agent`, `addons/scalibr-endpoint-inventory`,
  `ServiceRadar.Inventory.EndpointInventoryIngestor`
- No database migration. The record format does not change.
- The first scan after the update is a full one, because the package set hash of
  hosts with a kernel package changes.
