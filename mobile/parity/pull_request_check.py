"""A pull request that changes one app only says so.

It changes mobile/features.json, or every commit that changes the shipped code of that app
has a line in its message:

    Mobile-Parity: ios-only <reason>

or `android-only`. Usage: bazel run //parity:pull_request_check -- --base origin/staging
"""

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys

FEATURES = "mobile/features.json"
PLATFORMS = ("ios", "android")
TEST_DIRECTORIES = {"Tests", "tests", "fuzz"}


def git(repository: Path, *arguments: str) -> str:
    return subprocess.run(
        ["git", *arguments], cwd=repository, check=True, stdout=subprocess.PIPE, encoding="utf-8"
    ).stdout


def shipped_by(path: str) -> str | None:
    """The app that ships this file."""
    top, _, rest = path.partition("/")
    platform, *directories = rest.split("/")[:-1] or [""]
    is_shipped = top == "mobile" and platform in PLATFORMS and not TEST_DIRECTORIES & set(directories)
    return platform if is_shipped else None


def problems(repository: Path, base: str) -> list[str]:
    try:
        start = git(repository, "merge-base", "HEAD", base).strip()
    except subprocess.CalledProcessError:
        return [f"no common commit of HEAD and {base}, so the changes of this pull request are not known"]
    names = ("--name-only", "--no-renames", "-z")
    changed = git(repository, "diff", *names, start, "HEAD").split("\0")
    apps = {app for app in map(shipped_by, changed) if app}
    if len(apps) != 1 or FEATURES in changed:
        return []

    app = apps.pop()
    line = re.compile(rf"^Mobile-Parity: {app}-only +\S", re.MULTILINE)
    found = []
    for commit in git(repository, "rev-list", f"{base}..HEAD").split():
        # Of a merge, this lists only where it differs from the merge that Git makes by itself.
        files = git(repository, "show", "--remerge-diff", "--format=", *names, commit).split("\0")
        if app in map(shipped_by, files) and not line.search(git(repository, "show", "-s", "--format=%B", commit)):
            found.append(git(repository, "show", "-s", "--format=%h %s", commit).strip())
    if not found:
        return []
    return [
        f"only the {app} app changes. Change the other app too, or update {FEATURES}, or add the line"
        f" 'Mobile-Parity: {app}-only <reason>' to the message of:",
        *found,
    ]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", required=True, help="the branch the pull request goes to")
    found = problems(Path(os.environ["BUILD_WORKSPACE_DIRECTORY"]), parser.parse_args().base)
    print("\n".join(["Mobile parity:", *found]) if found else "Mobile parity: nothing to do")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
