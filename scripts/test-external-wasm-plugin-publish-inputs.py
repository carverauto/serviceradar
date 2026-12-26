#!/usr/bin/env python3
"""The external plugin publish job treats values from other jobs as data, not shell text."""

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
CALLER_CONTEXT = re.compile(r"\b(needs|inputs|github\.event)\b")
VALIDATOR = "validate-external-wasm-plugin-bundle.py"
BUILD_OUTPUTS = {
    "needs.build.outputs.source_commit": "a" * 40,
    "needs.build.outputs.plugin_version": "0.1.0",
}


def render(text, values):
    """Expand expressions as the Actions runner does before it starts the shell."""
    return EXPRESSION.sub(lambda match: values[match.group(1).strip()], text)


class PublishJobInputsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.steps = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["publish"]["steps"]

    def test_run_blocks_do_not_expand_values_from_other_jobs_or_inputs(self):
        for step in self.steps:
            expanded = [
                expression.strip()
                for expression in EXPRESSION.findall(step.get("run", ""))
                if CALLER_CONTEXT.search(expression)
            ]
            with self.subTest(step=step.get("name")):
                self.assertEqual(expanded, [], "pass these values through env")

    def run_validation_step(self, plugin_id):
        """Run the bundle validation step; return its result and the validator's arguments."""
        step = next(step for step in self.steps if VALIDATOR in step.get("run", ""))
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
