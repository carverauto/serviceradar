"""Contract tests for k8s/starrocks Helm values profiles."""

import unittest
from pathlib import Path

import yaml


STARROCKS_DIR = Path(__file__).resolve().parent
VALUES_CLUSTER = STARROCKS_DIR / "values-cluster.yaml"
VALUES_CLUSTER_SHARED_DATA = STARROCKS_DIR / "values-cluster-shared-data.yaml"


def anti_affinity_match_labels(values: dict, spec_key: str) -> dict:
    terms = (
        values[spec_key]["affinity"]["podAntiAffinity"][
            "preferredDuringSchedulingIgnoredDuringExecution"
        ]
    )
    return terms[0]["podAffinityTerm"]["labelSelector"]["matchLabels"]


def node_config(values: dict, spec_key: str) -> dict:
    """The `key = value` lines of a node's config block, comments skipped."""
    config = {}
    for line in values[spec_key]["config"].splitlines():
        line = line.split("#", 1)[0].strip()
        if "=" in line:
            key, value = line.split("=", 1)
            config[key.strip()] = value.strip()
    return config


# Binary units, as both StarRocks ("350G") and Kubernetes ("400Gi") read them.
_UNITS = {"K": 1 << 10, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40}


def size_bytes(size: str) -> int:
    number, unit = size[:-1], size[-1].upper()
    if size.endswith("i"):
        number, unit = size[:-2], size[-2].upper()
    return int(number) * _UNITS[unit]


class StarRocksValuesClusterContractTest(unittest.TestCase):
    def test_values_cluster_pod_anti_affinity_uses_operator_component_labels(self):
        values = yaml.safe_load(VALUES_CLUSTER.read_text(encoding="utf-8"))

        self.assertEqual(
            anti_affinity_match_labels(values, "starrocksFESpec"),
            {"app.kubernetes.io/component": "fe"},
        )
        self.assertEqual(
            anti_affinity_match_labels(values, "starrocksBeSpec"),
            {"app.kubernetes.io/component": "be"},
        )

    def test_values_cluster_shared_data_pod_anti_affinity_uses_operator_component_labels(
        self,
    ):
        values = yaml.safe_load(
            VALUES_CLUSTER_SHARED_DATA.read_text(encoding="utf-8")
        )

        self.assertEqual(
            anti_affinity_match_labels(values, "starrocksCnSpec"),
            {"app.kubernetes.io/component": "cn"},
        )

    def test_values_cluster_shared_data_pins_the_cn_data_cache_below_its_volume(
        self,
    ):
        # Auto-adjust sizes the cache from the filesystem's free space and
        # shrinks it as a shared disk fills; the profile pins a fixed size
        # that fits the data volume with room for spill and temporary files.
        values = yaml.safe_load(
            VALUES_CLUSTER_SHARED_DATA.read_text(encoding="utf-8")
        )
        config = node_config(values, "starrocksCnSpec")
        storage = values["starrocksCnSpec"]["storageSpec"]

        self.assertEqual(config.get("enable_datacache_disk_auto_adjust"), "false")
        cache = config.get("datacache_disk_size", "")
        self.assertFalse(cache.endswith("%"), "datacache_disk_size must be absolute")
        self.assertLess(size_bytes(cache), size_bytes(storage["storageSize"]))


if __name__ == "__main__":
    unittest.main()
