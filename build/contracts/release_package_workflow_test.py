"""Execute the release package step against synthetic Git trees; never publish."""

import os
import json
import platform
import re
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest

import yaml


ROOT = (
    Path(os.environ["TEST_SRCDIR"]) / os.environ["TEST_WORKSPACE"]
    if "TEST_SRCDIR" in os.environ
    else Path(__file__).resolve().parents[2]
)


class ReleasePackageWorkflowTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Extract executable YAML block content, not assertions about shell spelling.
        lines = (ROOT / ".github/workflows/release.yml").read_text().splitlines()
        start = lines.index("      - name: Publish release packages and agent manifest assets")
        run = lines.index("        run: |", start) + 1
        end = run
        while end < len(lines) and (not lines[end].strip() or lines[end].startswith("          ")):
            end += 1
        cls.script = textwrap.dedent("\n".join(lines[run:end]))
        if not cls.script.strip():
            raise ValueError("package publication step has no executable body")

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.git_env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        self.git("init", "-q")
        self.git("config", "user.name", "Release Test")
        self.git("config", "user.email", "release-test@example.invalid")
        self.file = self.repo / "VERSION"
        self.file.write_text("9.8.7\n")
        self.git("add", "VERSION")
        self.git("commit", "-qm", "synthetic release")
        self.commit = self.git("rev-parse", "HEAD").strip()
        self.git("tag", "v9.8.7")
        self.record = self.root / "bazel-args"
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        bazel = bin_dir / "bazel"
        bazel.write_text(
            '#!/bin/bash\nprintf "%s\\n" "$@" > "$BAZEL_RECORD"\n'
            'printf "%s\\n" "${SERVICERADAR_COSIGN_COMMON:-}" "${SERVICERADAR_REPO_ROOT:-}" > "$BAZEL_RECORD.env"\n'
        )
        bazel.chmod(0o755)
        # A non-dry run hands the publisher a checksum signer and requires cosign
        # on PATH; never let the host's cosign (or its absence) decide the result.
        cosign = bin_dir / "cosign"
        cosign.write_text("#!/bin/bash\nexit 99\n")
        cosign.chmod(0o755)
        self.env = dict(
            self.git_env,
            PATH=f"{bin_dir}:{os.environ['PATH']}",
            BAZEL_RECORD=str(self.record),
            RELEASE_TAG="v9.8.7",
            VERSION="9.8.7",
            SOURCE_TAG="v9.8.7",
            SOURCE_COMMIT=self.commit,
            RELEASE_COMMIT=self.commit,
            MACOS_RESULT="success",
            RUNNER_TEMP=str(self.root),
            NOTES_FILE="",
            DRY_RUN="false",
            APPEND_NOTES="false",
            PRERELEASE="false",
            DRAFT="false",
            OVERWRITE_ASSETS="false",
            BAZEL_BUILD_FLAGS="-c opt --config=ci",
        )

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.repo, env=self.git_env, text=True)

    def run_step(self):
        return subprocess.run(
            ["bash", "-c", self.script], cwd=self.repo, env=self.env,
            capture_output=True, text=True, timeout=20,
        )

    def assert_rejected(self, message):
        result = self.run_step()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(message, result.stderr)
        self.assertFalse(self.record.exists(), "publisher ran despite invalid release source")

    def test_clean_tag_tree_passes_pinned_commit_and_platform_artifacts(self):
        result = self.run_step()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.record.read_text().splitlines(), [
            "run", "-c", "opt", "--config=ci", "//build/release:publish_packages", "--",
            "--tag", "v9.8.7", "--commit", self.commit,
            "--macos_pkg", str(self.root / "macos-release/serviceradar-agent_9.8.7_darwin_arm64.pkg"),
            "--macos_provenance", str(self.root / "macos-release/serviceradar-agent_9.8.7_darwin_arm64.provenance.json"),
            "--windows_dir", str(self.root / "windows-release"),
            "--checksums_signer", str(self.root / "sign-release-checksums.sh"),
            "--draft", "--overwrite_assets=false",
        ])
        self.assertEqual(Path(f"{self.record}.env").read_text().splitlines(), [
            str(self.root / "cosign_common.sh"), str(self.repo.resolve()),
        ])
        self.assertEqual(self.git("rev-parse", "HEAD").strip(), self.commit)

    def test_rejects_empty_release_tag(self):
        self.env["RELEASE_TAG"] = ""
        self.assert_rejected("Release tag is empty")

    def test_rejects_platform_source_mismatch(self):
        for key, value in (("SOURCE_TAG", "v9.8.6"), ("SOURCE_COMMIT", "0" * 40)):
            with self.subTest(key=key):
                original = self.env[key]
                self.env[key] = value
                self.assert_rejected("must come from the same release commit")
                self.env[key] = original

    def test_rejects_newer_workflow_commit_even_with_same_version(self):
        self.git("commit", "--allow-empty", "-qm", "synthetic workflow update")
        self.assert_rejected("refusing mixed-source artifacts")

    def test_rejects_modified_tracked_content(self):
        self.file.write_text("9.8.8\n")
        self.assert_rejected("refusing mixed-source artifacts")

    def test_rejects_staged_content_change(self):
        self.file.write_text("9.8.8\n")
        self.git("add", "VERSION")
        self.assert_rejected("refusing mixed-source artifacts")

    def test_stat_only_change_does_not_block_publication(self):
        stat = self.file.stat()
        os.utime(self.file, ns=(stat.st_atime_ns, stat.st_mtime_ns + 2_000_000_000))
        result = self.run_step()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(self.record.exists())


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


