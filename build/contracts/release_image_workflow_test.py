"""Exercise image routing and scan workflows with synthetic inputs."""

import base64
import os
import json
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import unittest

import yaml


ROOT = (
    Path(os.environ["TEST_SRCDIR"]) / os.environ["TEST_WORKSPACE"]
    if "TEST_SRCDIR" in os.environ
    else Path(__file__).resolve().parents[2]
)


def _write_executables(directory, bodies):
    for name, body in bodies.items():
        path = directory / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + body + "\n")
        path.chmod(0o755)


# Scanner fakes for a host with no docker daemon, shared by the step and job harnesses.
SCANNER_FAKES = {
    # Like `syft scan registry:<ref> ...`: fail for an image it cannot catalog.
    "syft": 'for failing in ${SYFT_FAILS}; do [[ "$2" == "registry:${failing}" ]] && exit 1; done; exit 0',
    # Like `crane pull <ref> <tarball>`: write the tarball, or fail for an image the
    # registry cannot serve.
    "crane": textwrap.dedent("""\
        if [[ "$1" == auth ]]; then cat >/dev/null; exit 0; fi
        [[ "$1" == pull ]] || exit 2
        for failing in ${CRANE_FAILS}; do [[ "$2" == "${failing}" ]] && exit 1; done
        : > "$3"
    """),
    # Like osv-scanner: a registry reference needs dockerd, which this host lacks
    # (127); an archive is scanned and reports the image's result.
    "osv-scanner": textwrap.dedent("""\
        echo "$*" >> "${OSV_CALLS}"
        archive=""; out=""
        while [[ $# -gt 0 ]]; do
          case "$1" in --archive) archive="$2"; shift ;; --output-file) out="$2"; shift ;; esac
          shift
        done
        [[ -n "${archive}" && -f "${archive}" ]] || exit 127
        echo '{"results":[]}' > "${out}"
        name="$(basename "${archive}" .tar)"
        exit "$(python3 -c 'import json,os,sys; print(json.loads(os.environ["OSV_EXITS"])[sys.argv[1]])' "${name}")"
    """),
}


def _read_command_file(path):
    """Parse a GITHUB_OUTPUT/GITHUB_ENV file: `name=value` and `name<<DELIMITER` blocks."""
    values, lines = {}, iter(path.read_text().splitlines())
    for line in lines:
        if not line:
            continue
        name, sep, value = line.partition("=")
        if "<<" in name or not sep:
            name, delimiter = line.split("<<", 1)
            body = []
            for body_line in lines:
                if body_line == delimiter:
                    break
                body.append(body_line)
            else:
                raise AssertionError(f"unterminated multiline value {name}")
            value = "\n".join(body)
        values[name] = value
    return values


def _run_job(job, *, workspace, trees, context, env):
    """Run a job's steps in order, modelling only the runner behavior this workflow uses.

    `trees` maps a checkout's resolved `ref` (None: the workflow's own commit) to
    the source tree actions/checkout places at the step's `path`. Returns the
    name and result of the first failing step, or (None, None).
    """
    outputs = {}

    def evaluate(value):
        def resolve(match):
            expression = match.group(1)
            step_output = re.fullmatch(r"steps\.([\w-]+)\.outputs\.([\w-]+)", expression)
            if step_output:
                return outputs[step_output.group(1)][step_output.group(2)]
            if expression not in context:
                raise AssertionError(f"expression not modelled by this harness: {expression}")
            return context[expression]
        return re.sub(r"\$\{\{\s*(.*?)\s*\}\}", resolve, value)

    github_env = Path(env["RUNNER_TEMP"]) / "github_env"
    github_env.touch()
    job_env = {name: evaluate(value) for name, value in job.get("env", {}).items()}
    for index, step in enumerate(job["steps"]):
        if "if" in step:
            raise AssertionError(f"conditional step not modelled: {step['name']}")
        uses = step.get("uses", "")
        if uses.startswith("actions/checkout@"):
            with_ = {name: evaluate(value) for name, value in step.get("with", {}).items()}
            ref = with_.get("ref") or None
            if ref not in trees:
                raise AssertionError(f"checkout of unmodelled ref {ref!r}")
            target = workspace / with_.get("path", "")
            # actions/checkout cleans its path, so a later root checkout would erase
            # an earlier one placed beneath it.
            if target.exists():
                shutil.rmtree(target)
            shutil.copytree(trees[ref], target, symlinks=True)
            continue
        if uses:
            raise AssertionError(f"action not modelled: {uses}")
        github_output = Path(env["RUNNER_TEMP"]) / f"github_output_{index}"
        github_output.touch()
        step_env = dict(env)
        step_env.update(job_env)
        step_env.update(_read_command_file(github_env))
        step_env.update({name: evaluate(value) for name, value in step.get("env", {}).items()})
        step_env.update(GITHUB_ENV=str(github_env), GITHUB_OUTPUT=str(github_output))
        result = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", step["run"]],
                                cwd=workspace / step.get("working-directory", ""), env=step_env,
                                capture_output=True, text=True, timeout=60)
        if result.returncode != 0:
            return step["name"], result
        if "id" in step:
            outputs[step["id"]] = _read_command_file(github_output)
    return None, None


