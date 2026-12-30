# Contributing to ServiceRadar

Thanks for taking the time to contribute to ServiceRadar. This guide covers how
to get the project running locally, the workflow and tooling we use for
proposals and pull requests, and how to report bugs or security issues.

## Table of Contents

- [Getting Started](#getting-started)
- [Development Workflow and Tooling](#development-workflow-and-tooling)
  - [1. Plan in a GitHub Issue](#1-plan-in-a-github-issue)
  - [2. Create or Update an OpenSpec Proposal](#2-create-or-update-an-openspec-proposal)
  - [3. Validate PRs with no-mistakes](#3-validate-prs-with-no-mistakes)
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

### 3. Validate PRs with `no-mistakes`

Substantive pull requests should run through
[`no-mistakes`](https://github.com/kunchenguid/no-mistakes) before they are sent
for maintainer review. `no-mistakes` automates pre-review checks, tests,
documentation updates, linting, pushing, PR creation, and CI monitoring so
issues are caught before review begins.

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
  written. A project with `deps/styler` uses `mix format` on those files.
  Otherwise the hook runs `bazel run --config=remote //elixir/<project>:format`,
  the hermetic formatter Elixir Quality prints on failure, so a checkout does
  not need `mix deps.get`. If `.bazelrc.remote` is missing, the hook links it
  from `${SERVICERADAR_BAZELRC_DIR:-$HOME/src/serviceradar}` (and
  `.bazelrc.local` when that clone has one). `SERVICERADAR_SKIP_ELIXIR_FORMAT=1`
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
