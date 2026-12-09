"""Fail when an overlay pulls a mirrored image the mirror list does not declare.

Images under mirror/ exist in this account's ECR only because
06-applications/mirror-artifacts.yaml names them and the mirror workflow copies
them. Bumping a tag in an overlay without adding it to that list produces a
deployment that cannot pull: the registry answers NotFound and the pod sits in
ImagePullBackOff, with nothing upstream reporting why.

  python3 scripts/check-mirror-coverage.py
  python3 scripts/check-mirror-coverage.py --selftest

Exit 0 = every mirrored reference with an explicit tag is declared.

Blind spot: a reference with no sibling tag takes the chart's default, which is
visible only after rendering. Those are listed as unchecked, not failed.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APPS = ROOT / "06-applications"
MANIFEST = APPS / "mirror-artifacts.yaml"

REPOSITORY = re.compile(r"^(\s*)repository:\s*(\S+)\s*$")
TAG = re.compile(r"^(\s*)tag:\s*(\S+)\s*$")
TARGET = re.compile(r"^\s*-?\s*target:\s*(\S+)\s*$")
# The chart appends the suffix itself, so the overlay's tag is not the whole tag.
UNPRIVILEGED = re.compile(r"^\s*useUnprivilegedImage:\s*true\s*$")


def normalise(value: str) -> str:
    """The mirror/... part of a reference, with any registry prefix removed."""
    value = value.strip().strip('"').strip("'")
    index = value.find("mirror/")
    return value[index:] if index >= 0 else value


def references(text: str) -> tuple[set[str], set[str]]:
    """Mirrored repository:tag pairs in one file, and the untagged repositories.

    A tag belongs to the repository above it when it sits at the same
    indentation and no key at a shallower indentation intervenes.
    """
    lines = text.splitlines()
    tagged: set[str] = set()
    untagged: set[str] = set()

    for i, line in enumerate(lines):
        match = REPOSITORY.match(line)
        if not match or "mirror/" not in match.group(2):
            continue
        indent, repository = len(match.group(1)), normalise(match.group(2))

        found = None
        unprivileged = False
        for following in lines[i + 1 :]:
            if not following.strip() or following.lstrip().startswith("#"):
                continue
            current = len(following) - len(following.lstrip())
            if current < indent:
                break
            if current != indent:
                continue
            tag = TAG.match(following)
            # A digest-pinned tag still names the tag the mirror list declares.
            if tag and found is None:
                found = normalise(tag.group(2)).split("@", 1)[0]
            elif UNPRIVILEGED.match(following):
                unprivileged = True
        if found:
            tagged.add(f"{repository}:{found}" + ("-unprivileged" if unprivileged else ""))
        else:
            untagged.add(repository)

    return tagged, untagged


def declared(text: str) -> set[str]:
    return {normalise(m.group(1)) for m in (TARGET.match(l) for l in text.splitlines()) if m}


def check(sources: dict[str, str], manifest: str) -> tuple[list[str], list[str]]:
    """Undeclared references, and the ones no tag could be read for."""
    have = declared(manifest)
    missing: list[str] = []
    unchecked: list[str] = []

    for name in sorted(sources):
        tagged, untagged = references(sources[name])
        missing += [f"{name}: {r} is not in mirror-artifacts.yaml" for r in sorted(tagged - have)]
        unchecked += [f"{name}: {r} takes the chart default tag" for r in sorted(untagged)]

    return missing, unchecked


def selftest() -> int:
    manifest = "artifacts:\n  - target: mirror/grafana/grafana:12.4.16\n  - target: mirror/w/w:3.7.3\n"

    cases: list[tuple[str, dict[str, str], int, int]] = [
        (
            "a declared repository and tag pass",
            {"a": "image:\n    repository: mirror/grafana/grafana\n    tag: 12.4.16\n"},
            0,
            0,
        ),
        (
            "an undeclared tag fails",
            {"a": "image:\n    repository: mirror/grafana/grafana\n    tag: 12.9.9\n"},
            1,
            0,
        ),
        (
            "a registry prefix is stripped before comparing",
            {"a": "image:\n    repository: <R>/mirror/grafana/grafana\n    tag: 12.4.16\n"},
            0,
            0,
        ),
        (
            "a quoted tag matches an unquoted target",
            {"a": "image:\n      repository: mirror/w/w\n      tag: \"3.7.3\"\n"},
            0,
            0,
        ),
        (
            "a comment between repository and tag is skipped",
            {"a": "image:\n    repository: mirror/grafana/grafana\n    # why\n    tag: 12.4.16\n"},
            0,
            0,
        ),
        (
            "a repository with no tag is reported as unchecked, not missing",
            {"a": "image:\n    repository: mirror/grafana/loki\n"},
            0,
            1,
        ),
        (
            "a sibling key between the two does not break the pairing",
            {"a": "image:\n    repository: mirror/w/w\n    pullPolicy: Always\n    tag: 3.7.3\n"},
            0,
            0,
        ),
        (
            "a chart repoURL is not an image reference",
            {"a": "source:\n      repoURL: <R>/mirror/bitnamicharts\n"},
            0,
            0,
        ),
        (
            "a digest-pinned tag compares on the tag alone",
            {"a": "image:\n    repository: mirror/w/w\n    tag: 3.7.3@sha256:abc\n"},
            0,
            0,
        ),
        (
            "the unprivileged flag is part of the effective tag",
            {"a": "image:\n  repository: mirror/q/q\n  tag: v1\n  useUnprivilegedImage: true\n"},
            1,
            0,
        ),
        (
            "a dedent ends the search before an unrelated tag",
            {"a": "a:\n    repository: mirror/x/y\nb:\n    tag: 1.0\n"},
            0,
            1,
        ),
    ]

    failures = 0
    for name, sources, want_missing, want_unchecked in cases:
        missing, unchecked = check(sources, manifest)
        if len(missing) != want_missing or len(unchecked) != want_unchecked:
            print(f"FAIL {name}: missing={missing} unchecked={unchecked}")
            failures += 1
        else:
            print(f"ok   {name}")

    print("selftest failed" if failures else "selftest passed")
    return 1 if failures else 0


def main() -> int:
    if "--selftest" in sys.argv:
        return selftest()

    if not MANIFEST.exists():
        print(f"::error::{MANIFEST} is missing")
        return 1

    sources = {
        str(p.relative_to(ROOT)): p.read_text(encoding="utf-8")
        for p in sorted(APPS.rglob("*.yaml"))
        if p != MANIFEST
    }
    missing, unchecked = check(sources, MANIFEST.read_text(encoding="utf-8"))

    for line in unchecked:
        print(f"unchecked  {line}")
    for line in missing:
        print(f"::error::{line}")

    if missing:
        print(f"\n{len(missing)} mirrored image(s) are referenced but never mirrored.")
        print("Add each to 06-applications/mirror-artifacts.yaml with its digest.")
        return 1

    print(f"\nEvery mirrored reference with an explicit tag is declared ({len(unchecked)} unchecked).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