class ReleaseImagePublicationRoutingTest(unittest.TestCase):
    """Execute the release image step; record which Harbor project each registry check reads."""

    COMMIT = "c" * 40
    TAG = "v9.8.7"

    @classmethod
    def setUpClass(cls):
        workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
        cls.step = next(step for job in workflow["jobs"].values() for step in job.get("steps", [])
                        if step.get("name") == "Publish container images")

    def run_step(self, *, already_built):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workspace, runner, lifecycle, bin_dir = (root / name for name in ("workspace", "runner", "lifecycle", "bin"))
            for path in (workspace / "scripts/ci", runner, bin_dir):
                path.mkdir(parents=True)
            (workspace / "scripts/ci/prepare-openbao-cosign-env.sh").write_text(":\n")
            for role in ("build", "promotion"):
                (lifecycle / role).mkdir(parents=True)
                (lifecycle / role / "config.json").write_text(json.dumps({"auths": {"registry.carverauto.dev": {
                    "auth": base64.b64encode(f"{role}:synthetic-password".encode()).decode()}}}))
            tool = lifecycle / "tool/k8s/harbor/promote-artifacts.py"
            tool.parent.mkdir(parents=True)
            tool.write_text("# synthetic capacity check\n")
            calls, built = root / "calls", root / "built"
            if already_built:
                built.touch()
            recorder = 'printf "%s %s %s\\n" "$(basename "$0")" "${OCI_PROJECT}" "$*" >> "${CALLS}"\n'
            _write_executables(runner, {
                "check-oci-image-tags-exist.sh": recorder + '[[ -e "${BUILT}" ]]\n',
                "sign-oci-publish.sh": recorder,
                "verify-oci-publish.sh": recorder,
            })
            _write_executables(bin_dir, {
                "oras": "exit 0",
                "python3": textwrap.dedent(f"""\
                    case "$2" in
                      push-images) touch "${{BUILT}}"; printf "%s - %s\\n" "$2" "${{*:3}}" >> "${{CALLS}}" ;;
                      promote) printf "%s - %s\\n" "$2" "${{*:3}}" >> "${{CALLS}}" ;;
                      *) exec {sys.executable} "$@" ;;
                    esac
                """),
            })
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", RUNNER_TEMP=str(runner),
                       RELEASE_TAG=self.TAG, RELEASE_COMMIT=self.COMMIT, OCI_PROJECT="serviceradar",
                       HARBOR_LIFECYCLE_DIR=str(lifecycle), CALLS=str(calls), BUILT=str(built),
                       HARBOR_PUBLISH_TOOL=str(ROOT / "scripts/ci/harbor-publish.py"))
            result = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", self.step["run"]],
                                    cwd=workspace, env=env, capture_output=True, text=True, timeout=60)
            return result, calls.read_text().splitlines() if calls.exists() else []

    def expected(self, *, pushed):
        tags = f"latest sha-{self.COMMIT} {self.TAG}"
        check = f"check-oci-image-tags-exist.sh serviceradar-builds sha-{self.COMMIT} {self.TAG} latest"
        before = [check, f"push-images - --tag {self.TAG}"] if pushed else [check]
        return before + [
            check,
            "sign-oci-publish.sh serviceradar-builds ",
            f"verify-oci-publish.sh serviceradar-builds {tags}",
            "promote - --kind images " + " ".join(f"--tag {tag}" for tag in tags.split()),
            f"verify-oci-publish.sh serviceradar {tags}",
        ]

    def test_new_release_checks_build_storage_then_verifies_protected_copy(self):
        result, calls = self.run_step(already_built=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, self.expected(pushed=True))

    def test_retry_with_matching_build_tags_skips_push_and_still_promotes(self):
        result, calls = self.run_step(already_built=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, self.expected(pushed=False))


