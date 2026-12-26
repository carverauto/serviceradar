#!/usr/bin/env python3
"""Protected release contract of the external Wasm plugin workflow.

The workflow is parsed as YAML. Its jobs are then run step by step in a sandbox: the
runner's expression expansion is applied, each shell step runs under bash with stub tools,
and the calls those steps make are recorded. Assertions are made on what ran, in what
order and with which values, so commented-out or unreachable workflow text proves nothing.
"""

import copy
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

import yaml


ROOT = Path(__file__).absolute().parents[1]
WORKFLOW = ROOT / ".github/workflows/external-wasm-plugin.yml"
OPENBAO_ENV_SCRIPT = ROOT / "scripts/ci/prepare-openbao-cosign-env.sh"

EXPRESSION = re.compile(r"\$\{\{(.*?)\}\}", re.DOTALL)
TOKEN = re.compile(
    r"""\s*(?:(?P<string>'(?:[^']|'')*'|"[^"]*")"""
    r"""|(?P<number>\d+(?:\.\d+)?)"""
    r"""|(?P<name>[A-Za-z_][A-Za-z0-9_-]*)"""
    r"""|(?P<op>\|\||&&|==|!=|<=|>=|[.\[\]()!<>,*]))"""
)
LITERALS = {"true", "false", "null"}

REPOSITORY = "carverauto/serviceradar-plugin-example-inventory"
TAG = "v1.2.3"
SOURCE_COMMIT = "a1" * 20
READ_TOKEN = "EXTERNAL_PLUGIN_GITHUB_READ_TOKEN"
PUBLISH_TOKEN = "EXTERNAL_PLUGIN_GITHUB_PUBLISH_TOKEN"
SIGNING_ENV = {"PLUGIN_UPLOAD_SIGNING_PRIVATE_KEY", "COSIGN_KEY_REF", PUBLISH_TOKEN}

VALIDATOR = "scripts/validate-external-wasm-plugin-bundle.py"
HARBOR = "scripts/ci/harbor-publish.py"
PUSH = "build/wasm_plugins/publish_plugin.sh"
SIGN = "scripts/sign-wasm-plugin-publish.sh"
VERIFY = "scripts/verify-wasm-plugin-publish.sh"
INDEX = "scripts/generate-wasm-plugin-import-index.sh"
RELEASE = "scripts/publish-external-wasm-plugin-release.sh"
ASSEMBLE = "build/wasm_plugins/assemble_bundle.py"
WORKSPACE_SHELL_STUBS = (
    "scripts/install-external-wasm-tinygo.sh",
    "scripts/install-syft.sh",
    "scripts/install-bazelisk.sh",
    "scripts/install-cosign.sh",
    "scripts/install-oras.sh",
    PUSH,
    SIGN,
    VERIFY,
    INDEX,
    RELEASE,
)
WORKSPACE_PYTHON_STUBS = (VALIDATOR, HARBOR, ASSEMBLE)
PATH_STUBS = ("tinygo", "bazel", "oras", "syft", "make", "go")
EXTERNAL_CODE = {"make", "go", "external-plugin/scripts/build.sh"}
RECORDED_ENV = ("GITHUB_TOKEN", PUBLISH_TOKEN, "EXTERNAL_PLUGIN_TARGET_COMMITISH")

