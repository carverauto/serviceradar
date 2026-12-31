"""Exercise release asset checks and workflow coordination with synthetic responses."""

import os
import json
import platform
import re
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml


ROOT = (
    Path(os.environ["TEST_SRCDIR"]) / os.environ["TEST_WORKSPACE"]
    if "TEST_SRCDIR" in os.environ
    else Path(__file__).resolve().parents[2]
)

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


def _clean_base_env(root):
    env = {k: v for k, v in os.environ.items() if k not in _WORKFLOW_ENV_KEYS}
    env["PATH"] = f"{root}:{os.environ['PATH']}"
    return env


def _pinned_jq_binary():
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


class ReleaseAssetWorkflowTest(unittest.TestCase):
    PARALLEL_ASSETS = (
        "serviceradar-native-addon-index.json",
        "serviceradar-wasm-plugin-index.json",
        "serviceradar-pack-index.json",
        "serviceradar-source-security.tar.gz",
        "serviceradar-image-security-v9.8.7.tar.gz",
    )

    @classmethod
    def setUpClass(cls):
        # BaseLoader preserves GitHub's `on` key rather than treating it as a
        # YAML 1.1 boolean. These mappings are the Actions scheduling contract.
        cls.release = yaml.load((ROOT / ".github/workflows/release.yml").read_text(), Loader=yaml.BaseLoader)
        cls.scan = yaml.load((ROOT / ".github/workflows/image-security.yml").read_text(), Loader=yaml.BaseLoader)

    def test_scan_cannot_start_before_publish_and_finalization_waits_for_dispatch(self):
        self.assertEqual(set(self.scan["on"]), {"workflow_dispatch"})
        jobs = self.release["jobs"]
        dispatcher = jobs["image-security-dispatch"]
        self.assertEqual(dispatcher["needs"], "publish-images")
        self.assertEqual(
            set(jobs["finalize"]["needs"]),
            {"publish-images", "publish", "image-security-dispatch", "solution-packs"},
        )
        self.assertEqual(jobs["finalize"]["permissions"], {"contents": "write", "actions": "read"})
        self.assertEqual(dispatcher["permissions"], {"contents": "write", "actions": "write"})

    def _publish_context(self, *, version="9.8.7", prerelease="false", macos_result="failure",
                         release_commit="a" * 40, release_assets_outputs=None):
        publish = self.release["jobs"]["publish"]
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

    def _resolve_publish_outputs(self, *, version="9.8.7", prerelease="false",
                                 macos_result="failure", release_commit="a" * 40,
                                 release_assets_outputs=None):
        context = self._publish_context(
            version=version, prerelease=prerelease, macos_result=macos_result,
            release_commit=release_commit, release_assets_outputs=release_assets_outputs or {},
        )
        return _resolve_actions_mapping(self.release["jobs"]["publish"].get("outputs"), context)

    def _resolve_step_env(self, job, step, context, *, job_env_keys=None):
        raw_job_env = job.get("env") or {}
        if job_env_keys is not None:
            raw_job_env = {k: v for k, v in raw_job_env.items() if k in job_env_keys}
        job_env = _resolve_actions_mapping(raw_job_env, context)
        step_env = _resolve_actions_mapping(step.get("env"), {**context, "env": job_env})
        return {**job_env, **step_env}

    def run_dispatch(self, *, assets=(), release_tag="v9.8.7", draft=True, fail_post=False):
        images_outputs = _resolve_actions_mapping(self.release["jobs"]["publish-images"].get("outputs"), {
            "steps": {
                "release": {"outputs": {
                    "tag": "v9.8.7", "version": "9.8.7", "commit": "a" * 40,
                    "dry_run": "false", "prerelease": "false", "draft": "false",
                }},
                "draft_release": {"outputs": {"release_id": "123"}},
            },
        })
        dispatcher = self.release["jobs"]["image-security-dispatch"]
        step = next(s for s in dispatcher["steps"] if "run" in s)
        dispatch_env = self._resolve_step_env(dispatcher, step, {
            "needs": {
                name: {"result": "success", "outputs": images_outputs if name == "publish-images" else {}}
                for name in _job_needs(dispatcher)
            },
            "github": {"token": "invented-test-token"},
        })
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            record = root / "requests.jsonl"
            (root / "jq").symlink_to(_pinned_jq_binary())
            fake_gh = root / "gh"
            fake_gh.write_text(
                "#!/usr/bin/env python3\n"
                "import json, os, sys\n"
                "with open(os.environ['REQUESTS'], 'a') as f: f.write(json.dumps(sys.argv[1:]) + '\\n')\n"
                "if '--method' in sys.argv: sys.exit(23 if os.environ['FAIL_POST'] == 'true' else 0)\n"
                "print(os.environ['RELEASE_RESPONSE'])\n"
            )
            fake_gh.chmod(0o755)
            env = {
                **_clean_base_env(root),
                **dispatch_env,
                "REQUESTS": str(record),
                "FAIL_POST": str(fail_post).lower(),
                "GITHUB_REPOSITORY": "example/release-fixture",
                "RELEASE_RESPONSE": json.dumps({"id": 123, "tag_name": release_tag, "draft": draft,
                                                "assets": list(assets)}),
            }
            result = subprocess.run(["bash", "-c", step["run"]], env=env, capture_output=True,
                                    text=True, timeout=20)
            requests = [json.loads(line) for line in record.read_text().splitlines()]
            return result, requests

    def test_missing_bundle_dispatches_same_tag_after_publish(self):
        result, requests = self.run_dispatch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(requests, [
            ["api", "repos/example/release-fixture/releases/123"],
            ["api", "--method", "POST", "repos/example/release-fixture/actions/workflows/image-security.yml/dispatches",
             "-f", "ref=v9.8.7", "-f", "inputs[tag]=v9.8.7"],
        ])

    def test_retry_preserves_existing_bundle_and_does_not_dispatch_again(self):
        bundle = {"name": "serviceradar-image-security-v9.8.7.tar.gz", "size": 100}
        result, requests = self.run_dispatch(assets=[bundle])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(requests), 1)

    def test_dispatch_fails_closed_for_wrong_release_or_api_failure(self):
        for options in ({"release_tag": "v9.8.6"}, {"draft": False}, {"fail_post": True}):
            with self.subTest(options=options):
                result, requests = self.run_dispatch(**options)
                self.assertNotEqual(result.returncode, 0)
                if not options.get("fail_post"):
                    self.assertEqual(len(requests), 1)

    def _asset(self, name, asset_id, *, size=100, digest=None):
        return {
            "id": asset_id,
            "name": name,
            "size": size,
            "digest": f"sha256:{asset_id:064x}" if digest is None else digest,
        }

    def _parse_outputs(self, text):
        return dict(line.split("=", 1) for line in text.splitlines() if "=" in line)

    def _publish_assets(self, version="9.8.7", include_spk=True):
        installables = (
            f"serviceradar-agent_{version}_amd64.deb", f"serviceradar-agent_{version}_arm64.deb",
            f"serviceradar-compose-{version}.tar.gz",
            f"serviceradar-agent_{version}_windows_amd64.msi", f"serviceradar-agent_{version}_windows_arm64.msi",
            f"serviceradar-agent_{version}_linux_amd64.tar.gz",
            f"serviceradar-agent_{version}_linux_arm64.tar.gz",
            f"terraform-provider-serviceradar_{version}_linux_amd64.tar.gz",
            f"terraform-provider-serviceradar_{version}_linux_arm64.tar.gz",
            f"serviceradar-agent-{version}-1.x86_64.rpm", f"serviceradar-agent-{version}-1.aarch64.rpm",
        )
        names = [
            *installables,
            *(f"serviceradar-agent_{version}_windows_{arch}.provenance.json" for arch in ("amd64", "arm64")),
            "serviceradar-agent-release-manifest.json", "serviceradar-agent-release-manifest.sig",
            "SHA256SUMS", "SHA256SUMS.sigstore.json",
            f"docs-bundle-{version}.tar",
            *(f"{name}.sha256" for name in installables),
        ]
        if include_spk:
            spk = f"ServiceRadar-{version}-0001.spk"
            names.extend((spk, f"{spk}.sha256"))
        return [self._asset(name, 1000 + index) for index, name in enumerate(names, start=1)]

    def run_asset_verification(self, macos_result, assets, version="9.8.7", prerelease="false",
                               draft_prerelease=None, draft=True):
        publish = self.release["jobs"]["publish"]
        step = next(s for s in publish["steps"] if s.get("id") == "release_assets")
        context = self._publish_context(version=version, prerelease=prerelease, macos_result=macos_result)
        step_env = self._resolve_step_env(publish, step, context, job_env_keys=("GH_TOKEN", "GITHUB_TOKEN"))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "jq").symlink_to(_pinned_jq_binary())
            curl = root / "curl"
            curl.write_text("#!/usr/bin/env python3\nimport os\nprint(os.environ['RELEASE_RESPONSE'])\n")
            curl.chmod(0o755)
            output = root / "output"
            is_pre = (prerelease == "true") if draft_prerelease is None else draft_prerelease
            env = {
                **_clean_base_env(root),
                **step_env,
                "GITHUB_OUTPUT": str(output),
                "GITHUB_REPOSITORY": "example/release-fixture",
                "RUNNER_TEMP": str(root),
                "RELEASE_RESPONSE": json.dumps({"id": 123, "tag_name": f"v{version}", "draft": draft,
                                                "prerelease": is_pre, "assets": assets}),
            }
            (root / "draft_assets.jq").symlink_to(ROOT / "build/release/draft_assets.jq")
            result = subprocess.run(["bash", "-c", step["run"]], env=env, cwd=root, capture_output=True,
                                    text=True, timeout=20)
            return result, output.read_text() if output.exists() else ""

    def test_asset_verification_requires_the_artifacts_selected_for_publication(self):
        for version, prerelease in (("9.8.7-rc.1", "false"), ("9.8.7", "true")):
            with self.subTest(version=version, prerelease=prerelease):
                preview = self._publish_assets(version, include_spk=False)
                result, output = self.run_asset_verification("failure", preview, version, prerelease)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                parsed = self._parse_outputs(output)
                self.assertEqual(parsed["release_id"], "123")
                self.assertRegex(parsed["signed_plan_id"], r"^[0-9a-f]{64}$")

        spk = "ServiceRadar-9.8.7-0001.spk"
        stable = (spk, f"{spk}.sha256")
        common = self._publish_assets("9.8.7", include_spk=True)
        # Retrying a draft as a prerelease can leave the former stable files
        # attached even though the new signed manifest omits the package.
        result, output = self.run_asset_verification("failure", common, prerelease="true")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(spk, result.stderr)
        self.assertEqual(output, "")
        for opts in ({"draft_prerelease": True}, {"draft": False}):
            with self.subTest(draft_state=opts):
                result, output = self.run_asset_verification("failure", common, **opts)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(output, "")
        installer = self._asset("serviceradar-agent_9.8.7_darwin_arm64.pkg", 2001)
        installer_sum = self._asset("serviceradar-agent_9.8.7_darwin_arm64.pkg.sha256", 2002)
        provenance = self._asset("serviceradar-agent_9.8.7_darwin_arm64.provenance.json", 2003)
        missing = "Missing or duplicate required release asset"
        unchecked = "Release assets published without a .sha256 sidecar"
        unexpected_mac = "Unexpected macOS or provenance release assets"
        without = lambda name: [a for a in common if a["name"] != name]
        cases = [
            (status, common, None) for status in ("failure", "cancelled", "skipped")
        ] + [
            (status, common + [installer, installer_sum, provenance], unexpected_mac)
            for status in ("failure", "cancelled", "skipped")
        ] + [
            ("failure", common + [installer, installer_sum], unexpected_mac),
            ("failure", common + [installer], unexpected_mac),
            ("failure", common + [installer_sum], unexpected_mac),
            ("failure", common + [provenance], unexpected_mac),
            ("", common, "Invalid macOS job result"),
            ("success", common + [installer, installer_sum, provenance], None),
            ("success", common + [installer, installer_sum, provenance,
                                  self._asset("serviceradar-agent_9.8.6_darwin_arm64.pkg", 2004)], unexpected_mac),
            ("success", common + [installer, provenance], unchecked),
            ("success", common + [installer, installer_sum], missing),
            ("success", common + [provenance], missing),
            ("failure", common + [self._asset("serviceradar-cli_9.8.7_amd64.deb.sha256", 2005)],
             "Orphaned .sha256 sidecars"),
            ("failure", common[1:], missing),
            ("failure", [dict(common[0], id=0)] + common[1:], "Invalid release asset metadata"),
            ("failure", common + [common[0]], missing),
            ("failure", without("SHA256SUMS"), missing),
            ("failure", without("SHA256SUMS.sigstore.json"), missing),
            ("failure", without("docs-bundle-9.8.7.tar"), missing),
            ("failure", without("serviceradar-agent_9.8.7_windows_arm64.msi"), missing),
            ("failure", without("serviceradar-agent_9.8.7_windows_amd64.provenance.json"), missing),
            ("failure", without("serviceradar-compose-9.8.7.tar.gz"), missing),
            ("failure", without("serviceradar-compose-9.8.7.tar.gz.sha256"), unchecked),
            ("failure", without("serviceradar-agent_9.8.7_amd64.deb.sha256"), unchecked),
            ("failure", without("terraform-provider-serviceradar_9.8.7_linux_amd64.tar.gz"), missing),
            ("failure", without("terraform-provider-serviceradar_9.8.7_linux_amd64.tar.gz.sha256"), unchecked),
        ]
        for name in stable:
            empty = self._asset(name, 3001, size=0)
            stale = name.replace("-0001", "-0002")
            cases.extend([
                ("failure", common + [self._asset(stale, 3002)], stale),
                ("failure", without(name), name),
                ("failure", without(name) + [empty], name),
                ("failure", common + [empty], name),
                ("failure", common + [self._asset(name, 3003)], name),
            ])
        for status, assets, rejection in cases:
            with self.subTest(status=status, assets=[a["name"] for a in assets]):
                result, output = self.run_asset_verification(status, assets)
                if rejection is None:
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    parsed = self._parse_outputs(output)
                    self.assertEqual(parsed["release_id"], "123")
                    self.assertRegex(parsed["signed_plan_id"], r"^[0-9a-f]{64}$")
                else:
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertIn(rejection, result.stderr)
                    self.assertEqual(output, "")

    def run_parallel_asset_wait(self, curl_responses, gh_runs_by_workflow=None, gh_exit=0,
                                version="9.8.7", prerelease="false", signed_plan_id=None,
                                macos_result="failure", publish_outputs=None):
        finalize = self.release["jobs"]["finalize"]
        step = next(s for s in finalize["steps"] if s.get("id") == "parallel_assets")
        if publish_outputs is None:
            if signed_plan_id is None:
                res, out = self.run_asset_verification(
                    macos_result, self._publish_assets(version, include_spk=prerelease != "true" and "-" not in version),
                    version=version, prerelease=prerelease,
                )
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                step_outputs = self._parse_outputs(out)
            else:
                step_outputs = {"release_id": "123", "signed_plan_id": signed_plan_id}
            publish_outputs = self._resolve_publish_outputs(
                version=version, prerelease=prerelease, macos_result=macos_result,
                release_assets_outputs=step_outputs,
            )
        finalize_env = self._resolve_step_env(finalize, step, {
            "needs": {
                name: {"result": "success", "outputs": publish_outputs if name == "publish" else {}}
                for name in _job_needs(finalize)
            },
            "github": {"token": "invented-test-token"},
        })
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "jq").symlink_to(_pinned_jq_binary())
            state_file = root / "curl-index"
            state_file.write_text("0")
            responses_file = root / "curl-responses.json"
            responses_file.write_text(json.dumps(curl_responses))
            curl = root / "curl"
            curl.write_text(
                "#!/usr/bin/env python3\n"
                "import json, pathlib, sys\n"
                f"idx_path = pathlib.Path({str(state_file)!r})\n"
                f"responses = json.loads(pathlib.Path({str(responses_file)!r}).read_text())\n"
                "idx = int(idx_path.read_text())\n"
                "idx_path.write_text(str(min(idx + 1, len(responses) - 1)))\n"
                "print(json.dumps(responses[idx]))\n"
            )
            curl.chmod(0o755)
            gh_map_file = root / "gh-runs.json"
            gh_map_file.write_text(json.dumps(gh_runs_by_workflow or {}))
            gh = root / "gh"
            gh.write_text(
                "#!/usr/bin/env python3\n"
                "import json, os, pathlib, sys\n"
                f"if {gh_exit} != 0: sys.exit({gh_exit})\n"
                "endpoint = sys.argv[2] if len(sys.argv) > 2 else ''\n"
                f"mapping = json.loads(pathlib.Path({str(gh_map_file)!r}).read_text())\n"
                "for wf, payload in mapping.items():\n"
                "    if f'/workflows/{wf}/runs?' in endpoint:\n"
                "        print(json.dumps(payload)); break\n"
                "else:\n"
                "    print(json.dumps({'workflow_runs': []}))\n"
            )
            gh.chmod(0o755)
            output = root / "output"
            env = {
                **_clean_base_env(root),
                **finalize_env,
                "PARALLEL_ASSET_WAIT_TIMEOUT_SECONDS": "2",
                "PARALLEL_ASSET_POLL_SECONDS": "1",
                "PARALLEL_ASSET_WORKFLOW_CHECK_SECONDS": "1",
                "GITHUB_OUTPUT": str(output),
                "GITHUB_REPOSITORY": "example/release-fixture",
                "RUNNER_TEMP": str(root),
            }
            (root / "draft_assets.jq").symlink_to(ROOT / "build/release/draft_assets.jq")
            result = subprocess.run(["bash", "-c", step["run"]], env=env, cwd=root, capture_output=True,
                                    text=True, timeout=20)
            return result, output.read_text() if output.exists() else ""

    def _finalize_draft(self, parallel_names, *, version="9.8.7", prerelease=False,
                        include_spk=None, base_assets=None):
        if include_spk is None:
            include_spk = (not prerelease) and ("-" not in version)
        assets = list(self._publish_assets(version, include_spk=include_spk) if base_assets is None else base_assets)
        assets.extend(self._asset(name, 5000 + i) for i, name in enumerate(parallel_names, start=1))
        return {"id": 123, "tag_name": f"v{version}", "draft": True, "prerelease": prerelease, "assets": assets}

    def test_parallel_asset_wait_fails_fast_when_sibling_workflow_failed(self):
        mappings = (
            ("serviceradar-native-addon-index.json", "native-addons.yml", "Publish Native Add-ons"),
            ("serviceradar-wasm-plugin-index.json", "wasm-plugins.yml", "Publish Wasm Plugins"),
            ("serviceradar-source-security.tar.gz", "source-security.yml", "Source Security Scan"),
            ("serviceradar-image-security-v9.8.7.tar.gz", "image-security.yml", "Image Security Scan"),
        )
        for asset, workflow_file, workflow_name in mappings:
            release = self._finalize_draft([name for name in self.PARALLEL_ASSETS if name != asset])
            for conclusion in ("failure", "cancelled", "timed_out"):
                run_url = "https://github.com/example/release-fixture/actions/runs/9001"
                with self.subTest(workflow=workflow_file, conclusion=conclusion):
                    result, output = self.run_parallel_asset_wait(
                        [release],
                        gh_runs_by_workflow={
                            workflow_file: {
                                "workflow_runs": [{
                                    "id": 9001, "head_branch": "v9.8.7", "status": "completed",
                                    "conclusion": conclusion, "created_at": "2026-01-01T00:00:00Z",
                                    "html_url": run_url,
                                }],
                            },
                        },
                    )
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertNotIn("Timed out waiting", result.stderr)
                    self.assertIn(workflow_name, result.stderr)
                    self.assertIn(conclusion, result.stderr)
                    self.assertIn(run_url, result.stderr)
                    self.assertEqual(output, "")

    def test_parallel_asset_wait_keeps_waiting_when_failure_is_superseded_or_api_unavailable(self):
        missing = self._finalize_draft([n for n in self.PARALLEL_ASSETS if n != "serviceradar-wasm-plugin-index.json"])
        complete = self._finalize_draft(self.PARALLEL_ASSETS)
        run = lambda rid, branch, status, conc, ts: {
            "id": rid, "head_branch": branch, "status": status, "conclusion": conc,
            "created_at": f"2026-01-01T00:{ts}:00Z",
            "html_url": f"https://github.com/example/release-fixture/actions/runs/{rid}",
        }
        cases = (
            ("gh_api_error", {}, 22),
            ("no_runs_yet", {"wasm-plugins.yml": {"workflow_runs": []}}, 0),
            ("wrong_branch", {"wasm-plugins.yml": {"workflow_runs": [run(1, "staging", "completed", "failure", "00")]}}, 0),
            ("newer_in_progress", {"wasm-plugins.yml": {"workflow_runs": [
                run(1, "v9.8.7", "completed", "failure", "00"),
                run(2, "v9.8.7", "in_progress", None, "05"),
            ]}}, 0),
            ("newer_queued", {"wasm-plugins.yml": {"workflow_runs": [
                run(1, "v9.8.7", "completed", "cancelled", "00"),
                run(2, "v9.8.7", "queued", None, "05"),
            ]}}, 0),
            ("newer_success", {"wasm-plugins.yml": {"workflow_runs": [
                run(1, "v9.8.7", "completed", "failure", "00"),
                run(2, "v9.8.7", "completed", "success", "05"),
            ]}}, 0),
        )
        for label, runs, gh_exit in cases:
            with self.subTest(case=label):
                result, output = self.run_parallel_asset_wait([missing, complete], runs, gh_exit)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(output, "release_id=123\n")

    def test_finalizer_preserves_packages_when_parallel_assets_arrive(self):
        mac = [self._asset("serviceradar-agent_9.8.7_darwin_arm64." + suffix, 6000 + index)
               for index, suffix in enumerate(("pkg", "pkg.sha256", "provenance.json"))]
        assets = self._publish_assets() + mac
        published, outputs = self.run_asset_verification("success", assets)
        self.assertEqual(published.returncode, 0, published.stderr)
        success_outputs = self._resolve_publish_outputs(
            macos_result="success", release_assets_outputs=self._parse_outputs(outputs),
        )

        def finalize(items, publish_outputs=success_outputs):
            draft = self._finalize_draft(self.PARALLEL_ASSETS, base_assets=items)
            return self.run_parallel_asset_wait([draft], publish_outputs=publish_outputs)

        result, output = finalize(list(reversed(assets)))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(output, "release_id=123\n")
        for name in ("serviceradar-compose-9.8.7.tar.gz", "serviceradar-agent_9.8.7_amd64.deb",
                     "serviceradar-agent_9.8.7_windows_arm64.provenance.json", mac[0]["name"]):
            with self.subTest(removed=name):
                result, output = finalize([a for a in assets if a["name"] != name])
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(output, "")
        result, output = finalize([dict(assets[0], id=9999)] + assets[1:])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("signed release plan changed", result.stderr)
        self.assertEqual(output, "")

        retried = [
            self._asset(a["name"], 7000 + i) if a["name"] in ("SHA256SUMS", "SHA256SUMS.sigstore.json") else a
            for i, a in enumerate(assets, start=1)
        ]
        retry_verify, retry_out = self.run_asset_verification("failure", retried)
        self.assertNotEqual(retry_verify.returncode, 0)
        self.assertIn("Unexpected macOS or provenance release assets", retry_verify.stderr)
        self.assertEqual(retry_out, "")
        stale_finalize, stale_out = finalize(retried)
        self.assertNotEqual(stale_finalize.returncode, 0)
        self.assertIn("signed release plan changed", stale_finalize.stderr)
        self.assertEqual(stale_out, "")
        no_mac_res, no_mac_out = self.run_asset_verification("failure", self._publish_assets())
        self.assertEqual(no_mac_res.returncode, 0, no_mac_res.stderr)
        no_mac_outputs = self._resolve_publish_outputs(
            macos_result="failure", release_assets_outputs=self._parse_outputs(no_mac_out),
        )
        added_mac, added_out = finalize(assets, publish_outputs=no_mac_outputs)
        self.assertNotEqual(added_mac.returncode, 0)
        self.assertIn("Unexpected macOS or provenance release assets", added_mac.stderr)
        self.assertEqual(added_out, "")

    def test_parallel_asset_wait_rejects_changed_draft_during_recovery(self):
        parallel = list(self.PARALLEL_ASSETS)
        spk = "ServiceRadar-9.8.7-0001.spk"
        stable_base = self._publish_assets("9.8.7", include_spk=True)
        prerelease_base = self._publish_assets("9.8.7", include_spk=False)
        replace = lambda assets, name, **kw: [self._asset(name, **kw) if a["name"] == name else a for a in assets]
        without = lambda assets, name: [a for a in assets if a["name"] != name]

        res, out = self.run_parallel_asset_wait([self._finalize_draft(parallel, prerelease=True)], prerelease="true")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(out, "release_id=123\n")

        replaced_manifest = replace(
            replace(stable_base, "SHA256SUMS", asset_id=9101),
            "SHA256SUMS.sigstore.json", asset_id=9102,
        )
        sums_id = next(a["id"] for a in stable_base if a["name"] == "SHA256SUMS")
        cases = (
            ("numeric_prerelease_overwrite_with_leftover_spk", "false",
             [self._finalize_draft(parallel, prerelease=True, base_assets=replaced_manifest)], "prerelease mode changed"),
            ("replaced_signed_manifest_same_mode", "false",
             [self._finalize_draft(parallel, base_assets=replaced_manifest)], "signed release plan changed"),
            ("changed_manifest_digest_same_id", "false",
             [self._finalize_draft(parallel, base_assets=replace(stable_base, "SHA256SUMS", asset_id=sums_id, digest="sha256:" + "f" * 64))],
             "signed release plan changed"),
            ("replaced_spk_asset", "false",
             [self._finalize_draft(parallel, base_assets=replace(stable_base, spk, asset_id=9103))], "signed release plan changed"),
            ("missing_spk_sidecar", "false",
             [self._finalize_draft(parallel, base_assets=without(stable_base, f"{spk}.sha256"))], "Missing or duplicate required release asset"),
            ("extra_spk_on_stable_draft", "false",
             [self._finalize_draft(parallel, base_assets=stable_base + [self._asset("ServiceRadar-9.8.7-0002.spk", 9104)])],
             "Unexpected Synology release assets"),
            ("changed_mid_wait", "false",
             [self._finalize_draft(parallel[:-1], base_assets=stable_base),
              self._finalize_draft(parallel, base_assets=replaced_manifest)], "signed release plan changed"),
            ("prerelease_flipped_to_stable", "true",
             [self._finalize_draft(parallel, prerelease=False, base_assets=prerelease_base)], "prerelease mode changed"),
            ("leftover_spk_on_prerelease_recovery", "true",
             [self._finalize_draft(parallel, prerelease=True, base_assets=prerelease_base + [self._asset(spk, 9105)])],
             "Unexpected Synology release assets"),
            ("replaced_manifest_on_prerelease_recovery", "true",
             [self._finalize_draft(parallel, prerelease=True, base_assets=replace(prerelease_base, "SHA256SUMS", asset_id=9106))],
             "signed release plan changed"),
        )
        for label, prerelease, responses, expected in cases:
            with self.subTest(case=label):
                result, output = self.run_parallel_asset_wait(responses, prerelease=prerelease)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertNotIn("Timed out waiting", result.stderr)
                self.assertIn(expected, result.stderr)
                self.assertEqual(output, "")

        result, output = self.run_parallel_asset_wait([self._finalize_draft(parallel)], signed_plan_id="")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("signed release plan identity is missing", result.stderr)
        self.assertEqual(output, "")



if __name__ == "__main__":
    unittest.main()
