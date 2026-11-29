"""Contract tests for k8s/starrocks Helm values profiles."""

import copy
import unittest
from pathlib import Path

import yaml


STARROCKS_DIR = Path(__file__).resolve().parent
VALUES_CLUSTER = STARROCKS_DIR / "values-cluster.yaml"
VALUES_CLUSTER_SHARED_DATA = STARROCKS_DIR / "values-cluster-shared-data.yaml"
VALUES_CLUSTER_SHARED_DATA_DEDICATED_CACHE = (
    STARROCKS_DIR / "values-cluster-shared-data-dedicated-cache.yaml"
)

# The CN claim templates every shared-data cluster installed from these files
# was created with. A StatefulSet's volumeClaimTemplates are immutable, so a
# default overlay that renders anything else breaks `helm upgrade` for every
# existing shared-data install (the operator cannot apply the StatefulSet).
INSTALLED_SHARED_DATA_CN_STORAGE_SPEC = {
    "name": "cn",
    "storageClassName": "local-path",
    "storageSize": "50Gi",
    "logStorageSize": "5Gi",
}

# The two CN settings that turn the auto-sized data cache into a fixed one.
FIXED_CACHE_KEYS = ("datacache_disk_size", "enable_datacache_disk_auto_adjust")


def load(path: Path) -> dict:
    return yaml.safe_load(path.read_text(encoding="utf-8"))


def layered(*paths: Path) -> dict:
    """Values as Helm coalesces `-f a -f b`: maps merge, later scalars win."""

    def merge(base: dict, overlay: dict) -> dict:
        merged = copy.deepcopy(base)
        for key, value in overlay.items():
            if isinstance(value, dict) and isinstance(merged.get(key), dict):
                merged[key] = merge(merged[key], value)
            else:
                merged[key] = copy.deepcopy(value)
        return merged

    values: dict = {}
    for path in paths:
        values = merge(values, load(path))
    return values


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
        values = load(VALUES_CLUSTER)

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
        values = load(VALUES_CLUSTER_SHARED_DATA)

        self.assertEqual(
            anti_affinity_match_labels(values, "starrocksCnSpec"),
            {"app.kubernetes.io/component": "cn"},
        )

    def test_default_shared_data_profile_upgrades_installed_clusters_in_place(self):
        # The default overlay must render the claim templates existing
        # clusters already have, and leave the data cache auto-sized: a fixed
        # size with auto-adjust off can fill a data volume that shares its
        # disk with the rest of the node.
        values = layered(VALUES_CLUSTER, VALUES_CLUSTER_SHARED_DATA)
        config = node_config(values, "starrocksCnSpec")

        self.assertEqual(
            values["starrocksCnSpec"]["storageSpec"],
            INSTALLED_SHARED_DATA_CN_STORAGE_SPEC,
        )
        for key in FIXED_CACHE_KEYS:
            self.assertNotIn(key, config)

    def test_dedicated_cache_overlay_pins_a_fixed_cache_below_its_own_volume(self):
        values = layered(
            VALUES_CLUSTER,
            VALUES_CLUSTER_SHARED_DATA,
            VALUES_CLUSTER_SHARED_DATA_DEDICATED_CACHE,
        )
        storage = values["starrocksCnSpec"]["storageSpec"]
        config = node_config(values, "starrocksCnSpec")

        # Opting in replaces only the data claim template: the claim name and
        # every other setting stay as installed, and logs and spill are
        # pinned to the installed class so they cannot follow the data
        # claim's class. The empty class renders no storageClassName, so the
        # data claim takes the cluster's default class unless one is passed
        # with --set. 400Gi is the size clusters already running a dedicated
        # cache claim have, so they re-apply with no claim change.
        installed_class = INSTALLED_SHARED_DATA_CN_STORAGE_SPEC["storageClassName"]
        self.assertEqual(
            storage,
            {
                **INSTALLED_SHARED_DATA_CN_STORAGE_SPEC,
                "storageClassName": "",
                "storageSize": "400Gi",
                "logStorageClassName": installed_class,
                "spillStorageClassName": installed_class,
            },
        )

        self.assertEqual(config.get("enable_datacache_disk_auto_adjust"), "false")
        cache = config.get("datacache_disk_size", "")
        self.assertEqual(cache, "350G")
        self.assertLess(
            starrocks_size_bytes(cache),
            kubernetes_quantity_bytes(storage["storageSize"]),
        )

    def test_dedicated_cache_overlay_changes_only_the_cache_settings(self):
        # A node's config is one string, so the overlay restates all of it.
        # Everything but the fixed-cache keys must stay the default profile's.
        base = node_config(
            layered(VALUES_CLUSTER, VALUES_CLUSTER_SHARED_DATA), "starrocksCnSpec"
        )
        dedicated = node_config(
            layered(
                VALUES_CLUSTER,
                VALUES_CLUSTER_SHARED_DATA,
                VALUES_CLUSTER_SHARED_DATA_DEDICATED_CACHE,
            ),
            "starrocksCnSpec",
        )

        self.assertEqual(
            {k: v for k, v in dedicated.items() if k not in FIXED_CACHE_KEYS},
            base,
        )


if __name__ == "__main__":
    unittest.main()
