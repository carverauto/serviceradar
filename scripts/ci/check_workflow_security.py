#!/usr/bin/env python3
# Copyright 2026 Carver Automation Corporation.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""Enforce GitHub Actions security invariants for external/fork PR safety.

Checked invariants across .github/workflows/*.yml:
  1. Forbidden triggers: pull_request_target, workflow_run, issue_comment,
     pull_request_review, pull_request_review_comment.
  2. Any workflow triggered by pull_request must ONLY use GitHub-hosted
     runners (ubuntu-*, macos-*, windows-*). Self-hosted runners are forbidden.
  3. Any workflow triggered by pull_request must NOT reference repository
     secrets (secrets.* other than GITHUB_TOKEN).
  4. Every job targeting serviceradar-signing must declare environment: release
     so GitHub deployment branch/tag policies gate it.
  5. No untrusted PR/issue metadata expressions may be interpolated directly
     inside shell `run:` blocks.
"""

from __future__ import annotations

import glob
import os
import re
import sys
from typing import Any

import yaml

FORBIDDEN_TRIGGERS = {
    "pull_request_target",
    "workflow_run",
    "issue_comment",
    "pull_request_review",
    "pull_request_review_comment",
}

GITHUB_HOSTED_RUNNER_PREFIXES = ("ubuntu-", "macos-", "windows-")

UNTRUSTED_RUN_EXPR_RE = re.compile(
    r"\$\{\{[^}]*(?:"
    r"github\.event\.pull_request\.(?:title|body|head\.ref|head\.label|head\.repo\.full_name)"
    r"|github\.event\.issue\.(?:title|body)"
    r"|github\.event\.comment\.body"
    r"|github\.head_ref"
    r")[^}]*\}\}"
)

SECRET_REF_RE = re.compile(r"\bsecrets\.([A-Za-z0-9_]+)")


def extract_triggers(data: dict[str, Any]) -> set[str]:
    on_block = data.get("on")
    if on_block is None and True in data:
        # PyYAML 1.1 parses bare `on:` as boolean True.
        on_block = data[True]
    if isinstance(on_block, str):
        return {on_block}
    if isinstance(on_block, list):
        return {str(t) for t in on_block}
    if isinstance(on_block, dict):
        return {str(k) for k in on_block.keys()}
    return set()


def iter_runner_labels(runs_on: Any) -> list[str]:
    if runs_on is None:
        return []
    if isinstance(runs_on, str):
        return [runs_on]
    if isinstance(runs_on, list):
        return [str(x) for x in runs_on]
    if isinstance(runs_on, dict):
        labels: list[str] = []
        for key in ("group", "labels"):
            val = runs_on.get(key)
            if isinstance(val, str):
                labels.append(val)
            elif isinstance(val, list):
                labels.extend(str(x) for x in val)
        return labels
    return [str(runs_on)]


def is_github_hosted_runner(label: str) -> bool:
    return any(label.startswith(prefix) for prefix in GITHUB_HOSTED_RUNNER_PREFIXES)


def check_workflow(path: str) -> list[str]:
    errors: list[str] = []
    with open(path, "r", encoding="utf-8") as fh:
        raw_text = fh.read()
    data = yaml.safe_load(raw_text)
    if not isinstance(data, dict):
        return [f"{path}: expected YAML mapping at root"]

    triggers = extract_triggers(data)
    forbidden = sorted(triggers & FORBIDDEN_TRIGGERS)
    if forbidden:
        errors.append(
            f"{path}: forbidden trigger(s) {forbidden} (cannot safely run untrusted fork PR code)"
        )

    is_pr_workflow = "pull_request" in triggers
    if is_pr_workflow:
        secrets_used = sorted(
            {m for m in SECRET_REF_RE.findall(raw_text) if m != "GITHUB_TOKEN"}
        )
        if secrets_used:
            errors.append(
                f"{path}: pull_request workflow references secret(s) {secrets_used}"
            )

    jobs = data.get("jobs") or {}
    if not isinstance(jobs, dict):
        return errors

    for job_id, job in jobs.items():
        if not isinstance(job, dict):
            continue

        labels = iter_runner_labels(job.get("runs-on"))
        if is_pr_workflow:
            for label in labels:
                if not is_github_hosted_runner(label):
                    errors.append(
                        f"{path}: job '{job_id}' in pull_request workflow targets non-GitHub-hosted runner '{label}'"
                    )

        if "serviceradar-signing" in labels:
            env = job.get("environment")
            env_name = env.get("name") if isinstance(env, dict) else env
            if env_name != "release":
                errors.append(
                    f"{path}: job '{job_id}' uses serviceradar-signing without 'environment: release'"
                )

        steps = job.get("steps") or []
        if isinstance(steps, list):
            for idx, step in enumerate(steps):
                if not isinstance(step, dict):
                    continue
                run_cmd = step.get("run")
                if isinstance(run_cmd, str):
                    match = UNTRUSTED_RUN_EXPR_RE.search(run_cmd)
                    if match:
                        errors.append(
                            f"{path}: job '{job_id}' step {idx} interpolates untrusted expression {match.group(0)!r} inside 'run:'"
                        )

    return errors


def main() -> int:
    repo_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    wf_dir = os.path.join(repo_root, ".github", "workflows")
    paths = sorted(glob.glob(os.path.join(wf_dir, "*.yml")) + glob.glob(os.path.join(wf_dir, "*.yaml")))
    if not paths:
        print(f"ERROR: no workflows found under {wf_dir}", file=sys.stderr)
        return 1

    all_errors: list[str] = []
    for wf_path in paths:
        all_errors.extend(check_workflow(wf_path))

    if all_errors:
        print("Workflow security policy violations found:", file=sys.stderr)
        for err in all_errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(f"OK: verified {len(paths)} workflow(s) against external-PR security policy.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
