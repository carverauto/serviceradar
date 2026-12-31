"""Resolve the release workflow's job bindings against synthetic inputs for tests."""

import os
from pathlib import Path
import platform
import re


_EXPR_RE = re.compile(r"\$\{\{(.*?)\}\}", re.DOTALL)
_PATH_RE = re.compile(
    r"^\s*([A-Za-z_][A-Za-z0-9_-]*)"
    r"((?:\s*\.\s*[A-Za-z_][A-Za-z0-9_-]*|\s*\[\s*'[^']*'\s*\])*)\s*$"
)
_SEGMENT_RE = re.compile(r"\.\s*([A-Za-z_][A-Za-z0-9_-]*)|\[\s*'([^']*)'\s*\]")
_WORKFLOW_ENV_KEYS = frozenset({
    "GH_TOKEN", "GITHUB_TOKEN", "MACOS_RESULT", "PRERELEASE",
    "RELEASE_COMMIT", "RELEASE_ID", "RELEASE_TAG", "SIGNED_PLAN_ID", "VERSION",
})


def _job_needs(job):
    raw = job.get("needs", [])
    return [raw] if isinstance(raw, str) else list(raw)


def _lookup_actions_path(expr, contexts):
    match = _PATH_RE.match(expr)
    if not match:
        raise ValueError(f"Unsupported Actions expression: {expr!r}")
    root, rest = match.groups()
    segments = [root] + [dot or bracket for dot, bracket in _SEGMENT_RE.findall(rest)]
    current = contexts
    for segment in segments:
        if not isinstance(current, dict):
            return ""
        lookup = {k.casefold(): v for k, v in current.items()}
        if segment.casefold() not in lookup:
            return ""
        current = lookup[segment.casefold()]
    if isinstance(current, dict):
        raise ValueError(f"Actions expression resolved to object, not scalar: {expr!r}")
    return "" if current is None else str(current)


def _resolve_actions_mapping(mapping, contexts):
    resolved = {}
    for key, value in (mapping or {}).items():
        rendered = _EXPR_RE.sub(lambda m: _lookup_actions_path(m.group(1), contexts), str(value))
        if "${{" in rendered:
            raise ValueError(f"Unclosed Actions expression in {key!r}: {value!r}")
        resolved[key] = rendered
    return resolved


def clean_base_env(root):
    env = {k: v for k, v in os.environ.items() if k not in _WORKFLOW_ENV_KEYS}
    env["PATH"] = f"{root}:{os.environ['PATH']}"
    return env


def pinned_jq_binary():
    """Locate the pinned jq for this host inside the test runfiles.

    Mirrors scripts/test-external-wasm-plugin-release-workflow.sh: match the
    arch-specific repository by substring because Bzlmod runfiles use the
    canonical repository name (+http_file+jq_linux_<arch>), not the apparent
    one. Fail explicitly when the declared tool is unavailable: no host
    fallback, no skips.
    """
    machine = platform.machine().lower()
    if machine in ("x86_64", "amd64"):
        repository = "jq_linux_amd64"
    elif machine in ("aarch64", "arm64"):
        repository = "jq_linux_arm64"
    else:
        raise FileNotFoundError(f"no pinned jq for machine {machine!r}")
    srcdir = Path(os.environ["TEST_SRCDIR"])
    for dirpath, _dirnames, filenames in os.walk(srcdir, followlinks=True):
        if repository in dirpath and "downloaded" in filenames:
            candidate = Path(dirpath) / "downloaded"
            if os.access(candidate, os.X_OK):
                return candidate
    raise FileNotFoundError("declared jq runfile is unavailable")


def _publish_context(publish, *, version="9.8.7", prerelease="false", macos_result="failure",
                     release_assets_outputs=None):
    release_commit = "a" * 40
    upstream = {
        "source": {"result": "success", "outputs": {"tag": f"v{version}", "commit": release_commit}},
        "macos": {"result": macos_result, "outputs": {}},
        "windows-msi": {"result": "success", "outputs": {}},
    }
    steps = {
        "release": {"outputs": {
            "tag": f"v{version}", "version": version, "commit": release_commit,
            "dry_run": "false", "prerelease": prerelease, "draft": "false",
        }},
    }
    if release_assets_outputs is not None:
        steps["release_assets"] = {"outputs": dict(release_assets_outputs)}
    return {
        "needs": {name: upstream[name] for name in _job_needs(publish) if name in upstream},
        "steps": steps,
        "github": {"token": "invented-test-token"},
    }


def publish_outputs(publish, *, version="9.8.7", prerelease="false",
                    macos_result="failure", release_assets_outputs=None):
    context = _publish_context(
        publish, version=version, prerelease=prerelease, macos_result=macos_result,
        release_assets_outputs=release_assets_outputs or {},
    )
    return _resolve_actions_mapping(publish.get("outputs"), context)


def _step_env(job, step, context):
    raw_job_env = job.get("env") or {}
    raw_job_env = {k: v for k, v in raw_job_env.items() if k in _WORKFLOW_ENV_KEYS}
    job_env = _resolve_actions_mapping(raw_job_env, context)
    step_env = _resolve_actions_mapping(step.get("env"), {**context, "env": job_env})
    return {**job_env, **step_env}


def publish_environment(publish, step, version, prerelease, macos_result):
    context = _publish_context(publish, version=version, prerelease=prerelease, macos_result=macos_result)
    return _step_env(publish, step, context)


def finalize_environment(finalize, step, outputs):
    return _step_env(finalize, step, {
        "needs": {
            name: {"result": "success", "outputs": outputs if name == "publish" else {}}
            for name in _job_needs(finalize)
        },
        "github": {"token": "invented-test-token"},
    })