RECORDER = r'''
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

label, args = sys.argv[1], sys.argv[2:]
with open(os.environ["CALL_LOG"], "a", encoding="utf-8") as log:
    log.write(json.dumps({
        "label": label,
        "args": args,
        "env": {name: os.environ.get(name) for name in %(recorded_env)r},
    }) + "\n")


def option(name):
    return args[args.index(name) + 1]


if label == "tinygo":
    Path(option("-o")).write_bytes(b"\0asm example")
elif label == "bazel" and args[0] == "info":
    print(os.environ["FAKE_BAZEL_BIN"])
elif label == "bazel" and args[0] == "cquery":
    print(os.environ["FAKE_SIGNATURE_TOOL"])
elif label == %(assemble)r:
    entries = dict(args[i + 1].split("=", 1) for i, arg in enumerate(args) if arg == "--entry")
    manifest = {}
    for line in Path(entries["plugin.yaml"]).read_text(encoding="utf-8").splitlines():
        key, _, value = line.partition(":")
        manifest[key.strip()] = value.strip()
    bundle = Path(option("--bundle-out"))
    bundle.write_bytes(b"example bundle")
    Path(option("--sha-out")).write_text(hashlib.sha256(b"example bundle").hexdigest() + "\n")
    Path(option("--metadata-out")).write_text(json.dumps({
        "plugin_id": manifest["id"],
        "plugin_version": manifest["version"],
        "source_commit": option("--source-commit"),
        "bundle_file": bundle.name,
    }))
elif label == %(harbor)r and args[0] == "setup":
    directory = Path(os.environ["RUNNER_TEMP"]) / "harbor"
    directory.mkdir(exist_ok=True)
    with open(os.environ["GITHUB_ENV"], "a", encoding="utf-8") as exported:
        exported.write(f"HARBOR_LIFECYCLE_DIR={directory}\n")
        exported.write(f"HARBOR_PUBLISH_TOOL={os.environ['FAKE_HARBOR_TOOL']}\n")
elif label == %(harbor)r and args[0] in ("build", "protected"):
    sys.exit(subprocess.call(args[1:]))
'''


def tokenize(expression):
    expression = expression.strip()
    tokens, position = [], 0
    while position < len(expression):
        match = TOKEN.match(expression, position)
        if not match or match.end() == position:
            raise ValueError(f"cannot parse expression: {expression!r}")
        tokens.append((match.lastgroup, match.group(match.lastgroup)))
        position = match.end()
    return tokens


def unquote(kind, value):
    if kind == "string":
        return value[1:-1].replace("''", "'")
    return value


def read_reference(tokens, index):
    """Read a context property path at index; return its normalised name and the next index."""
    kind, value = tokens[index]
    if kind != "name" or tokens[index + 1:index + 2] == [("op", "(")]:
        return None
    path = [value.lower()]
    index += 1
    while index < len(tokens):
        ahead = tokens[index:index + 3]
        if ahead[0] == ("op", ".") and len(ahead) > 1 and (
            ahead[1][0] == "name" or ahead[1] == ("op", "*")
        ):
            path.append(ahead[1][1].lower())
            index += 2
        elif ahead[0] == ("op", "[") and len(ahead) == 3 and ahead[2] == ("op", "]") and (
            ahead[1][0] in ("string", "number") or ahead[1] == ("op", "*")
        ):
            path.append(unquote(*ahead[1]).lower())
            index += 3
        else:
            break
    return ".".join(path), index


def references(expression):
    """Every context property path the expression reads, case-folded and in dotted form."""
    tokens = tokenize(expression)
    found, index = [], 0
    while index < len(tokens):
        reference = None
        if index == 0 or tokens[index - 1] != ("op", "."):
            reference = read_reference(tokens, index)
        if reference is None:
            index += 1
            continue
        path, index = reference
        if path not in LITERALS:
            found.append(path)
    return found


def from_caller(path):
    parts = path.split(".")
    if parts[0] in ("needs", "inputs"):
        return True
    return parts[0] == "github" and (len(parts) == 1 or parts[1] in ("event", "*"))


def expressions_in(value):
    if isinstance(value, dict):
        for item in value.values():
            yield from expressions_in(item)
    elif isinstance(value, list):
        for item in value:
            yield from expressions_in(item)
    elif isinstance(value, str):
        yield from EXPRESSION.findall(value)


def secrets_in(value):
    names = set()
    for expression in expressions_in(value):
        for path in references(expression):
            if path in ("secrets", "secrets.*"):
                names.add("*")
            elif path.startswith("secrets."):
                names.add(path.split(".", 1)[1].upper())
    return names


