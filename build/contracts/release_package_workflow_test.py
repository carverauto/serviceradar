"""Execute the release package step against synthetic Git trees; never publish."""

import os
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

    def test_retry_uses_workflow_verifier_without_changing_the_tagged_checkout(self):
        jobs = yaml.load((ROOT / ".github/workflows/release.yml").read_text(), Loader=yaml.BaseLoader)["jobs"]
        verifier = self.repo / "build/release/draft_assets.jq"
        verifier.parent.mkdir(parents=True)
        verifier.write_text(".assets | length\n")
        self.git("add", "build")
        self.git("commit", "-qm", "synthetic workflow verifier")
        self.env["GITHUB_WORKFLOW_SHA"] = self.git("rev-parse", "HEAD").strip()
        self.git("checkout", "-q", "--detach", "v9.8.7")

        for job, after in (("publish", "Publish release packages and agent manifest assets"),
                           ("finalize", "Wait for parallel release assets")):
            with self.subTest(job=job):
                steps = jobs[job]["steps"]
                load = next(s for s in steps if s.get("id") == "draft_verifier")
                names = [step.get("name") for step in steps]
                self.assertLess(names.index("Checkout release commit"), steps.index(load))
                self.assertLess(steps.index(load), names.index(after))
                subprocess.run(["bash", "-c", load["run"]], cwd=self.repo, env=self.env, check=True)
                staged = self.root / "draft_assets.jq"
                self.assertEqual(staged.read_text(), ".assets | length\n")
                staged.unlink()
                self.assertEqual(self.git("rev-parse", "HEAD").strip(), self.commit)
                self.assertFalse(verifier.exists())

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


def _job_runs(condition, results):
    """Evaluate the supported conjunctions for a non-draft, non-dry-run release."""
    expression = condition.strip()
    if expression.startswith("${{") and expression.endswith("}}"):
        expression = expression[3:-2]
    # A status function must opt out of Actions' implicit success() guard.
    # Otherwise even a transitive macOS failure skips the job.
    matches = True
    has_status_guard = False
    values = {f"needs.{job}.result": result for job, result in results.items()}
    if "publish" in results:
        values["needs.publish.outputs.dry_run"] = "false"
        values["needs.publish.outputs.draft"] = "false"
    for term in expression.split("&&"):
        term = term.strip()
        if re.fullmatch(r"!\s*cancelled\s*\(\s*\)", term):
            has_status_guard = True
            continue
        match = re.fullmatch(r"([\w.-]+)\s*(==|!=)\s*'([^']*)'", term)
        if not match or match[1] not in values:
            raise ValueError(f"Unsupported release job predicate: {term!r}")
        field, op, expected = match.groups()
        equal = values[field].casefold() == expected.casefold()
        if (op == "==" and not equal) or (op == "!=" and equal):
            matches = False
    return has_status_guard and matches


class ReleaseJobDependencyTest(unittest.TestCase):
    def test_failed_macos_installer_cannot_skip_jobs_downstream_of_it(self):
        # GitHub prefixes an `if` without a status function with `success() &&`, and
        # success() is false when any upstream job failed, transitively. Each job after
        # the optional macOS job must therefore opt out with !cancelled() and require
        # its other direct needs itself, or a macOS failure leaves the release a draft.
        jobs = yaml.load((ROOT / ".github/workflows/release.yml").read_text(), Loader=yaml.BaseLoader)["jobs"]

        def needs(name):
            value = jobs[name].get("needs", [])
            return [value] if isinstance(value, str) else list(value)

        def downstream_of_macos(name):
            return any(n == "macos" or downstream_of_macos(n) for n in needs(name))

        downstream = [name for name in jobs if downstream_of_macos(name)]
        self.assertIn("finalize", downstream)
        for name in downstream:
            condition = jobs[name].get("if", "")
            results = dict.fromkeys(needs(name), "success")
            if "macos" in results:
                with self.subTest(job=name, macos="success"):
                    self.assertTrue(_job_runs(condition, results), condition)
                results["macos"] = "failure"
            with self.subTest(job=name, macos="failure"):
                self.assertTrue(_job_runs(condition, results), condition)
            for required in sorted(set(results) - {"macos"}):
                for state in ("failure", "skipped", "cancelled"):
                    with self.subTest(job=name, required=required, state=state):
                        self.assertFalse(_job_runs(condition, {**results, required: state}), condition)


if __name__ == "__main__":
    unittest.main()
