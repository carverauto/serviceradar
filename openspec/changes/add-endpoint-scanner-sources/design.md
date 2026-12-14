# Design

## Application libraries

**What counts.** A library counts when it is installed or deployed. Lock files and
manifests of source checkouts say what a build would ask for, so their readers run
only when the configuration names them. Lock files of PHP, Erlang and Elixir are
read, because a deployment leaves no other record.

**Distribution packages.** A library whose files belong to a package of the
distribution is left out. That package is in the inventory already.

**Isolation.** The readers parse files that any user of the host can write. They
run in a child process of the scanner with the lowest processor and disk priority.
A crash, a hang or too much memory ends only that process. The scan then reports
the packages of the operating system as complete and keeps the libraries of the
previous scan, because what the search did not reach has not been removed.

**Memory.** The list of results is small. The peak comes from the readers of
binaries, which hold the symbol tables of one file at a time, and from memory that
is free but not collected yet. The process therefore collects garbage early.

**What is not searched.** File systems of other hosts, of the kernel and of
images, container storage, snaps, snapshots and temporary folders.

**Paths.** A library without its path cannot be found on the host, so paths are
always reported. The name of a user's folder is replaced by `*` unless
`collect_paths` is on.

**Record size.** A scan is one durable record of at most 512 KiB. When the
libraries do not fit, their paths are left out first. When they still do not fit,
the search counts as incomplete. The libraries that were already known have to fit
in the same way: they lose their paths first, and are left out when that is not
enough, so that they never keep the packages of the operating system from being
reported.

## Kernels

The release of a package's kernel comes from the file list of the package and not
from its name, because every distribution names kernel packages in its own way. It
is the qualifier `kernel` of the package URL. A kernel file in `/boot` counts as
not installed by a package only when all file lists could be read.

The running kernel is not a package: it changes on a restart without a change of
any package. It is the field `running_kernel` in the metadata of every report, also
of one that says nothing changed. Core writes it into the metadata of the current
scan, but not from a full scan that is already stored and is delivered again. An
unchanged report that is delivered twice may bring back the earlier kernel until
the next regular report of the agent corrects it. An empty text means that the host
is a container.

## macOS and Windows

Add-ons do not run on these systems, so the agent reads them itself, once at the
cadence of the inventory configuration. It needs no more rights than it has.