def evaluate(expression, context):
    """Evaluate the `a || b || 'literal'` expressions this workflow uses, as the runner does."""
    operands, current = [], []
    for token in tokenize(expression):
        if token == ("op", "||"):
            operands.append(current)
            current = []
        else:
            current.append(token)
    operands.append(current)
    value = ""
    for operand in operands:
        if len(operand) == 1 and operand[0][0] == "string":
            value = unquote(*operand[0])
        else:
            reference = read_reference(operand, 0) if operand else None
            if reference is None or reference[1] != len(operand):
                raise ValueError(f"unsupported expression: {expression!r}")
            path = reference[0]
            if path.startswith("secrets."):
                value = context.get(path, f"<secret {path.split('.', 1)[1].upper()}>")
            else:
                value = context[path]
        if value:
            break
    return value


def render(text, context):
    return EXPRESSION.sub(lambda match: evaluate(match.group(1), context), text)


def env_value(value, context):
    if isinstance(value, bool):
        value = str(value).lower()
    return render(str(value), context)


def load_workflow():
    return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))


def triggers(workflow):
    return workflow.get("on", workflow.get(True)) or {}


def caller_expansion_violations(workflow):
    violations = []
    for job_name, job in workflow["jobs"].items():
        scopes = [("defaults", job.get("defaults", {}).get("run", {}))]
        scopes += [(step.get("name", "unnamed step"), step) for step in job.get("steps", [])]
        for scope_name, scope in scopes:
            for field in ("run", "shell", "working-directory"):
                for expression in EXPRESSION.findall(str(scope.get(field, ""))):
                    caller = [path for path in references(expression) if from_caller(path)]
                    if caller:
                        violations.append(f"{job_name}/{scope_name}: {field} expands {caller}")
    return violations


def credential_violations(workflow):
    build, publish = workflow["jobs"]["build"], workflow["jobs"]["publish"]
    workflow_level = {key: value for key, value in workflow.items() if key != "jobs"}
    violations = []
    leaked = (secrets_in(workflow_level) | secrets_in(build)) - {READ_TOKEN}
    if leaked:
        violations.append(f"unprivileged build job can read secrets {sorted(leaked)}")
    env_names = set(workflow.get("env", {})) | set(build.get("env", {}))
    for step in build.get("steps", []):
        env_names |= set(step.get("env", {}))
    if env_names & SIGNING_ENV:
        violations.append(f"unprivileged build job receives {sorted(env_names & SIGNING_ENV)}")
    if READ_TOKEN in secrets_in(publish):
        violations.append("protected publisher receives the checkout-only token")
    if publish.get("runs-on") != "serviceradar-signing":
        violations.append("publisher does not run on the signing runner")
    environment = publish.get("environment")
    if isinstance(environment, dict):
        environment = environment.get("name")
    if environment != "release":
        violations.append("publisher is not gated by the release environment")
    needs = publish.get("needs")
    if "build" not in ([needs] if isinstance(needs, str) else needs or []):
        violations.append("publisher does not depend on the build job")
    key = publish.get("env", {}).get("PLUGIN_UPLOAD_SIGNING_PRIVATE_KEY", "")
    if secrets_in(key) != {"PLUGIN_UPLOAD_SIGNING_PRIVATE_KEY"}:
        violations.append("publisher does not take the upload-signing key from its secret")
    return violations


