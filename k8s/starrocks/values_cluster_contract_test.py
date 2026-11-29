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
    """The `key = value` lines of a node's config block, as StarRocks reads them."""
    config = {}
    for line in values[spec_key]["config"].splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if "=" in line:
            key, value = line.split("=", 1)
            config[key.strip()] = value.strip()
    return config


# StarRocks reads datacache_disk_size suffixes as binary multiples.
_STARROCKS_UNITS = {"": 1, "K": 1 << 10, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40}

# Kubernetes quantities: decimal SI suffixes and binary "i" suffixes.
_KUBERNETES_UNITS = {
    "": 1,
    "k": 10**3,
    "M": 10**6,
    "G": 10**9,
    "T": 10**12,
    "P": 10**15,
    "Ki": 1 << 10,
    "Mi": 1 << 20,
    "Gi": 1 << 30,
    "Ti": 1 << 40,
    "Pi": 1 << 50,
}


def _split_size(size: str) -> tuple[int, str]:
    digits = len(size) - len(size.lstrip("0123456789"))
    return int(size[:digits]), size[digits:]


def starrocks_size_bytes(size: str) -> int:
    number, unit = _split_size(size)
    return number * _STARROCKS_UNITS[unit.upper()]


def kubernetes_quantity_bytes(quantity: str) -> int:
    number, unit = _split_size(quantity)
    return number * _KUBERNETES_UNITS[unit]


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
        cache_bytes = starrocks_size_bytes(cache)
        self.assertGreater(cache_bytes, 0, "a zero datacache_disk_size disables the cache")
        self.assertLess(
            cache_bytes, kubernetes_quantity_bytes(storage["storageSize"])
        )


if __name__ == "__main__":
    unittest.main()