class ImageSecurityManualRescanTest(unittest.TestCase):
    """Run the whole scan job as a manual retry of an older tag from a newer commit.

    The tag's tree predates the current scanner tooling: like every release cut
    before the crane-based scan, it has no install-crane.sh. The two trees also
    list different images, because images are added and removed between releases.
    """

    TAG = "v9.8.7"
    REGISTRY = "registry.example.test/sr"
    TAG_TOOLS = ("install-oras.sh", "install-syft.sh", "install-osv-scanner.sh",
                 "upload-forgejo-release-asset.sh")
    WORKFLOW_TOOLS = TAG_TOOLS + ("install-crane.sh",)

    def write_tree(self, root, label, tools, images):
        # Each tool records which tree it ran from; the real installers download binaries.
        _write_executables(root / "scripts", {
            tool: f'echo "{label} {tool} $*" >> "${{TOOL_CALLS}}"' for tool in tools})
        lister = root / "scripts/list-publishable-oci-repositories.sh"
        shutil.copyfile(ROOT / "scripts/list-publishable-oci-repositories.sh", lister)
        lister.chmod(0o755)
        inventory = root / "docker/images/image_inventory.bzl"
        inventory.parent.mkdir(parents=True)
        # A Dockerfile image is published outside releases, so the tag never carries it.
        inventory.write_text("PUBLISHABLE_IMAGES = [\n" + "".join(
            f'    {{"image": "{image}_image", "repository": "{self.REGISTRY}/{image}"}},\n'
            for image in images) + "]\n\nDOCKERFILE_IMAGES = [\n"
            '    {"repository": "example-runner", "dockerfile": "Dockerfile", "context": "."},\n]\n')
        return root

    def test_rescan_runs_current_tooling_against_the_tags_published_images(self):
        workflow = yaml.load((ROOT / ".github/workflows/image-security.yml").read_text(), Loader=yaml.BaseLoader)
        tag_images = ("alpha", "beta", "delta")  # delta was removed after the tag
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            tag_tree = self.write_tree(root / "tag", "tag", self.TAG_TOOLS, tag_images)
            workflow_tree = self.write_tree(root / "workflow", "workflow", self.WORKFLOW_TOOLS,
                                            ("alpha", "beta", "gamma"))  # gamma was added after it
            bin_dir, workspace, runner_temp = root / "bin", root / "workspace", root / "runner-temp"
            for path in (workspace, runner_temp):
                path.mkdir()
            _write_executables(bin_dir, dict(SCANNER_FAKES, **{
                # Harbor serves only the images published at the tag.
                "oras": textwrap.dedent("""\
                    if [[ "$1" == login ]]; then cat >/dev/null; exit 0; fi
                    [[ "$1 $2" == "manifest fetch" ]] || exit 2
                    for published in ${PUBLISHED}; do [[ "$3" == "${published}" ]] && exit 0; done
                    exit 1
                """),
                "curl": "exit 0",  # the draft release exists
                "sleep": "exit 0",
            }))
            tool_calls, osv_calls = root / "tool_calls", root / "osv_calls"
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", RUNNER_TEMP=str(runner_temp),
                       GITHUB_STEP_SUMMARY=str(root / "summary"), GITHUB_REPOSITORY="example/release-fixture",
                       GITHUB_EVENT_NAME="workflow_dispatch", GITHUB_REF="refs/heads/staging",
                       TOOL_CALLS=str(tool_calls), OSV_CALLS=str(osv_calls), CRANE_FAILS="", SYFT_FAILS="",
                       COPYFILE_DISABLE="1",  # keep macOS bsdtar from adding ._ metadata entries
                       OSV_EXITS=json.dumps({"alpha": 0, "beta": 1, "delta": 0}),
                       PUBLISHED=" ".join(f"{self.REGISTRY}/{image}:{self.TAG}" for image in tag_images))
            context = {
                "inputs.tag": self.TAG,
                "github.event_name == 'workflow_dispatch' && github.event.inputs.tag || ''": self.TAG,
                "github.token": "invented-test-token",
                "secrets.HARBOR_READ_ROBOT_USERNAME": "invented-robot",
                "secrets.HARBOR_READ_ROBOT_SECRET": "invented-robot-secret",
            }
            failed, result = _run_job(workflow["jobs"]["image-security"], workspace=workspace,
                                      trees={None: workflow_tree, self.TAG: tag_tree},
                                      context=context, env=env)
            self.assertIsNone(failed, failed and f"{failed}: {result.stdout}{result.stderr}")

            bundle = workspace / f"out/security/serviceradar-image-security-{self.TAG}.tar.gz"
            with tarfile.open(bundle) as archive:
                reports = sorted(Path(name).name for name in archive.getnames() if name.endswith(".osv.json"))
            self.assertEqual(reports, [f"{image}.osv.json" for image in tag_images])
            calls = tool_calls.read_text().splitlines()
            self.assertEqual({call.split()[0] for call in calls}, {"workflow"}, calls)
            self.assertIn(f"workflow upload-forgejo-release-asset.sh {self.TAG} "
                          f"out/security/serviceradar-image-security-{self.TAG}.tar.gz", calls)


