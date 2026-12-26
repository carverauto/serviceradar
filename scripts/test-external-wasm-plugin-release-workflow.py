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
EXPRESSION = re.compile(r"\$\{\{((?:'(?:[^']|'')*'|[^'}]|\}(?!\}))*)\}\}")
BRACKET_ACCESS = re.compile(r"""\[\s*(['"])([^'"]*)\1\s*\]""")
CALLER_CONTEXT = re.compile(r"(?<![\w.])(needs|inputs|github\.event)\b")
SHELL_TOKEN = re.compile(r"""'[^']*'?|"(?:\\.|[^"\\])*"?|\[\[.*?\]\]|&&|\|\||.""", re.DOTALL)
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


def normalize(expression):
    """Context access as the runner resolves it: case-insensitive, brackets equal to dots."""
    return BRACKET_ACCESS.sub(lambda match: "." + match.group(2), expression).lower()


def render(text, values):
    """Expand expressions as the Actions runner does before it starts the shell."""
    return EXPRESSION.sub(lambda match: values[normalize(match.group(1).strip())], text)


def caller_expansions(text):
    return [body.strip() for body in EXPRESSION.findall(str(text)) if CALLER_CONTEXT.search(normalize(body))]


def strings(value):
    if isinstance(value, dict):
        value = [*value.keys(), *value.values()]
    if isinstance(value, list):
        return [text for item in value for text in strings(item)]
    return [value] if isinstance(value, str) else []


def secret_names(value):
    return {
        name.upper()
        for text in strings(value)
        for body in EXPRESSION.findall(text)
        for name in re.findall(r"secrets\.([\w-]+)", normalize(body))
    }


def simple_commands(line):
    """Split one shell line at &&, ||, ; and | outside quotes and [[ ]]; drop a trailing comment."""
    parts, current = [], ""
    for token in SHELL_TOKEN.findall(line):
        if token in ("&&", "||", ";", "|"):
            parts, current = parts + [current], ""
        elif token == "#" and (not current or current[-1].isspace()):
            break
        else:
            current += token
    return parts + [current]


def shell_commands(run):
    """Each simple command of a run text, in order, as words; parts that cannot be split are skipped."""
    for line in str(run).replace("\\\n", " ").splitlines():
        for part in simple_commands(line):
            try:
                words = shlex.split(part)
            except ValueError:
                continue
            if words:
                yield words


def without_prefixes(words):
    while words and (words[0] in KEYWORDS or ASSIGNMENT.match(words[0])):
        words = words[1:]
    return words


def command_lines(step):
    """Each shell command of an unconditional step as [program, *arguments]."""
    if "if" in step:
        return []
    commands = []
    for words in shell_commands(step.get("run", "")):
        words = without_prefixes(words)
        while words and words[0] in WRAPPERS:
            words = words[1:]
        if words[:1] == [HARBOR_WRAPPER]:
            words = words[2:] if words[1:2] and words[1] in HARBOR_MODES else words[1:]
        if words:
            commands.append(words)
    return commands


def in_external_checkout(path):
    return "/external-plugin/" in path.rstrip("/") + "/" or path.startswith("${plugin_root}")


def is_relative(path):
    return "/" in path and not path.startswith(("/", "$", "~"))


def interpreter_script(arguments):
    """The script file bash, sh or python3 runs, or None for -c, - or no script."""
    for argument in arguments:
        if argument == "-c":
            return None
        if argument.startswith("-") and argument != "-":
            continue
        return None if argument == "-" else argument
    return None


def external_code_runs(run):
    """Commands in a run text that execute code from the external checkout."""
    found, inside, saved = [], False, []
    for words in shell_commands(run):
        if words == ["("]:
            saved.append(inside)
            continue
        if words == [")"]:
            inside = saved.pop() if saved else False
            continue
        words = without_prefixes(words)
        if not words:
            continue
        program, arguments = words[0], words[1:]
        name = os.path.basename(program)
        if name in ("cd", "pushd"):
            inside = bool(arguments) and in_external_checkout(arguments[0])
            continue
        if name == "popd":
            inside = False
            continue
        script = interpreter_script(arguments) if name in WRAPPERS else None
        paths = [program] + ([script] if script else [])
        if (name == "make"
                or (name in ("go", "tinygo") and arguments[:1] in (["test"], ["run"], ["generate"]))
                or any(in_external_checkout(path) for path in paths)
                or (inside and any(is_relative(path) for path in paths))):
            found.append(" ".join(words))
    return found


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
        # A tripwire for obvious regressions, not a proof; the structural protection is that the
        # build job receives no signing material, which test_build_job_receives_no_signing_material checks.
        for step in self.build["steps"]:
            with self.subTest(step=step.get("name")):
                self.assertEqual(external_code_runs(step.get("run", "")), [])

    def test_external_code_tripwire_recognises_commands_not_text(self):
        tripped = (
            "make", "make test", "go generate ./...", "tinygo test ./",
            '"${GITHUB_WORKSPACE}/external-plugin/scripts/build.sh"',
            'python3 "${plugin_root}/setup.py"', 'bash "${plugin_root}/build.sh"',
            'cd "${plugin_root}" && make', 'cd "${plugin_root}"\n./build.sh',
            'cd "${plugin_root}"\npython3 tools/generate.py', 'true; make',
        )
        allowed = (
            "# make test", 'echo "make test"', "tinygo build -o out.wasm ./",
            '(\ncd "${plugin_root}"\ntinygo build ./\n)\npython3 build/tool.py',
            'python3 - "${plugin_root}/plugin.yaml"',
            'cd "${plugin_root}"\ncd "${GITHUB_WORKSPACE}"\n./scripts/tool.sh',
        )
        for run in tripped:
            with self.subTest(run=run):
                self.assertNotEqual(external_code_runs(run), [])
        for run in allowed:
            with self.subTest(run=run):
                self.assertEqual(external_code_runs(run), [])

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
