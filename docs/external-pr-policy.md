# External Pull Request & CI Security Policy

This runbook documents how `carverauto/serviceradar` accepts pull requests from
outside contributors without exposing repository secrets, release signing keys,
or in-cluster CI runners.

## 1. Access Model

- **Keep `pull_request_creation_policy: collaborators_only` enabled.** Outside
  contributors cannot open PRs directly against `carverauto/serviceradar`,
  preventing drive-by PRs and untrusted fork code from entering GitHub Actions
  or BuildBuddy queues.
- **Never add outside contributors as repository collaborators** (no Write,
  Maintain, or Triage role). Outside contributors work in their own fork and
  share their branch + GitHub compare link on the relevant GitHub issue.
- **Maintainer-imported contributions:** after reviewing the diff on the
  contributor's compare link, a maintainer fetches the exact reviewed commit
  SHA, cherry-picks it onto an internal feature branch (preserving the
  contributor's original Git commit authorship), and opens the PR to run full
  CI.
- **Never grant external contributors access to self-hosted runners, lab VMs,
  or cluster credentials.** For platform-specific work (such as Windows agent
  changes), contributors test on their own machine/VM or via GitHub-hosted
  runners (`windows-latest`) on their own fork's Actions minutes.
- For substantial design or architecture work, require an OpenSpec proposal
  (Markdown-only branch) to be reviewed and accepted before code changes begin.

## 2. Layered Technical Controls

1. **GitHub Actions repository settings:**
   - Fork PR workflow approval is set to `all_external_contributors` (every
     push from an outside fork requires a fresh maintainer approval before any
     workflow runs).
   - Default `GITHUB_TOKEN` permissions are `read`; Actions cannot approve PRs.
   - Zero workflows use `pull_request_target`, `workflow_run`, or
     `issue_comment`.
   - Zero `pull_request` workflows use self-hosted runners or repository
     secrets. This is enforced in CI by
     `scripts/ci/check_workflow_security.py` and
     `.github/workflows/workflow-security-guard.yml`.
2. **GitHub Environment deployment branch/tag policies:**
   - `release`: restricted to branches `staging`, `test/*`, and tags `v*`.
   - `demo` and `demo-staging`: restricted to branches `staging` and `demo/*`
     (plus `v*` on `demo`).
   - Fork PRs run against `refs/pull/<n>/merge` and cannot match these
     policies or receive environment secrets.
3. **In-cluster ARC runner fail-closed pre-job guard (`arc-git-mirror-hook`):**
   - Every ARC scale set (`serviceradar-signing`, `arc-runner-set`,
     `harbor-publish`) mounts a read-only `ACTIONS_RUNNER_HOOK_JOB_STARTED`
     hook from Kubernetes ConfigMap `arc-git-mirror-hook` in `arc-systems`.
   - Because `ACTIONS_RUNNER_HOOK_JOB_STARTED` is read from the pod OS
     environment before any checkout, container init, or workflow step runs, a
     fork PR cannot override it.
   - On policy denial, the hook terminates the ephemeral runner listener so
     even `if: always()` or `if: failure()` steps cannot execute:
     - `serviceradar-signing`: refuses all PR events; allows only
       `carverauto/serviceradar` on `push`/`workflow_dispatch`/`workflow_call`
       for `refs/heads/staging`, `refs/heads/test/*`, or `refs/tags/v*`.
     - `arc-runner-set`: refuses all `pull_request` jobs for
       `carverauto/serviceradar` and all fork PRs across the organization.
4. **BuildBuddy Workflows (`buildbuddy.yaml`):**
   - `BazelCI`, `BazelCI Core Integration`, and `BazelCI Web-NG DB` run with
     `self_hosted: true` on the in-cluster `workflows-pr` pool.
   - BuildBuddy holds external fork PRs for maintainer approval. Never approve
     BuildBuddy until the full PR diff has been reviewed (see Section 3).

## 3. Maintainer Review & Import Checklist

Before fetching and importing a contributor's fork branch into
`carverauto/serviceradar` (or approving CI if fork PRs are ever temporarily
enabled):

1. **Inspect the entire compare diff first** at
   `https://github.com/carverauto/serviceradar/compare/staging...<user>:<branch>`.
   Never import or approve CI blindly.
2. **Reject or scrutinize high-risk paths immediately:**
   - `.github/workflows/**` or `.github/actions/**`
   - `buildbuddy.yaml`, `.bazelrc*`, `MODULE.bazel`, `WORKSPACE*`, `BUILD.bazel`,
     `*.bzl`
   - `scripts/**`, `Makefile`, `Dockerfile*`, packaging/installer scripts
   - Dependency changes (`go.mod`, `go.sum`, `Cargo.toml`, `Cargo.lock`,
     `mix.exs`, `mix.lock`, `package.json`, `bun.lock`)
3. **Check for supply-chain and runtime red flags in code:**
   - New dependencies, `syscall.NewLazyDLL` / dynamic library loads, binary
     blobs, obfuscated/generated code, or code that downloads or executes
     external payloads.
   - Any live/customer/captured data in tests or fixtures (must be synthetic).
4. **Import by exact reviewed commit SHA (preserving author):**
   ```bash
   # Inside a clean treehouse worktree branched from staging:
   git fetch https://github.com/<user>/serviceradar.git <branch>
   git log --stat staging..FETCH_HEAD
   git cherry-pick <reviewed-sha-1> [<reviewed-sha-2> ...]
   # Confirm author is preserved and diff matches what you reviewed:
   git log -n 5 --format=fuller
   git diff staging...HEAD
   git push origin HEAD:refs/heads/<feature-branch>
   ```
   Open the PR against `staging` (referencing the issue and thanking `@<user>`),
   then let GitHub Actions and `BazelCI` run on the verified commits.
5. **Re-review every update** if the contributor pushes revisions to their fork;
   never re-fetch and cherry-pick a branch head without reviewing the new SHA
   first.
