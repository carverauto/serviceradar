#!/usr/bin/env python3
"""Protected release contract of the external Wasm plugin workflow, checked on the parsed YAML.

This is a contract on the structure of the workflow, not a run of it. A required command is
recognised only at the start of a shell line, after keywords, assignments and known wrappers.
"""

import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import unittest

import yaml


ROOT = Path(__file__).absolute().parents[1]
WORKFLOW = ROOT / ".github/workflows/external-wasm-plugin.yml"
BRACKET_ACCESS = re.compile(r"""\[\s*(['"])([^'"]*)\1\s*\]""")
CALLER_CONTEXT = re.compile(r"(?<![\w.])(needs|inputs|github\.event)\b")
ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")
KEYWORDS = {"if", "elif", "while", "until", "then", "else", "do", "!", "time", "exec"}
WRAPPERS = {"bash", "sh", "python3"}
HARBOR_WRAPPER = "${HARBOR_PUBLISH_TOOL}"
HARBOR_MODES = {"build", "protected"}
RELEASE_REFS = "^refs/heads/(staging|main)$"
PLUGIN_REPOSITORY = "^carverauto/serviceradar-plugin-[a-z0-9]+([a-z0-9-]*[a-z0-9])?$"
READ_TOKEN = "EXTERNAL_PLUGIN_GITHUB_READ_TOKEN"
PUBLISH_TOKEN = "EXTERNAL_PLUGIN_GITHUB_PUBLISH_TOKEN"
SIGNING_MATERIAL = {"PLUGIN_UPLOAD_SIGNING_PRIVATE_KEY", "COSIGN_KEY_REF", PUBLISH_TOKEN}
VALIDATOR = "validate-external-wasm-plugin-bundle.py"
PUSH = "publish_plugin.sh"
SIGN = "sign-wasm-plugin-publish.sh"
VERIFY = "verify-wasm-plugin-publish.sh"
INDEX = "generate-wasm-plugin-import-index.sh"
RELEASE = "publish-external-wasm-plugin-release.sh"
BUILD_OUTPUTS = {
    "needs.build.outputs.source_commit": "a" * 40,
    "needs.build.outputs.plugin_version": "0.1.0",
}


def expressions(text):
    """Spans and bodies of ${{ }} expressions; `}}` inside an Actions string literal does not end one."""
    text, found, start = str(text), [], str(text).find("${{")
    while start != -1:
        index, quoted = start + 3, False
        while index < len(text):
            if quoted and text[index] == "'":
                if text[index + 1:index + 2] == "'":
                    index += 2
                    continue
                quoted = False
            elif not quoted and text[index] == "'":
                quoted = True
            elif not quoted and text.startswith("}}", index):
                break
            index += 1
        else:
            raise ValueError(f"unterminated expression in {text!r}")
        found.append((start, index + 2, text[start + 3:index]))
        start = text.find("${{", index + 2)
    return found


def normalize(expression):
    """Context access as the runner resolves it: case-insensitive, brackets equal to dots."""
    return BRACKET_ACCESS.sub(lambda match: "." + match.group(2), expression).lower()


def render(text, values):
    """Expand expressions as the Actions runner does before it starts the shell."""
    parts, last = [], 0
    for start, end, body in expressions(text):
        parts += [text[last:start], values[normalize(body.strip())]]
        last = end
    return "".join(parts) + text[last:]


def caller_expansions(text):
    return [body.strip() for _, _, body in expressions(text) if CALLER_CONTEXT.search(normalize(body))]


def strings(value):
    if isinstance(value, dict):
        for key, item in value.items():
            yield from strings(key)
            yield from strings(item)
    elif isinstance(value, list):
        for item in value:
            yield from strings(item)
    elif isinstance(value, str):
        yield value


def secret_names(value):
    return {
        name.upper()
        for text in strings(value)
        for _, _, body in expressions(text)
        for name in re.findall(r"secrets\.([\w-]+)", normalize(body))
    }


def command_lines(step):
    """Each shell command of an unconditional step as [program, *arguments]."""
    if "if" in step:
        return []
    commands = []
    for line in str(step.get("run", "")).replace("\\\n", " ").splitlines():
        try:
            words = shlex.split(line, comments=True)
        except ValueError:
            continue
        words = [word[:-1] if word.endswith(";") and word != ";" else word for word in words]
        while words and (words[0] in KEYWORDS | WRAPPERS or ASSIGNMENT.match(words[0])):
            words.pop(0)
        if words[:1] == [HARBOR_WRAPPER]:
            words = words[2:] if words[1:2] and words[1] in HARBOR_MODES else words[1:]
        if words:
            commands.append(words)
    return commands


