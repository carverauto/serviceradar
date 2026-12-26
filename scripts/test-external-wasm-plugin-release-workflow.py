#!/usr/bin/env python3
"""Protected release contract of the external Wasm plugin workflow, checked on the parsed YAML."""

import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

import yaml


ROOT = Path(__file__).absolute().parents[1]
WORKFLOW = ROOT / ".github/workflows/external-wasm-plugin.yml"
EXPRESSION = re.compile(r"\$\{\{(.*?)\}\}", re.DOTALL)
BRACKET_ACCESS = re.compile(r"""\[\s*(['"])([^'"]*)\1\s*\]""")
CALLER_CONTEXT = re.compile(r"(?<![\w.])(needs|inputs|github\.event)\b")
RELEASE_REFS = "^refs/heads/(staging|main)$"
READ_TOKEN = "EXTERNAL_PLUGIN_GITHUB_READ_TOKEN"
PUBLISH_TOKEN = "EXTERNAL_PLUGIN_GITHUB_PUBLISH_TOKEN"
SIGNING_MATERIAL = ("PLUGIN_UPLOAD_SIGNING_PRIVATE_KEY", "COSIGN_KEY_REF", PUBLISH_TOKEN)
VALIDATOR = "validate-external-wasm-plugin-bundle.py"
VERIFY = "verify-wasm-plugin-publish.sh"
RELEASE = "publish-external-wasm-plugin-release.sh"
BUILD_OUTPUTS = {
    "needs.build.outputs.source_commit": "a" * 40,
    "needs.build.outputs.plugin_version": "0.1.0",
}


def normalize(expression):
    """Context access as the runner resolves it: case-insensitive, brackets equal to dots."""
    return BRACKET_ACCESS.sub(lambda match: "." + match.group(2), expression).lower()


def render(text, values):
    """Expand expressions as the Actions runner does before it starts the shell."""
    return EXPRESSION.sub(lambda match: values[normalize(match.group(1).strip())], text)


def active_run(step):
    """The step's shell text without comment lines, or "" when a condition can skip the step."""
    if "if" in step:
        return ""
    lines = str(step.get("run", "")).splitlines()
    return "\n".join(line for line in lines if not line.lstrip().startswith("#"))


def secret_names(value):
    return {
        name.upper()
        for expression in EXPRESSION.findall(str(value))
        for name in re.findall(r"secrets\.([\w-]+)", normalize(expression))
    }


class ReleaseWorkflowTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        cls.build = cls.workflow["jobs"]["build"]
        cls.publish = cls.workflow["jobs"]["publish"]

    def step_calling(self, job, fragment):
        """Index of the first unconditional step of job whose active shell text contains fragment."""
        for index, step in enumerate(job["steps"]):
            if fragment in active_run(step):
                return index
        self.fail(f"no unconditional step runs {fragment!r}")

    def effective_inputs(self, job):
        """Per step: the environment it receives (workflow, job, step) and its with: values."""
        for step in job["steps"]:
            env = {**self.workflow.get("env", {}), **job.get("env", {}), **step.get("env", {})}
            yield step, env, step.get("with", {})

    def test_publication_is_dispatched_with_a_plugin_repository(self):
        triggers = self.workflow.get("on", self.workflow.get(True))
        self.assertIn("plugin_repository", triggers["workflow_dispatch"]["inputs"])

    def test_build_job_gates_ref_repository_and_provenance(self):
        for fragment in (RELEASE_REFS, "^carverauto/serviceradar-plugin-[a-z0-9]",
                         'git -C "${plugin_root}" merge-base --is-ancestor',
                         "for resource_dir in docs display schemas"):
            with self.subTest(fragment=fragment):
                self.step_calling(self.build, fragment)

    def test_external_checkout_is_the_requested_tag_with_the_read_token_only(self):
        checkout = next(step for step in self.build["steps"] if "repository" in step.get("with", {}))
        self.assertNotIn("if", checkout)
        self.assertEqual(checkout["with"]["repository"], "${{ github.event.inputs.plugin_repository }}")
        self.assertEqual(checkout["with"]["ref"], "${{ github.event.inputs.plugin_tag }}")
        self.assertIs(checkout["with"]["persist-credentials"], False)
        self.assertEqual(checkout["with"]["token"],
                         "${{ secrets.EXTERNAL_PLUGIN_GITHUB_READ_TOKEN || github.token }}")

    def test_publisher_runs_protected_and_signs_only_from_release_refs(self):
        self.assertEqual(self.publish["runs-on"], "serviceradar-signing")
        self.assertEqual(self.publish["environment"], "release")
        self.assertEqual(self.publish["env"]["PLUGIN_UPLOAD_SIGNING_PRIVATE_KEY"],
                         "${{ secrets.PLUGIN_UPLOAD_SIGNING_PRIVATE_KEY }}")
        signing = self.publish["steps"][self.step_calling(self.publish, "sign-wasm-plugin-publish.sh")]
        self.assertEqual(signing["env"]["OPENBAO_SIGNING_ALLOWED_REFS_REGEX"], RELEASE_REFS)
        self.assertIn('--commit-sha "${SOURCE_COMMIT}"', active_run(signing))
        release = self.publish["steps"][self.step_calling(self.publish, RELEASE)]
        self.assertEqual(release["env"][PUBLISH_TOKEN], f"${{{{ secrets.{PUBLISH_TOKEN} }}}}")

    def test_release_is_published_after_validation_signing_and_verification(self):
        release = self.step_calling(self.publish, RELEASE)
        for fragment in (VALIDATOR, "sign-wasm-plugin-publish.sh", VERIFY,
                         "generate-wasm-plugin-import-index.sh"):
            with self.subTest(fragment=fragment):
                self.assertLess(self.step_calling(self.publish, fragment), release)

    def test_build_job_receives_no_signing_material(self):
        for step, env, options in self.effective_inputs(self.build):
            received = set(env) | secret_names(list(env.values()) + list(options.values()))
            with self.subTest(step=step.get("name")):
                self.assertEqual(received & set(SIGNING_MATERIAL), set())

    def test_publisher_never_receives_the_checkout_only_token(self):
        for step, env, options in self.effective_inputs(self.publish):
            received = set(env) | secret_names(list(env.values()) + list(options.values()))
            with self.subTest(step=step.get("name")):
                self.assertNotIn(READ_TOKEN, received)

    def test_build_job_runs_no_code_from_the_external_repository(self):
        for step in self.build["steps"]:
            run = str(step.get("run", ""))
            with self.subTest(step=step.get("name")):
                for fragment in ("go test", "make ", "/external-plugin/scripts/"):
                    self.assertNotIn(fragment, run)

    def test_publish_run_blocks_do_not_expand_values_from_other_jobs_or_inputs(self):
        for step in self.publish["steps"]:
            expanded = [
                expression.strip()
                for expression in EXPRESSION.findall(str(step.get("run", "")))
                if CALLER_CONTEXT.search(normalize(expression))
            ]
            with self.subTest(step=step.get("name")):
                self.assertEqual(expanded, [], "pass these values through env")

    def test_caller_context_is_recognised_in_any_spelling(self):
        for expression in ("needs.build.outputs.plugin_id", "github['event'].inputs.plugin_tag",
                           "GITHUB.EVENT.inputs.plugin_tag", 'NEEDS["build"].outputs.plugin_id',
                           "inputs.plugin_tag"):
            with self.subTest(expression=expression):
                self.assertTrue(CALLER_CONTEXT.search(normalize(expression)))
        for expression in ("runner.temp", "steps.signature_tool.outputs.path", "github.run_id"):
            with self.subTest(expression=expression):
                self.assertIsNone(CALLER_CONTEXT.search(normalize(expression)))

    def run_validation_step(self, plugin_id):
        """Run the bundle validation step; return its result and the validator's arguments."""
        step = self.publish["steps"][self.step_calling(self.publish, VALIDATOR)]
        values = {**BUILD_OUTPUTS, "needs.build.outputs.plugin_id": plugin_id}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "external-plugin-dist").mkdir()
            (root / "external-plugin-dist/example.metadata.json").write_text(
                '{"bundle_file": "example.zip"}\n', encoding="utf-8"
            )
            calls = root / "validator-arguments"
            fake_python = root / "bin/python3"
            fake_python.parent.mkdir()
            fake_python.write_text(
                '#!/usr/bin/env bash\nprintf \'%s\\n\' "$@" > "${VALIDATOR_ARGUMENTS}"\n',
                encoding="utf-8",
            )
            fake_python.chmod(0o755)
            env = {
                **os.environ,
                **{name: render(value, values) for name, value in step["env"].items()},
                "PATH": f"{fake_python.parent}:{os.environ['PATH']}",
                "VALIDATOR_ARGUMENTS": str(calls),
            }
            result = subprocess.run(
                ["bash", "-e", "-c", render(step["run"], values)],
                cwd=root, env=env, capture_output=True, text=True, timeout=20,
            )
            return result, calls.read_text(encoding="utf-8").splitlines() if calls.exists() else None

    def test_valid_plugin_id_reaches_the_validator(self):
        result, arguments = self.run_validation_step("example-inventory2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(arguments[arguments.index("--plugin-id") + 1], "example-inventory2")

    def test_malformed_plugin_id_is_rejected_before_the_validator_runs(self):
        for plugin_id in ("", "Example", "example_inventory", "example-", "example inventory",
                          "example\ninventory"):
            with self.subTest(plugin_id=plugin_id):
                result, arguments = self.run_validation_step(plugin_id)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Invalid external plugin id", result.stderr)
                self.assertIsNone(arguments)


if __name__ == "__main__":
    unittest.main()
