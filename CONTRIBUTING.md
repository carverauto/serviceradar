# Contributing to ServiceRadar

Thanks for taking the time to contribute to ServiceRadar. This guide covers how
to get the project running locally, the workflow and tooling we use for
proposals and pull requests, and how to report bugs or security issues.

## Table of Contents

- [Getting Started](#getting-started)
- [Outside Contributors: Forks, Local Builds, and Submitting Changes](#outside-contributors-forks-local-builds-and-submitting-changes)
- [Development Workflow and Tooling](#development-workflow-and-tooling)
  - [1. Plan in a GitHub Issue](#1-plan-in-a-github-issue)
  - [2. Create or Update an OpenSpec Proposal](#2-create-or-update-an-openspec-proposal)
  - [3. Validate PRs with no-mistakes (Optional)](#3-validate-prs-with-no-mistakes-optional)
  - [4. GitHub CLI, gh-axi, and axi Tools](#4-github-cli-gh-axi-and-axi-tools)
- [Local Git Hooks and Guardrails](#local-git-hooks-and-guardrails)
- [Pull Request and Data Hygiene Rules](#pull-request-and-data-hygiene-rules)
- [Reporting Bugs and Requesting Enhancements](#reporting-bugs-and-requesting-enhancements)
- [Security Vulnerabilities](#security-vulnerabilities)
- [Questions and Community](#questions-and-community)
- [Legal Notice](#legal-notice)

## Getting Started

Before opening a pull request, get ServiceRadar running in your own environment
so you can build and verify your changes end to end. Most contributors run
ServiceRadar using either Docker Compose (`docker/`) or Kubernetes with the Helm
chart (`helm/serviceradar/`).

- Product and deployment docs: <https://docs.serviceradar.cloud>
- Repository guide for coding agents and subsystem conventions: [`AGENTS.md`](AGENTS.md)
- OpenSpec workflow instructions: [`openspec/AGENTS.md`](openspec/AGENTS.md)
- External PR and CI security policy: [`docs/external-pr-policy.md`](docs/external-pr-policy.md)

## Outside Contributors: Forks, Local Builds, and Submitting Changes

`carverauto/serviceradar` restricts direct pull request creation to repository
maintainers (`pull_request_creation_policy: collaborators_only`) so untrusted
code never enters our CI runners or BuildBuddy queues. We do not add outside
contributors as repository collaborators or grant access to self-hosted runners
or maintainer machines.

### How to submit a contribution from a fork

1. **Fork and branch:** fork `carverauto/serviceradar` and create a feature
   branch from `staging` on your fork.
2. **Start with an OpenSpec proposal (for larger changes):** for new
   capabilities, breaking changes, or architecture work, push your OpenSpec
   proposal branch first so maintainers can review the design before code is
   written.
3. **Build and test locally** (see below) and ensure your commits follow
   Conventional Commits and our synthetic-data rules.
4. **Share your branch on the GitHub Issue:** comment on the relevant GitHub
   issue (or open one if none exists) with:
   - Your fork repository and branch name (for example,
     `https://github.com/<your-user>/serviceradar/tree/<your-branch>`)
   - A compare link against `staging`:
     `https://github.com/carverauto/serviceradar/compare/staging...<your-user>:<your-branch>`
   - Summary of changes and the local tests you ran.
5. **Maintainer review and import:** a maintainer reviews your diff on the
   compare link, fetches your reviewed commit SHA, cherry-picks it onto an
   internal branch on `carverauto/serviceradar` (**preserving your original Git
   commit authorship**), runs full GitHub Actions and BuildBuddy CI, and opens
   and merges the PR.

### You do not need `.bazelrc.remote` or a BuildBuddy key

`.bazelrc` uses `try-import %workspace%/.bazelrc.remote`, so that file is
optional. BuildBuddy credentials stay with core maintainers. Outside
contributors build and test locally without `--config=remote` (and without
`--config=ci`):

- **Go (`go/`):** run `go test ./...` inside `go/`, or `bazel test //go/pkg/...`
  without `--config=remote`. For Windows agent changes, cross-compile with
  `GOOS=windows go build ./...` and run unit tests on your own Windows machine
  or VM.
- **Rust (`rust/`):** run `cargo fmt --check`, `cargo clippy`, and `cargo test`
  in the touched crate (or `bazel test //rust/...` without `--config=remote`).
- **Elixir (`elixir/<app>/`):** run `mix deps.get`, `mix format --check-formatted`,
  `mix credo --strict`, and `mix test` in the touched Mix project.
- **Platform-specific CI (Windows / macOS):** if you need a hosted Windows or
  macOS runner while iterating, run a temporary `windows-latest` or `macos-15`
  workflow in **your own fork** on your own GitHub Actions minutes (keep any
  fork-only workflow out of the commits you submit for review).

### Legal / CLA

By submitting a fork branch on a GitHub issue for import, you confirm that your
commits comply with the [Legal Notice](#legal-notice) below and may be imported
and distributed under the project license.

## Development Workflow and Tooling

ServiceRadar uses a spec-driven and agent-assisted contribution workflow. If you
use a coding agent, installing the tools below before you start writing code
keeps proposals, reviews, and CI checks aligned with how maintainers work.

### 1. Plan in a GitHub Issue

Start by searching [GitHub Issues](https://github.com/carverauto/serviceradar/issues)
to see if your feature or bug fix already has an open thread.

For new features or larger changes, open a GitHub issue first and lay out the
requirements clearly. One workflow that works well is drafting a Markdown PRD
(Product Requirements Document) in a planning tool such as
[Google AI Studio](https://aistudio.google.com) and pasting it into the GitHub
issue. Having the requirements in an issue gives maintainers and coding agents a
single reference point before implementation begins.

### 2. Create or Update an OpenSpec Proposal

We use [OpenSpec](https://github.com/Fission-AI/OpenSpec) to document new
capabilities, breaking changes, and architectural updates under `openspec/`.

1. Install OpenSpec in your local environment. Installing it sets up the skills
   your coding agent needs to work with proposals and specs.
2. **Do not run `openspec init` in this repository.** OpenSpec is already
   configured in the repo under `openspec/`.
3. Check whether a proposal already exists for the area you are touching
   (`openspec list` and `openspec spec list --long`), then create a new proposal
   or update the existing one before writing implementation code.
4. If you are using a coding agent, point it directly at your GitHub issue, for
   example:
   > "Let's create an OpenSpec proposal, or update the existing proposal, for
   > GitHub issue #1234."
5. Validate your proposal with `openspec validate <change-id> --strict` before
   starting implementation.

### 3. Validate PRs with `no-mistakes` (Optional)

Maintainers run substantive pull requests through
[`no-mistakes`](https://github.com/kunchenguid/no-mistakes) to automate
pre-review checks, tests, linting, and CI monitoring. Outside contributors do
not need `no-mistakes` -- standard local tests plus a clean fork branch shared
on the relevant GitHub issue are all that is required.

### 4. GitHub CLI, `gh-axi`, and `axi` Tools

Make sure you have a GitHub CLI installed in your environment so you and your
agent can read issues, inspect workflow runs, and open pull requests:

- Recommended for agentic workflows: [`gh-axi`](https://github.com/kunchenguid/gh-axi)
- Standard GitHub CLI: [`gh`](https://cli.github.com/)
- Related agentic coding tools: explore the rest of Kun Chen's
  [`axi`](https://github.com/kunchenguid/axi) toolset for working with coding
  agents.

## Local Git Hooks and Guardrails

For local guardrails before code reaches GitHub:

- Set the repo hooks path once with `git config core.hooksPath .githooks`
- Install `pre-commit` on your workstation
- Run `pre-commit install-hooks` from the repo root to prefetch the managed hook
  environments

This repo uses:

- `.githooks/pre-commit` to chain the repo-managed checks and the existing
  `god_view` quick checks
- `.githooks/mix-format-elixir` (from `.githooks/pre-commit`) to format staged
  `.ex`, `.exs`, and `.heex` files and re-stage them before the commit is
  written. When a Mix project has `deps/styler` installed (`mix deps.get`), the
  hook runs local `mix format` directly -- this is the recommended path for
  outside contributors. For maintainers with `.bazelrc.remote` configured, the
  hook falls back to `bazel run --config=remote //elixir/<project>:format`
  (auto-linking `.bazelrc.remote` from
  `${SERVICERADAR_BAZELRC_DIR:-$HOME/src/serviceradar}` if present) so a
  checkout does not need `mix deps.get`. `SERVICERADAR_SKIP_ELIXIR_FORMAT=1`
  skips that step.
- `.githooks/pre-push` to run a local `gitleaks` scan of commits being pushed
  when `gitleaks` or Docker is available

The authoritative merge gate remains GitHub Actions and BuildBuddy CI, and
keeping the local hooks enabled is the fastest way to catch formatting drift or
accidental secrets before they leave your machine.

## Pull Request and Data Hygiene Rules

- **Target `staging` via a feature branch and pull request.** Never push
  directly to `staging` or any protected branch. Push feature branches with an
  explicit refspec (`git push origin HEAD:refs/heads/<your-branch>`).
- **Use Conventional Commits** for commit messages and PR titles, such as
  `feat(scope): ...`, `fix(scope): ...`, or `docs(scope): ...`.
- **Keep test fixtures 100% synthetic.** Never commit packet captures, logs,
  hostnames, internal IPs, MAC addresses, serial numbers, GPS coordinates, or
  credentials taken from a live production, staging, lab, or customer
  environment. Invent all test data from scratch using reserved ranges
  (`192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`, `example.com`).
- **Keep Markdown ASCII only** in repository documentation.

## Reporting Bugs and Requesting Enhancements

Bug reports and feature requests are tracked in
[GitHub Issues](https://github.com/carverauto/serviceradar/issues).

Before opening an issue:

- Confirm you are on a recent release and check the
  [documentation](https://docs.serviceradar.cloud).
- Search [existing issues](https://github.com/carverauto/serviceradar/issues) so
  related reports stay in one thread.

For bug reports, include:

- ServiceRadar version, deployment method (Docker Compose, Kubernetes/Helm, or
  bare metal), OS, and architecture.
- Exact steps to reproduce the issue.
- Relevant logs, stack traces, and expected vs. actual behavior (scrubbed of
  secrets and private environment identifiers).

For enhancements, include the problem you are solving, expected behavior, and
any PRD or design notes you have drafted.

## Security Vulnerabilities

Do not report security vulnerabilities in public issues or pull requests. Follow
[`SECURITY.md`](SECURITY.md) and email
[security@serviceradar.cloud](mailto:security@serviceradar.cloud) with details
and reproduction steps.

## Questions and Community

If you have setup or design questions after checking the
[documentation](https://docs.serviceradar.cloud) and
[existing issues](https://github.com/carverauto/serviceradar/issues):

- Join the [ServiceRadar Discord](https://discord.gg/dq6qRcmN) to chat with
  maintainers and other contributors.
- Open a [GitHub Issue](https://github.com/carverauto/serviceradar/issues/new)
  with your environment details and what you have tried so far.

## Legal Notice

When contributing to this project, you agree that you have authored 100% of the
content (or have the necessary rights to contribute it) and that your
contribution may be provided under the project license.
