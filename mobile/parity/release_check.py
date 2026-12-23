"""Neither app is released while the other lacks a feature without an approved reason.

Usage: bazel run //parity:release_check
It asks the GitHub API who wrote each approval. GITHUB_TOKEN is used when it is set.
"""

import datetime
import json
import os
from pathlib import Path
import sys
from typing import Callable
import urllib.request

import feature_list

PRODUCT_OWNER = "mfreeman451"
COMMENTS = "/repos/carverauto/serviceradar/issues/comments/"


def problems(document: dict, today: datetime.date, author_of: Callable[[str], str]) -> list[str]:
    """`author_of` returns the login of the user who wrote a comment, by the comment's ID."""
    found = []
    for feature in document["features"]:
        states = {platform: feature[platform]["state"] for platform in feature_list.PLATFORMS}
        for platform, other in (("ios", "android"), ("android", "ios")):
            entry, name = feature[platform], f"{feature['id']}, {platform}"
            if states[platform] == "planned" and states[other] == "done":
                found.append(f"{name}: planned, but done on {other}")
            if states[platform] == "planned" and entry["issue"] is None:
                found.append(f"{name}: planned without an issue")
            if states[platform] == "exception_pending":
                found.append(f"{name}: the product owner has not approved the exception")
            if states[platform] == "exception":
                if datetime.date.fromisoformat(entry["review_by"]) < today:
                    found.append(f"{name}: the exception was to be reviewed by {entry['review_by']}")
                author = author_of(feature_list.APPROVAL.fullmatch(entry["approval"]).group(1))
                if author != PRODUCT_OWNER:
                    found.append(f"{name}: {author} wrote the approval, not the product owner")
    return found


def comment_author(comment: str) -> str:
    request = urllib.request.Request(os.environ.get("GITHUB_API_URL", "https://api.github.com") + COMMENTS + comment)
    request.add_header("Accept", "application/vnd.github+json")
    if token := os.environ.get("GITHUB_TOKEN"):
        request.add_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(request, timeout=30) as answer:
        return json.load(answer)["user"]["login"]


def main() -> int:
    document = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    found = problems(document, datetime.datetime.now(datetime.timezone.utc).date(), comment_author)
    print("\n".join(["Mobile release refused:", *found]) if found else "Mobile release: both apps match")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
