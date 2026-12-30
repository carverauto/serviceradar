import os
import subprocess
import sys
from pathlib import Path


def _paired_cert_exists(cert_dir: Path, key_name: str) -> bool:
    stem = key_name[: -len("-key.pem")]
    return (cert_dir / f"{stem}.pem").exists() or (cert_dir / f"{stem}-chain.pem").exists()


def main():
    directory, expected_version, *required = sys.argv[1:]
    cert_dir = Path(directory)
    secret = os.environ["SECRET_NAME"]

    missing = [name for name in required if not (cert_dir / name).exists()]
    baseline_missing = [
        name
        for name in ("root.pem", "root-key.pem", "runtime-cert-layout-version")
        if not (cert_dir / name).exists()
    ]
    if baseline_missing:
        reported = missing or baseline_missing
        print(f"Secret {secret} exists but is missing runtime cert files: {', '.join(reported)}")
        return 1

    # Every present required leaf certificate must verify against the current root. A leaf
    # kept from before a root rotation -- say, an identity whose workload was off
    # while the root was rotated -- would otherwise be preserved and fail mTLS.
    leaves = [
        name
        for name in required
        if name.endswith(".pem")
        and name != "root.pem"
        and not name.endswith("-key.pem")
        and (cert_dir / name).exists()
    ]
    invalid = []
    for name in leaves:
        result = subprocess.run(
            ["openssl", "verify", "-no_check_time", "-CAfile", cert_dir / "root.pem", cert_dir / name],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if result.returncode:
            invalid.append(name)
    if invalid:
        print(f"Secret {secret} has runtime cert files that do not verify against root.pem: {', '.join(invalid)}")
        return 1

    version = (cert_dir / "runtime-cert-layout-version").read_text(encoding="utf-8").strip()
    if version != expected_version:
        print(f"Secret {secret} has runtime cert layout version {version or 'unset'}; "
              f"expected {expected_version}. Regenerating runtime certs.")
        return 1

    if missing:
        print(f"Secret {secret} exists but is missing runtime cert files: {', '.join(missing)}")
        orphaned_key = any(
            name.endswith("-key.pem") and _paired_cert_exists(cert_dir, name)
            for name in missing
        )
        return 1 if orphaned_key else 2

    print(f"Secret {secret} already exists with required runtime certs; preserving current runtime certs")
    return 0


if __name__ == "__main__":
    sys.exit(main())