def release_order_violations(calls, *, source_commit=SOURCE_COMMIT, tag=TAG):
    """Nothing is pushed, promoted or released before the step it depends on has run."""

    def harbor(mode, script=None):
        return lambda call: (
            call["label"] == HARBOR and call["args"][:1] == [mode]
            and (script is None or os.path.normpath(call["args"][1]) == script)
        )

    def label(name):
        return lambda call: call["label"] == name

    stages = [
        ("bundle validation", label(VALIDATOR)),
        ("OCI push", harbor("build", PUSH)),
        ("signing", label(SIGN)),
        ("signature verification", label(VERIFY)),
        ("promotion", harbor("promote")),
        ("protected-mode verification", harbor("protected", VERIFY)),
        ("verification of the promoted artifacts", label(VERIFY)),
        ("import index generation", label(INDEX)),
        ("GitHub release publication", label(RELEASE)),
    ]
    found, after = {}, -1
    for name, matches in stages:
        index = next((i for i, call in enumerate(calls) if i > after and matches(call)), None)
        if index is None:
            return [f"{name} does not run after the stage before it"]
        found[name] = index
        after = index
    violations = []
    for name, matches in stages:
        if name in ("OCI push", "promotion", "GitHub release publication"):
            first = next(i for i, call in enumerate(calls) if matches(call))
            if first != found[name]:
                violations.append(f"{name} runs before its prerequisites")
    push = calls[found["OCI push"]]["args"]
    if push[push.index("--commit-sha") + 1] != source_commit or push[push.index("--tag") + 1] != tag:
        violations.append(f"OCI push is not bound to the build commit and tag: {push}")
    expected_tags = [f"sha-{source_commit}", tag]
    for name in ("signing", "signature verification", "verification of the promoted artifacts"):
        if calls[found[name]]["args"] != expected_tags:
            violations.append(f"{name} covers {calls[found[name]]['args']}, not {expected_tags}")
    release = calls[found["GitHub release publication"]]
    if release["args"][:2] != [REPOSITORY, tag]:
        violations.append(f"release published to {release['args'][:2]}")
    if release["env"]["GITHUB_TOKEN"] != f"<secret {PUBLISH_TOKEN}>":
        violations.append("release publisher does not authenticate with the publish token")
    if release["env"]["EXTERNAL_PLUGIN_TARGET_COMMITISH"] != source_commit:
        violations.append("release is not bound to the build commit")
    return violations