def calls(step, program):
    return [words[1:] for words in command_lines(step) if os.path.basename(words[0]) == program]


def matches_pattern(arguments, pattern):
    return any(arguments[i:i + 2] == ["=~", pattern] for i in range(len(arguments)))


class ReleaseWorkflowTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        cls.build = cls.workflow["jobs"]["build"]
        cls.publish = cls.workflow["jobs"]["publish"]

    def step_calling(self, job, program, accepts=lambda arguments: True):
        """Index of the first unconditional step of job with a command line running program."""
        for index, step in enumerate(job["steps"]):
            if any(accepts(arguments) for arguments in calls(step, program)):
                return index
        self.fail(f"no unconditional step runs {program!r} as required")

    def received(self, job):
        """Environment names a step of job can see and secrets any expression of job reads."""
        names = set(self.workflow.get("env", {})) | set(job.get("env", {}))
        for step in job["steps"]:
            names |= set(step.get("env", {}))
        return names | secret_names([self.workflow.get("env", {}), job])

    def test_publication_is_dispatched_with_a_plugin_repository(self):
        triggers = self.workflow.get("on", self.workflow.get(True))
        self.assertIn("plugin_repository", triggers["workflow_dispatch"]["inputs"])

    def test_build_job_gates_ref_repository_and_provenance(self):
        for pattern in (RELEASE_REFS, PLUGIN_REPOSITORY):
            with self.subTest(pattern=pattern):
                self.step_calling(self.build, "[[", lambda arguments: matches_pattern(arguments, pattern))
        self.step_calling(self.build, "git",
                          lambda arguments: {"merge-base", "--is-ancestor"} <= set(arguments))

    def test_build_job_bundles_the_declared_resource_directories(self):
        def resource_loop(arguments):
            listed = arguments[arguments.index("in") + 1:] if "in" in arguments else []
            return (listed[:-1] if listed[-1:] == ["do"] else listed) == ["docs", "display", "schemas"]

        self.step_calling(self.build, "for", resource_loop)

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
        signing = self.publish["steps"][self.step_calling(self.publish, SIGN)]
        self.assertEqual(signing["env"]["OPENBAO_SIGNING_ALLOWED_REFS_REGEX"], RELEASE_REFS)
        self.step_calling(self.publish, PUSH, lambda arguments: any(
            arguments[i:i + 2] == ["--commit-sha", "${SOURCE_COMMIT}"] for i in range(len(arguments))
        ))
        release = self.publish["steps"][self.step_calling(self.publish, RELEASE)]
        self.assertEqual(release["env"][PUBLISH_TOKEN], f"${{{{ secrets.{PUBLISH_TOKEN} }}}}")

    def test_release_is_published_after_validation_signing_and_verification(self):
        release = self.step_calling(self.publish, RELEASE)
        for program in (VALIDATOR, SIGN, VERIFY, INDEX):
            with self.subTest(program=program):
                self.assertLess(self.step_calling(self.publish, program), release)

    def test_build_job_receives_no_signing_material(self):
        self.assertEqual(self.received(self.build) & SIGNING_MATERIAL, set())

    def test_publisher_never_receives_the_checkout_only_token(self):
        self.assertNotIn(READ_TOKEN, self.received(self.publish))

    def test_build_job_runs_no_code_from_the_external_repository(self):
        # A prohibition reads the whole run text, comments included: a false alarm is the safe side.
        for step in self.build["steps"]:
            run = str(step.get("run", ""))
            with self.subTest(step=step.get("name")):
                for fragment in ("go test", "make ", "/external-plugin/scripts/"):
                    self.assertNotIn(fragment, run)

    def test_publish_run_blocks_do_not_expand_values_from_other_jobs_or_inputs(self):
        for step in self.publish["steps"]:
            with self.subTest(step=step.get("name")):
                self.assertEqual(caller_expansions(step.get("run", "")), [],
                                 "pass these values through env")

    def test_caller_context_is_recognised_in_any_spelling(self):
        for expression in ("needs.build.outputs.plugin_id", "github['event'].inputs.plugin_tag",
                           "GITHUB.EVENT.inputs.plugin_tag", 'NEEDS["build"].outputs.plugin_id',
                           "inputs.plugin_tag",
                           """format('{{"id":"{0}"}}', needs.build.outputs.plugin_id)"""):
            with self.subTest(expression=expression):
                self.assertTrue(caller_expansions(f'echo "${{{{ {expression} }}}}"'))
        for expression in ("runner.temp", "steps.signature_tool.outputs.path", "github.run_id"):
            with self.subTest(expression=expression):
                self.assertEqual(caller_expansions(f'echo "${{{{ {expression} }}}}"'), [])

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
