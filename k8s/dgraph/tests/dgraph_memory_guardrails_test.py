"""Every Dgraph Alpha ServiceRadar deploys carries memory guardrails sized to its limit.

Without them a write-heavy Alpha grows its Go heap and posting-list cache until the kernel
OOM-kills it, and restarts on a loop. Each deployment must set:

  GOMEMLIMIT          70-85% of the Alpha memory limit, so the Go runtime collects before the
                      kernel kills the pod and the remainder covers Badger's off-heap buffers.
  DGRAPH_ALPHA_CACHE  an explicit posting-list cache size with remove-on-update=true, small
                      enough to fit well inside GOMEMLIMIT.

Both are environment variables, so an install that overrides alpha.extraFlags (values-ha.yaml
does) keeps them. The limits and the guardrails live in different keys of the same files and
drift independently; this test reads them together.
"""

import re
import unittest
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parents[3]

# (label, values file, key path to the Dgraph chart values, base file the install layers on)
HELM_DEPLOYMENTS = (
    ("k8s/dgraph ci", "k8s/dgraph/ci/values.yaml", (), None),
    ("k8s/dgraph demo", "k8s/dgraph/demo/values.yaml", (), None),
    ("chart default", "helm/serviceradar/values.yaml", ("dgraph",), None),
    ("chart HA", "helm/serviceradar/values-ha.yaml", ("dgraph",), "helm/serviceradar/values.yaml"),
)

UNITS = {"Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "KiB": 2**10, "MiB": 2**20, "GiB": 2**30}


def to_bytes(quantity):
    match = re.fullmatch(r"(\d+)([KMG]i(?:B)?)", str(quantity))
    assert match, f"unparseable quantity {quantity!r}"
    return int(match.group(1)) * UNITS[match.group(2)]


def alpha_values(path, keys):
    values = yaml.safe_load((REPO / path).read_text())
    for key in keys:
        values = values[key]
    return values["alpha"]


def parse_superflag(raw):
    """Split a Dgraph superflag ("key=value; key=value") into its options."""
    options = {}
    for part in raw.split(";"):
        part = part.strip()
        if not part:
            continue
        key, sep, value = part.partition("=")
        assert sep, f"superflag option {part!r} has no value"
        key = key.strip().lower()
        assert key not in options, f"superflag repeats {key!r}"
        options[key] = value.strip()
    return options


def parse_bool(value):
    assert value in ("true", "false"), f"not a boolean: {value!r}"
    return value == "true"


def parse_positive_int(value):
    assert re.fullmatch(r"\d+", value), f"not an integer: {value!r}"
    number = int(value)
    assert number > 0, f"not positive: {value!r}"
    return number


def check_cache(test, label, cache, gomemlimit):
    options = parse_superflag(cache)
    test.assertIn("remove-on-update", options, label)
    test.assertIs(parse_bool(options["remove-on-update"]), True, label)
    test.assertIn("size-mb", options, f"{label}: cache size is not explicit")
    size_mb = parse_positive_int(options["size-mb"])
    test.assertLessEqual(size_mb * 2**20, gomemlimit // 4, label)


class DgraphMemoryGuardrailsTest(unittest.TestCase):
    def test_every_helm_deployed_alpha_sizes_gomemlimit_and_cache_to_its_limit(self):
        for label, path, keys, base in HELM_DEPLOYMENTS:
            with self.subTest(label):
                alpha = alpha_values(path, keys)
                fallback = alpha_values(base, keys) if base else {}
                envs = alpha.get("extraEnvs", fallback.get("extraEnvs")) or []
                env = {item["name"]: item["value"] for item in envs}
                limits = alpha.get("resources", fallback.get("resources"))["limits"]
                limit = to_bytes(limits["memory"])

                self.assertIn("GOMEMLIMIT", env, label)
                gomemlimit = to_bytes(env["GOMEMLIMIT"])
                self.assertGreaterEqual(gomemlimit, limit * 70 // 100, label)
                self.assertLessEqual(gomemlimit, limit * 85 // 100, label)

                self.assertIn("DGRAPH_ALPHA_CACHE", env, label)
                check_cache(self, label, env["DGRAPH_ALPHA_CACHE"], gomemlimit)

    def test_compose_alpha_sets_gomemlimit_and_bounded_cache(self):
        compose = yaml.safe_load((REPO / "docker-compose.yml").read_text())
        env = dict(item.split("=", 1) for item in compose["services"]["dgraph"]["environment"])

        self.assertIn("GOMEMLIMIT", env, "compose")
        gomemlimit = to_bytes(env["GOMEMLIMIT"])
        self.assertEqual(gomemlimit, 3 * 2**30, "compose GOMEMLIMIT must be 3 GiB")
        self.assertIn("DGRAPH_ALPHA_CACHE", env, "compose")
        check_cache(self, "compose", env["DGRAPH_ALPHA_CACHE"], gomemlimit)
        cache = parse_superflag(env["DGRAPH_ALPHA_CACHE"])
        self.assertEqual(parse_positive_int(cache["size-mb"]), 512, "compose cache must be 512 MiB")

if __name__ == "__main__":
    unittest.main()