class Sandbox:
    def __init__(self, root, ref="refs/heads/staging"):
        self.root = root
        self.workspace = root / "workspace"
        self.bin = root / "bin"
        self.log = root / "calls.jsonl"
        self.recorder = recorder = root / "recorder.py"
        for directory in (self.workspace, self.bin, root / "home", root / "runner-temp"):
            directory.mkdir(parents=True)
        recorder.write_text(
            RECORDER % {"recorded_env": RECORDED_ENV, "assemble": ASSEMBLE, "harbor": HARBOR},
            encoding="utf-8",
        )
        for name in PATH_STUBS:
            self.shell_stub(self.bin / name, name)
        for relative in WORKSPACE_SHELL_STUBS:
            self.shell_stub(self.workspace / relative, relative)
        for relative in WORKSPACE_PYTHON_STUBS:
            path = self.workspace / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(
                "import subprocess, sys\n"
                f"sys.exit(subprocess.call([sys.executable, {str(recorder)!r}, {relative!r},"
                " *sys.argv[1:]]))\n",
                encoding="utf-8",
            )
        shutil.copy(OPENBAO_ENV_SCRIPT, self.workspace / "scripts/ci/prepare-openbao-cosign-env.sh")
        bazel_bin = root / "bazel-bin"
        tool = bazel_bin / "build/wasm_plugins/upload_signature_tool"
        tool.parent.mkdir(parents=True)
        tool.write_text("#!/bin/sh\n", encoding="utf-8")
        tool.chmod(0o755)
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(root / "home"),
            "LANG": "C.UTF-8",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GITHUB_REF": ref,
            "GITHUB_WORKSPACE": str(self.workspace),
            "RUNNER_TEMP": str(root / "runner-temp"),
            "CALL_LOG": str(self.log),
            "FAKE_BAZEL_BIN": str(bazel_bin),
            "FAKE_SIGNATURE_TOOL": "build/wasm_plugins/upload_signature_tool",
            "FAKE_HARBOR_TOOL": str(self.workspace / HARBOR),
            "VAULT_ADDR": "https://openbao.example.invalid:8200",
            "VAULT_TOKEN": "example-runner-token",
            "OPENBAO_K8S_TOKEN_FILE": str(root / "no-service-account-token"),
        }

    def shell_stub(self, path, label):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(
            f'#!/usr/bin/env bash\nexec "{sys.executable}" "{self.recorder}" "{label}" "$@"\n',
            encoding="utf-8",
        )
        path.chmod(0o755)

    def calls(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()]

    def git(self, *args, cwd):
        env = {
            **self.env,
            "GIT_AUTHOR_NAME": "Example Author",
            "GIT_AUTHOR_EMAIL": "author@example.com",
            "GIT_COMMITTER_NAME": "Example Author",
            "GIT_COMMITTER_EMAIL": "author@example.com",
            "GIT_AUTHOR_DATE": "2026-01-01T00:00:00+00:00",
            "GIT_COMMITTER_DATE": "2026-01-01T00:00:00+00:00",
        }
        return subprocess.run(
            ["git", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", *args],
            cwd=cwd, env=env, check=True, capture_output=True, text=True,
        ).stdout.strip()

    def external_plugin(self, provenance="released"):
        """Lay out the external checkout the build job sees, including code it must not run."""
        plugin = self.workspace / "external-plugin"
        files = {
            "plugin.yaml": "id: example-inventory\nname: Example Inventory\nversion: 1.2.3\n",
            "config.schema.json": "{}\n",
            "main.go": "package main\n",
            "docs/overview.md": "# Example\n",
            "display/card.json": "{}\n",
            "schemas/result.json": "{}\n",
            "examples/sample.json": "{}\n",
            "Makefile": "all:\n\t./scripts/build.sh\n",
        }
        for relative, content in files.items():
            (plugin / relative).parent.mkdir(parents=True, exist_ok=True)
            (plugin / relative).write_text(content, encoding="utf-8")
        self.shell_stub(plugin / "scripts/build.sh", "external-plugin/scripts/build.sh")
        self.git("init", "-q", cwd=plugin)
        self.git("add", "-A", cwd=plugin)
        self.git("commit", "-q", "-m", "example release", cwd=plugin)
        if provenance == "released":
            self.git("tag", TAG, cwd=plugin)
            self.git("update-ref", "refs/remotes/origin/main", "HEAD", cwd=plugin)
        elif provenance == "unmerged":
            self.git("update-ref", "refs/remotes/origin/main", "HEAD", cwd=plugin)
            self.git("commit", "-q", "--allow-empty", "-m", "unmerged change", cwd=plugin)
            self.git("tag", TAG, cwd=plugin)
        elif provenance == "moved":
            self.git("tag", TAG, cwd=plugin)
            self.git("commit", "-q", "--allow-empty", "-m", "later change", cwd=plugin)
            self.git("update-ref", "refs/remotes/origin/main", "HEAD", cwd=plugin)
        elif provenance == "no-main":
            self.git("tag", TAG, cwd=plugin)
        return plugin

    def build_output(self):
        dist = self.workspace / "external-plugin-dist"
        dist.mkdir()
        (dist / "example-inventory-1.2.3.zip").write_bytes(b"example bundle")
        (dist / "example-inventory-1.2.3.metadata.json").write_text(
            '{"bundle_file": "example-inventory-1.2.3.zip"}\n', encoding="utf-8"
        )

    def run_job(self, job, context):
        """Run the job's shell steps in order as the runner would; stop at the first failure."""
        context = {key.lower(): value for key, value in context.items()}
        context["github.workspace"] = str(self.workspace)
        exported = {}
        for index, step in enumerate(job["steps"]):
            if "run" not in step:
                continue
            env = {**self.env, **exported}
            for scope in (job.get("env", {}), step.get("env", {})):
                env.update({name: env_value(value, context) for name, value in scope.items()})
            output_file = self.root / f"github-output-{index}"
            env_file = self.root / f"github-env-{index}"
            output_file.touch()
            env_file.touch()
            env.update(GITHUB_OUTPUT=str(output_file), GITHUB_ENV=str(env_file))
            result = subprocess.run(
                ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", render(step["run"], context)],
                cwd=self.workspace, env=env, capture_output=True, text=True, timeout=60,
            )
            if result.returncode != 0:
                return {"failed_step": index, "stderr": result.stderr, "outputs": {}}
            if "id" in step:
                for key, value in read_pairs(output_file).items():
                    context[f"steps.{step['id']}.outputs.{key}".lower()] = value
            exported.update(read_pairs(env_file))
        outputs = {name: render(value, context) for name, value in job.get("outputs", {}).items()}
        return {"failed_step": None, "stderr": "", "outputs": outputs}


def read_pairs(path):
    return dict(line.split("=", 1) for line in path.read_text(encoding="utf-8").splitlines() if line)


def labels(calls):
    return [call["label"] for call in calls]


class ExpressionReferenceTest(unittest.TestCase):
    """References are compared by meaning: bracket access, quoting and case do not hide them."""

    def test_equivalent_spellings_name_the_same_context(self):
        cases = {
            "github.event.inputs.plugin_tag": "github.event.inputs.plugin_tag",
            "GITHUB.EVENT.inputs.plugin_tag": "github.event.inputs.plugin_tag",
            "github['event'].inputs.plugin_tag": "github.event.inputs.plugin_tag",
            "github['event']['inputs']['plugin_tag']": "github.event.inputs.plugin_tag",
            'needs["build"].outputs.plugin_id': "needs.build.outputs.plugin_id",
            "Needs.Build.Outputs.Plugin_Id": "needs.build.outputs.plugin_id",
            "toJSON(github)": "github",
        }
        for expression, expected in cases.items():
            with self.subTest(expression=expression):
                self.assertEqual(references(expression), [expected])
                self.assertTrue(from_caller(expected))

    def test_values_that_are_not_caller_controlled_are_not_flagged(self):
        for expression in ("runner.temp", "github.run_id", "steps.bundle.outputs.plugin_id",
                           "format('{0}', 'needs.build')"):
            with self.subTest(expression=expression):
                self.assertFalse(any(from_caller(path) for path in references(expression)))

    def test_secret_references_are_found_in_any_spelling(self):
        self.assertEqual(secrets_in("${{ SECRETS['plugin_upload_signing_private_key'] }}"),
                         {"PLUGIN_UPLOAD_SIGNING_PRIVATE_KEY"})
        self.assertEqual(secrets_in("${{ toJSON(secrets) }}"), {"*"})


class WorkflowModelTest(unittest.TestCase):
    """Properties of the parsed workflow that no shell step can show."""

    @classmethod
    def setUpClass(cls):
        cls.workflow = load_workflow()

    def test_publication_is_dispatched_by_hand_with_a_repository_and_tag(self):
        dispatch = triggers(self.workflow)["workflow_dispatch"]
        for name in ("plugin_repository", "plugin_tag"):
            with self.subTest(input=name):
                self.assertIs(dispatch["inputs"][name]["required"], True)

    def test_no_shell_step_expands_values_from_callers_or_other_jobs(self):
        self.assertEqual(caller_expansion_violations(self.workflow), [])

    def test_caller_expansion_check_rejects_every_spelling_in_a_shell_step(self):
        for expression in ("needs.build.outputs.plugin_id", "GITHUB.EVENT.inputs.plugin_tag",
                           "github['event'].inputs.plugin_tag", 'needs["build"].outputs.plugin_id',
                           "toJSON(github)", "inputs.plugin_tag"):
            with self.subTest(expression=expression):
                workflow = copy.deepcopy(self.workflow)
                step = next(s for s in workflow["jobs"]["publish"]["steps"] if "run" in s)
                step["run"] += f'\necho "${{{{ {expression} }}}}"\n'
                self.assertNotEqual(caller_expansion_violations(workflow), [])

    def test_signing_material_stays_in_the_protected_publisher(self):
        self.assertEqual(credential_violations(self.workflow), [])

    def test_credential_check_rejects_signing_material_in_the_build_job(self):
        workflow = copy.deepcopy(self.workflow)
        step = workflow["jobs"]["build"]["steps"][-1]
        step.setdefault("env", {})["KEY"] = "${{ secrets['PLUGIN_UPLOAD_SIGNING_PRIVATE_KEY'] }}"
        self.assertNotEqual(credential_violations(workflow), [])
        workflow = copy.deepcopy(self.workflow)
        workflow["jobs"]["publish"]["env"]["READ"] = f"${{{{ secrets.{READ_TOKEN} }}}}"
        self.assertNotEqual(credential_violations(workflow), [])

    def test_external_checkout_is_the_requested_tag_without_persisted_credentials(self):
        checkouts = [
            step for step in self.workflow["jobs"]["build"]["steps"]
            if str(step.get("uses", "")).startswith("actions/checkout@")
            and "repository" in step.get("with", {})
        ]
        self.assertTrue(checkouts, "build job never checks out the external repository")
        for step in checkouts:
            options = step["with"]
            self.assertEqual(references(EXPRESSION.search(options["repository"]).group(1)),
                             ["github.event.inputs.plugin_repository"])
            self.assertEqual(references(EXPRESSION.search(options["ref"]).group(1)),
                             ["github.event.inputs.plugin_tag"])
            self.assertIs(options["persist-credentials"], False)
            self.assertEqual(secrets_in(options["token"]), {READ_TOKEN})


class BuildJobTest(unittest.TestCase):
    """The unprivileged build job, run step by step against a synthetic external repository."""

    @classmethod
    def setUpClass(cls):
        cls.job = load_workflow()["jobs"]["build"]
        cls.external_checkout = next(
            index for index, step in enumerate(cls.job["steps"])
            if "repository" in step.get("with", {})
        )

    def run_build(self, ref="refs/heads/staging", repository=REPOSITORY, tag=TAG,
                  provenance="released", job=None):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        sandbox = Sandbox(Path(directory.name), ref=ref)
        sandbox.external_plugin(provenance)
        context = {
            "github.event.inputs.plugin_repository": repository,
            "github.event.inputs.plugin_tag": tag,
        }
        return sandbox, sandbox.run_job(job or self.job, context)

    def test_released_tag_builds_a_bundle_without_running_external_code(self):
        for ref in ("refs/heads/staging", "refs/heads/main"):
            with self.subTest(ref=ref):
                sandbox, result = self.run_build(ref=ref)
                self.assertIsNone(result["failed_step"], result["stderr"])
                commit = sandbox.git("rev-parse", f"{TAG}^{{commit}}",
                                     cwd=sandbox.workspace / "external-plugin")
                self.assertEqual(result["outputs"]["source_commit"], commit)
                self.assertEqual(result["outputs"]["plugin_id"], "example-inventory")
                self.assertEqual(result["outputs"]["plugin_version"], "1.2.3")
                calls = sandbox.calls()
                self.assertEqual(set(labels(calls)) & EXTERNAL_CODE, set())
                assemble = next(call["args"] for call in calls if call["label"] == ASSEMBLE)
                entries = {assemble[i + 1].split("=", 1)[0]
                           for i, arg in enumerate(assemble) if arg == "--entry"}
                self.assertEqual({entry for entry in entries if "/" in entry},
                                 {"docs/overview.md", "display/card.json", "schemas/result.json"})

    def test_build_that_runs_external_code_is_detected(self):
        job = copy.deepcopy(self.job)
        bundle = next(step for step in job["steps"] if step.get("id") == "bundle")
        bundle["run"] = 'make -C "${GITHUB_WORKSPACE}/external-plugin"\n' + bundle["run"]
        sandbox, _ = self.run_build(job=job)
        self.assertIn("make", labels(sandbox.calls()))

    def assert_rejected_before_checkout(self, **inputs):
        sandbox, result = self.run_build(**inputs)
        self.assertIsNotNone(result["failed_step"], "build accepted a rejected input")
        self.assertLess(result["failed_step"], self.external_checkout)
        self.assertEqual(set(labels(sandbox.calls())) & {"tinygo", ASSEMBLE}, set())

    def test_untrusted_workflow_refs_are_rejected_before_checkout(self):
        for ref in ("refs/heads/feature/example", "refs/tags/v1.2.3", "refs/heads/staging-preview",
                    "refs/pull/1/merge"):
            with self.subTest(ref=ref):
                self.assert_rejected_before_checkout(ref=ref)

    def test_repositories_outside_the_plugin_namespace_are_rejected_before_checkout(self):
        for repository in ("example-org/serviceradar-plugin-example", "carverauto/serviceradar",
                           "carverauto/serviceradar-plugin-", "carverauto/serviceradar-plugin-Example",
                           "carverauto/serviceradar-plugin-example/../other",
                           "carverauto/serviceradar-plugin-example\nother"):
            with self.subTest(repository=repository):
                self.assert_rejected_before_checkout(repository=repository)

    def test_non_release_tags_are_rejected_before_checkout(self):
        for tag in ("1.2.3", "v1.2", "v01.2.3", "v1.2.3;id", "latest"):
            with self.subTest(tag=tag):
                self.assert_rejected_before_checkout(tag=tag)

    def test_tag_without_main_line_provenance_is_not_built(self):
        for provenance in ("unmerged", "moved", "no-main"):
            with self.subTest(provenance=provenance):
                sandbox, result = self.run_build(provenance=provenance)
                self.assertIsNotNone(result["failed_step"], "build accepted unproven source")
                self.assertEqual(set(labels(sandbox.calls())) & {"tinygo", ASSEMBLE}, set())


class PublishJobTest(unittest.TestCase):
    """The protected publisher, run step by step with stub registry, signing and release tools."""

    @classmethod
    def setUpClass(cls):
        cls.job = load_workflow()["jobs"]["publish"]

    def run_publish(self, plugin_id="example-inventory", ref="refs/heads/staging", job=None):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        sandbox = Sandbox(Path(directory.name), ref=ref)
        sandbox.build_output()
        context = {
            "needs.build.outputs.source_commit": SOURCE_COMMIT,
            "needs.build.outputs.source_committed_at": "2026-01-01T00:00:00+00:00",
            "needs.build.outputs.plugin_id": plugin_id,
            "needs.build.outputs.plugin_version": "1.2.3",
            "github.event.inputs.plugin_repository": REPOSITORY,
            "github.event.inputs.plugin_tag": TAG,
            "github.token": "<github token>",
        }
        return sandbox, sandbox.run_job(job or self.job, context)

    def test_release_is_published_only_after_verification(self):
        sandbox, result = self.run_publish()
        self.assertIsNone(result["failed_step"], result["stderr"])
        self.assertEqual(release_order_violations(sandbox.calls()), [])

    def test_publisher_without_an_active_verification_is_rejected(self):
        job = copy.deepcopy(self.job)
        for step in job["steps"]:
            if "run" in step:
                step["run"] = "\n".join(
                    f"# {line}" if "verify-wasm-plugin-publish.sh" in line else line
                    for line in step["run"].splitlines()
                )
        sandbox, _ = self.run_publish(job=job)
        self.assertNotEqual(release_order_violations(sandbox.calls()), [])

    def test_publisher_that_releases_before_signing_is_rejected(self):
        job = copy.deepcopy(self.job)
        release = next(step for step in job["steps"]
                       if PUBLISH_TOKEN in step.get("env", {}))
        job["steps"].remove(release)
        job["steps"].insert(next(i for i, step in enumerate(job["steps"]) if "run" in step), release)
        sandbox, _ = self.run_publish(job=job)
        self.assertNotEqual(release_order_violations(sandbox.calls()), [])

    def test_signing_is_refused_outside_the_release_branches(self):
        sandbox, result = self.run_publish(ref="refs/heads/feature/example")
        self.assertIsNotNone(result["failed_step"])
        self.assertEqual(set(labels(sandbox.calls())) & {SIGN, RELEASE}, set())
        self.assertFalse(any(call["label"] == HARBOR and call["args"][:1] == ["promote"]
                             for call in sandbox.calls()))

    def test_valid_plugin_id_reaches_the_validator_unchanged(self):
        sandbox, result = self.run_publish("example-inventory2")
        self.assertIsNone(result["failed_step"], result["stderr"])
        arguments = next(call["args"] for call in sandbox.calls() if call["label"] == VALIDATOR)
        self.assertEqual(arguments[arguments.index("--plugin-id") + 1], "example-inventory2")

    def test_malformed_plugin_id_is_rejected_before_anything_runs_with_it(self):
        for plugin_id in ("", "Example", "example_inventory", "example-", "example inventory",
                          "example\ninventory", "$(id)"):
            with self.subTest(plugin_id=plugin_id):
                sandbox, result = self.run_publish(plugin_id)
                self.assertIsNotNone(result["failed_step"])
                self.assertIn("Invalid external plugin id", result["stderr"])
                self.assertEqual(set(labels(sandbox.calls())) & {VALIDATOR, HARBOR, SIGN, RELEASE},
                                 set())


if __name__ == "__main__":
    unittest.main()
