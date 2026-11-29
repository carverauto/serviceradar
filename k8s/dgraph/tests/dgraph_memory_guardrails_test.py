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


def check_cache(test, label, cache, gomemlimit):
    test.assertIn("remove-on-update=true", cache, label)
    size_mb = re.search(r"size-mb=(\d+)", cache)
    test.assertIsNotNone(size_mb, f"{label}: cache size is not explicit")
    test.assertLessEqual(int(size_mb.group(1)) * 2**20, gomemlimit // 4, label)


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

        default = re.fullmatch(r"\$\{DGRAPH_GOMEMLIMIT:-(\S+)\}", env.get("GOMEMLIMIT", ""))
        self.assertIsNotNone(default, "compose GOMEMLIMIT must default through DGRAPH_GOMEMLIMIT")
        cache = re.sub(r"\$\{DGRAPH_CACHE_MB:-(\d+)\}", r"\1", env.get("DGRAPH_ALPHA_CACHE", ""))
        check_cache(self, "compose", cache, to_bytes(default.group(1)))


if __name__ == "__main__":
    unittest.main()