class ImageSecurityScanStepTest(unittest.TestCase):
    """Run the image scan step against fake scanners on a host with no docker daemon."""

    REPOSITORIES = ("registry.example.test/sr/alpha", "registry.example.test/sr/beta")

    @classmethod
    def setUpClass(cls):
        workflow = yaml.load((ROOT / ".github/workflows/image-security.yml").read_text(), Loader=yaml.BaseLoader)
        steps = workflow["jobs"]["image-security"]["steps"]
        cls.step = next(s for s in steps if s["name"] == "Generate image SBOMs and OSV reports")

    def run_scan(self, osv_exit_by_image, failing_pulls=(), failing_sboms=()):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bin_dir, work, runner_temp = root / "bin", root / "work", root / "runner-temp"
            for path in (bin_dir, work, runner_temp):
                path.mkdir(parents=True)
            _write_executables(bin_dir, SCANNER_FAKES)
            github_env, calls = root / "github_env", root / "osv_calls"
            github_env.touch()
            calls.touch()
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", RELEASE_TAG="v9.8.7",
                       RELEASE_REPOSITORIES="\n".join(self.REPOSITORIES), RUNNER_TEMP=str(runner_temp), GITHUB_ENV=str(github_env), OSV_CALLS=str(calls),
                       OSV_EXITS=json.dumps(osv_exit_by_image), CRANE_FAILS=" ".join(failing_pulls),
                       SYFT_FAILS=" ".join(failing_sboms))
            result = subprocess.run(["bash", "-c", self.step["run"]], cwd=work, env=env,
                                    capture_output=True, text=True, timeout=20)
            return result, github_env.read_text(), calls.read_text().splitlines()

    def test_scans_archives_and_reports_findings_without_a_docker_daemon(self):
        for exits, reported in (({"alpha": 0, "beta": 0}, "OSV_EXIT=0\n"),
                                ({"alpha": 1, "beta": 0}, "OSV_EXIT=1\n")):
            with self.subTest(exits=exits):
                result, github_env, calls = self.run_scan(exits)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(len(calls), 2)
                self.assertEqual(github_env, reported)

    def test_scanner_error_fails_the_scan_instead_of_counting_as_findings(self):
        result, github_env, _ = self.run_scan({"alpha": 0, "beta": 127})
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Image scan failed for registry.example.test/sr/beta:v9.8.7: osv-scanner exited 127",
                      result.stderr)
        self.assertNotIn("OSV_EXIT", github_env)

    def failure_lines(self, result):
        return [line for line in result.stderr.splitlines() if line.startswith("Image scan failed for")]

    def test_failed_image_fetch_fails_the_scan_after_scanning_the_other_images(self):
        result, github_env, calls = self.run_scan({"alpha": 0, "beta": 0},
                                                  failing_pulls=("registry.example.test/sr/alpha:v9.8.7",))
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual([Path(call.split("--archive ")[1].split()[0]).name for call in calls], ["beta.tar"])
        self.assertEqual(self.failure_lines(result),
                         ["Image scan failed for registry.example.test/sr/alpha:v9.8.7: crane pull exited 1"])
        self.assertNotIn("OSV_EXIT", github_env)

    def test_failed_sbom_fails_the_scan_but_still_scans_every_image(self):
        result, github_env, calls = self.run_scan({"alpha": 0, "beta": 0},
                                                  failing_sboms=("registry.example.test/sr/alpha:v9.8.7",))
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len(calls), 2)
        self.assertEqual(self.failure_lines(result),
                         ["Image scan failed for registry.example.test/sr/alpha:v9.8.7: syft exited 1"])
        self.assertNotIn("OSV_EXIT", github_env)

if __name__ == "__main__":
    unittest.main()