def _macos_tolerance_violations(condition, direct_needs):
    """Return why a job `if` would let a failed macOS job skip it, or [] if none.

    The expression must be a pure `&&` conjunction: `!cancelled()` replaces the
    implicit success(), no term may reintroduce success() or always(), macOS must
    not be required, and every other direct need must be required to succeed.
    """
    expression = condition.strip()
    if expression.startswith("${{") and expression.endswith("}}"):
        expression = expression[3:-2]
    if "||" in expression:
        return ["condition is not a pure && conjunction"]
    terms = {" ".join(term.split()) for term in expression.split("&&")}
    violations = []
    if "!cancelled()" not in terms:
        violations.append("missing !cancelled()")
    violations += [f"status function term {t!r}" for t in sorted(terms)
                   if re.search(r"\b(success|always)\s*\(", t)]
    if "needs.macos.result == 'success'" in terms:
        violations.append("requires macos to succeed")
    violations += [f"does not require {need} to succeed" for need in direct_needs
                   if need != "macos" and f"needs.{need}.result == 'success'" not in terms]
    return violations


class ReleaseAssetWorkflowTest(unittest.TestCase):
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

    def test_failed_macos_installer_cannot_skip_jobs_downstream_of_it(self):
        # GitHub prefixes an `if` without a status function with `success() &&`, and
        # success() is false when any upstream job failed, transitively. Each job after
        # the optional macOS job must therefore opt out with !cancelled() and require
        # its other direct needs itself, or a macOS failure leaves the release a draft.
        jobs = self.release["jobs"]

        def needs(name):
            value = jobs[name].get("needs", [])
            return [value] if isinstance(value, str) else list(value)

        def downstream_of_macos(name):
            return any(n == "macos" or downstream_of_macos(n) for n in needs(name))

        downstream = [name for name in jobs if downstream_of_macos(name)]
        self.assertIn("finalize", downstream)
        for name in downstream:
            with self.subTest(job=name):
                self.assertEqual(
                    _macos_tolerance_violations(jobs[name].get("if", ""), needs(name)), []
                )

    def run_dispatch(self, *, assets=(), release_tag="v9.8.7", draft=True, fail_post=False):
        step = next(s for s in self.release["jobs"]["image-security-dispatch"]["steps"] if "run" in s)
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
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", REQUESTS=str(record),
                       FAIL_POST=str(fail_post).lower(), RELEASE_TAG="v9.8.7", RELEASE_ID="123",
                       GITHUB_REPOSITORY="example/release-fixture", GH_TOKEN="invented-test-token",
                       RELEASE_RESPONSE=json.dumps({"id": 123, "tag_name": release_tag, "draft": draft,
                                                   "assets": list(assets)}))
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

    def run_asset_verification(self, macos_result, assets, version="9.8.7", prerelease="false"):
        step = next(s for s in self.release["jobs"]["publish"]["steps"]
                    if s.get("id") == "release_assets")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "jq").symlink_to(_pinned_jq_binary())
            curl = root / "curl"
            curl.write_text("#!/usr/bin/env python3\nimport os\nprint(os.environ['RELEASE_RESPONSE'])\n")
            curl.chmod(0o755)
            output = root / "output"
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", MACOS_RESULT=macos_result,
                       RELEASE_TAG=f"v{version}", VERSION=version, PRERELEASE=prerelease, GITHUB_OUTPUT=str(output),
                       GITHUB_REPOSITORY="example/release-fixture", GITHUB_TOKEN="invented-test-token",
                       RELEASE_RESPONSE=json.dumps({"id": 123, "tag_name": f"v{version}", "draft": True,
                                                   "assets": assets}))
            result = subprocess.run(["bash", "-c", step["run"]], env=env, capture_output=True,
                                    text=True, timeout=20)
            return result, output.read_text() if output.exists() else ""

    def test_asset_verification_requires_the_artifacts_selected_for_publication(self):
        step = next(s for s in self.release["jobs"]["publish"]["steps"]
                    if s.get("id") == "release_assets")
        self.assertEqual(step["env"]["MACOS_RESULT"], "${{ needs.macos.result }}")
        self.assertEqual(step["env"]["PRERELEASE"], "${{ steps.release.outputs.prerelease }}")
        installables = (
            "serviceradar-agent_9.8.7_amd64.deb", "serviceradar-agent_9.8.7_arm64.deb",
            "serviceradar-compose-9.8.7.tar.gz",
            "serviceradar-agent_9.8.7_linux_amd64.tar.gz",
            "serviceradar-agent_9.8.7_linux_arm64.tar.gz",
            "terraform-provider-serviceradar_9.8.7_linux_amd64.tar.gz",
            "terraform-provider-serviceradar_9.8.7_linux_arm64.tar.gz",
            "serviceradar-agent-9.8.7-1.x86_64.rpm", "serviceradar-agent-9.8.7-1.aarch64.rpm",
        )
        common = [
            {"name": name, "size": 100} for name in (
                *installables,
                "serviceradar-agent-release-manifest.json", "serviceradar-agent-release-manifest.sig",
                "SHA256SUMS", "SHA256SUMS.sigstore.json",
                "docs-bundle-9.8.7.tar",
                *(f"{name}.sha256" for name in installables),
            )
        ]
        for version, prerelease in (("9.8.7-rc.1", "false"), ("9.8.7", "true")):
            with self.subTest(version=version, prerelease=prerelease):
                preview = [dict(a, name=a["name"].replace("9.8.7", version)) for a in common]
                result, output = self.run_asset_verification("failure", preview, version, prerelease)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(output, "release_id=123\n")

        spk = "ServiceRadar-9.8.7-0001.spk"
        stable = (spk, f"{spk}.sha256")
        common.extend({"name": name, "size": 100} for name in stable)
        installer = {"name": "serviceradar-agent_9.8.7_darwin_arm64.pkg", "size": 100}
        installer_sum = {"name": "serviceradar-agent_9.8.7_darwin_arm64.pkg.sha256", "size": 100}
        provenance = {"name": "serviceradar-agent_9.8.7_darwin_arm64.provenance.json", "size": 100}
        missing = "Missing or duplicate required release asset"
        unchecked = "Release assets published without a .sha256 sidecar"
        without = lambda name: [a for a in common if a["name"] != name]
        cases = [
            (status, common, None) for status in ("failure", "cancelled", "skipped")
        ] + [
            ("success", common + [installer, installer_sum, provenance], None),
            ("success", common + [installer, provenance], unchecked),
            ("success", common + [installer, installer_sum], missing),
            ("success", common + [provenance], missing),
            ("failure", common[1:], missing),
            ("failure", common + [common[0]], missing),
            ("failure", without("SHA256SUMS"), missing),
            ("failure", without("SHA256SUMS.sigstore.json"), missing),
            ("failure", without("docs-bundle-9.8.7.tar"), missing),
            ("failure", without("serviceradar-compose-9.8.7.tar.gz"), missing),
            ("failure", without("serviceradar-compose-9.8.7.tar.gz.sha256"), unchecked),
            ("failure", without("serviceradar-agent_9.8.7_amd64.deb.sha256"), unchecked),
            ("failure", without("terraform-provider-serviceradar_9.8.7_linux_amd64.tar.gz"), missing),
            ("failure", without("terraform-provider-serviceradar_9.8.7_linux_amd64.tar.gz.sha256"), unchecked),
        ]
        for name in stable:
            empty = {"name": name, "size": 0}
            cases.extend([
                ("failure", without(name), name),
                ("failure", without(name) + [empty], name),
                ("failure", common + [empty], name),
                ("failure", common + [{"name": name, "size": 100}], name),
            ])
        for status, assets, rejection in cases:
            with self.subTest(status=status, assets=[a["name"] for a in assets]):
                result, output = self.run_asset_verification(status, assets)
                if rejection is None:
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertEqual(output, "release_id=123\n")
                else:
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertIn(rejection, result.stderr)
                    self.assertEqual(output, "")

    def run_parallel_asset_wait(self, curl_responses, gh_runs_by_workflow=None, gh_exit=0):
        step = next(s for s in self.release["jobs"]["finalize"]["steps"]
                    if s.get("id") == "parallel_assets")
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
            env = dict(
                os.environ,
                PATH=f"{root}:{os.environ['PATH']}",
                RELEASE_TAG="v9.8.7",
                RELEASE_COMMIT="a" * 40,
                RELEASE_ID="123",
                PARALLEL_ASSET_WAIT_TIMEOUT_SECONDS="2",
                PARALLEL_ASSET_POLL_SECONDS="1",
                PARALLEL_ASSET_WORKFLOW_CHECK_SECONDS="1",
                GITHUB_OUTPUT=str(output),
                GITHUB_REPOSITORY="example/release-fixture",
                GITHUB_TOKEN="invented-test-token",
            )
            result = subprocess.run(["bash", "-c", step["run"]], env=env, capture_output=True,
                                    text=True, timeout=20)
            return result, output.read_text() if output.exists() else ""

    def test_parallel_asset_wait_fails_fast_when_sibling_workflow_failed(self):
        all_assets = [
            "serviceradar-native-addon-index.json",
            "serviceradar-wasm-plugin-index.json",
            "serviceradar-pack-index.json",
            "serviceradar-source-security.tar.gz",
            "serviceradar-image-security-v9.8.7.tar.gz",
        ]
        mappings = (
            ("serviceradar-native-addon-index.json", "native-addons.yml", "Publish Native Add-ons"),
            ("serviceradar-wasm-plugin-index.json", "wasm-plugins.yml", "Publish Wasm Plugins"),
            ("serviceradar-source-security.tar.gz", "source-security.yml", "Source Security Scan"),
            ("serviceradar-image-security-v9.8.7.tar.gz", "image-security.yml", "Image Security Scan"),
        )
        for asset, workflow_file, workflow_name in mappings:
            release = {
                "id": 123,
                "tag_name": "v9.8.7",
                "draft": True,
                "assets": [{"name": name, "size": 100} for name in all_assets if name != asset],
            }
            for conclusion in ("failure", "cancelled", "timed_out"):
                run_url = f"https://github.com/example/release-fixture/actions/runs/9001"
                with self.subTest(workflow=workflow_file, conclusion=conclusion):
                    result, output = self.run_parallel_asset_wait(
                        [release],
                        gh_runs_by_workflow={
                            workflow_file: {
                                "workflow_runs": [{
                                    "id": 9001,
                                    "head_branch": "v9.8.7",
                                    "status": "completed",
                                    "conclusion": conclusion,
                                    "created_at": "2026-01-01T00:00:00Z",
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
        all_assets = [
            "serviceradar-native-addon-index.json",
            "serviceradar-wasm-plugin-index.json",
            "serviceradar-pack-index.json",
            "serviceradar-source-security.tar.gz",
            "serviceradar-image-security-v9.8.7.tar.gz",
        ]
        missing = {
            "id": 123,
            "tag_name": "v9.8.7",
            "draft": True,
            "assets": [{"name": name, "size": 100} for name in all_assets if name != "serviceradar-wasm-plugin-index.json"],
        }
        complete = {
            "id": 123,
            "tag_name": "v9.8.7",
            "draft": True,
            "assets": [{"name": name, "size": 100} for name in all_assets],
        }
        cases = (
            ("gh_api_error", {}, 22),
            ("no_runs_yet", {"wasm-plugins.yml": {"workflow_runs": []}}, 0),
            ("wrong_branch", {"wasm-plugins.yml": {"workflow_runs": [{
                "id": 1, "head_branch": "staging", "status": "completed",
                "conclusion": "failure", "created_at": "2026-01-01T00:00:00Z",
                "html_url": "https://github.com/example/release-fixture/actions/runs/1",
            }]}}, 0),
            ("newer_in_progress", {"wasm-plugins.yml": {"workflow_runs": [
                {"id": 1, "head_branch": "v9.8.7", "status": "completed",
                 "conclusion": "failure", "created_at": "2026-01-01T00:00:00Z",
                 "html_url": "https://github.com/example/release-fixture/actions/runs/1"},
                {"id": 2, "head_branch": "v9.8.7", "status": "in_progress",
                 "conclusion": None, "created_at": "2026-01-01T00:05:00Z",
                 "html_url": "https://github.com/example/release-fixture/actions/runs/2"},
            ]}}, 0),
            ("newer_queued", {"wasm-plugins.yml": {"workflow_runs": [
                {"id": 1, "head_branch": "v9.8.7", "status": "completed",
                 "conclusion": "cancelled", "created_at": "2026-01-01T00:00:00Z",
                 "html_url": "https://github.com/example/release-fixture/actions/runs/1"},
                {"id": 2, "head_branch": "v9.8.7", "status": "queued",
                 "conclusion": None, "created_at": "2026-01-01T00:05:00Z",
                 "html_url": "https://github.com/example/release-fixture/actions/runs/2"},
            ]}}, 0),
            ("newer_success", {"wasm-plugins.yml": {"workflow_runs": [
                {"id": 1, "head_branch": "v9.8.7", "status": "completed",
                 "conclusion": "failure", "created_at": "2026-01-01T00:00:00Z",
                 "html_url": "https://github.com/example/release-fixture/actions/runs/1"},
                {"id": 2, "head_branch": "v9.8.7", "status": "completed",
                 "conclusion": "success", "created_at": "2026-01-01T00:05:00Z",
                 "html_url": "https://github.com/example/release-fixture/actions/runs/2"},
            ]}}, 0),
        )
        for label, runs, gh_exit in cases:
            with self.subTest(case=label):
                result, output = self.run_parallel_asset_wait([missing, complete], runs, gh_exit)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(output, "release_id=123\n")



if __name__ == "__main__":
    unittest.main()
