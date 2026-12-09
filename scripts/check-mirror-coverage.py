"""Fail when an overlay pulls a mirrored image the mirror list does not declare.

Images under mirror/ exist in this account's ECR only because
06-applications/mirror-artifacts.yaml names them and the mirror workflow copies
them. Bumping a tag in an overlay without adding it to that list produces a
deployment that cannot pull: the registry answers NotFound and the pod sits in
ImagePullBackOff, with nothing upstream reporting why.

  python3 scripts/check-mirror-coverage.py
  python3 scripts/check-mirror-coverage.py --selftest

Exit 0 = every mirrored reference with an explicit tag is declared.

Two things it does not do. A reference with no sibling tag takes the chart's
default, which is visible only after rendering, so it is listed as unchecked
rather than guessed at. An image written as a flow mapping is refused rather
than parsed: pairing a repository with its own tag across nesting needs a real
YAML parser, and no overlay writes one that way.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APPS = ROOT / "06-applications"
MANIFEST = APPS / "mirror-artifacts.yaml"

# (?:\s+#.*)? so a trailing comment ends the value instead of rejecting the line.
REPOSITORY = re.compile(r"^(\s*)[\"']?repository[\"']?:\s*(\S+?)(?:\s+#.*)?\s*$")
TAG = re.compile(r"^\s*[\"']?tag[\"']?:\s*(\S+?)(?:\s+#.*)?\s*$")
TARGET = re.compile(r"^\s*-?\s*[\"']?target[\"']?:\s*(\S+?)(?:\s+#.*)?\s*$")
# The chart appends the suffix itself, so the overlay's tag is not the whole tag.
UNPRIVILEGED = re.compile(r"^\s*[\"']?useUnprivilegedImage[\"']?:\s*true(?:\s+#.*)?\s*$")
# Any mirrored repository inside braces, however deeply the braces nest. The
# key may be quoted: a flow mapping is often written as embedded JSON.
FLOW = re.compile(r"\{.*[\"']?repository[\"']?:\s*[\"']?\S*mirror/")
TRAILING = re.compile(r"\s+#.*$")


def normalise(value: str) -> str:
    """The mirror/... part of a reference, with any registry prefix removed."""
    value = value.strip().strip('"').strip("'")
    index = value.find("mirror/")
    return value[index:] if index >= 0 else value


def references(text: str) -> tuple[set[str], set[str], set[str]]:
    """Mirrored repository:tag pairs, untagged repositories, and refused lines.

    A tag belongs to the repository when both sit at the same indentation inside
    one mapping, in either order: a chart may list tag above repository.
    """
    lines = text.splitlines()
    tagged: set[str] = set()
    untagged: set[str] = set()
    refused: set[str] = set()

    def boundary(line: str, indent: int) -> bool:
        """True where a mapping ends: a dedent, or the next item of a sequence."""
        if not line.strip() or line.lstrip().startswith("#"):
            return False
        current = len(line) - len(line.lstrip())
        return current < indent or (current == indent and line.lstrip().startswith("-"))

    for i, line in enumerate(lines):
        if line.lstrip().startswith("#"):
            continue

        if "{" in line and FLOW.search(TRAILING.sub("", line)):
            refused.add(line.strip())
            continue

        match = REPOSITORY.match(line)
        if not match or "mirror/" not in match.group(2):
            continue
        indent, repository = len(match.group(1)), normalise(match.group(2))

        start = i
        while start > 0 and not boundary(lines[start - 1], indent):
            start -= 1
        end = i + 1
        while end < len(lines) and not boundary(lines[end], indent):
            end += 1

        found = None
        unprivileged = False
        for sibling in lines[start:end]:
            if len(sibling) - len(sibling.lstrip()) != indent:
                continue
            tag = TAG.match(sibling)
            # A digest-pinned tag still names the tag the mirror list declares.
            if tag and found is None:
                value = normalise(tag.group(1)).split("@", 1)[0]
                # An alias resolves to a version this reads no value from.
                found = None if value.startswith("*") else value
            elif UNPRIVILEGED.match(sibling):
                unprivileged = True

        if found:
            tagged.add(f"{repository}:{found}" + ("-unprivileged" if unprivileged else ""))
        else:
            untagged.add(repository)

    return tagged, untagged, refused


def declared(text: str) -> set[str]:
    return {normalise(m.group(1)) for m in (TARGET.match(l) for l in text.splitlines()) if m}


def check(sources: dict[str, str], manifest: str) -> tuple[list[str], list[str]]:
    """Undeclared or unreadable references, and the ones no tag could be read for."""
    have = declared(manifest)
    missing: list[str] = []
    unchecked: list[str] = []

    for name in sorted(sources):
        tagged, untagged, refused = references(sources[name])
        missing += [f"{name}: {r} is not in mirror-artifacts.yaml" for r in sorted(tagged - have)]
        missing += [
            f"{name}: write this image in block style, not a flow mapping: {r}"
            for r in sorted(refused)
        ]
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
            "a tag listed above repository is still paired",
            {"a": "image:\n    tag: 12.4.16\n    repository: mirror/grafana/grafana\n"},
            0,
            0,
        ),
        (
            "a trailing comment on the tag does not hide it",
            {"a": "image:\n    repository: mirror/grafana/grafana\n    tag: 12.9.9 # bumped\n"},
            1,
            0,
        ),
        (
            "a trailing comment on repository does not skip the reference",
            {"a": "image:\n    repository: mirror/grafana/grafana # mirrored\n    tag: 12.9.9\n"},
            1,
            0,
        ),
        (
            "a tag in the next sequence item does not pair",
            {"a": "c:\n  - image:\n      repository: mirror/x/y\n  - image:\n      tag: 1.0\n"},
            0,
            1,
        ),
        (
            "a flow mapping is refused, never half-read",
            {"a": "image: {repository: mirror/grafana/grafana, tag: 12.4.16}\n"},
            1,
            0,
        ),
        (
            "a flow mapping holding a nested one is refused",
            {"a": "t: {repository: mirror/grafana/tempo, tag: 9.9.9, m: {enabled: true}}\n"},
            1,
            0,
        ),
        (
            "a flow mapping nested inside another is refused",
            {"a": "g: {image: {repository: mirror/grafana/grafana}, s: {image: {repository: mirror/w/w}}}\n"},
            1,
            0,
        ),
        (
            "a commented-out flow mapping is not a live reference",
            {"a": "  # image: {repository: mirror/grafana/grafana, tag: 12.9.9}\n"},
            0,
            0,
        ),
        (
            "an empty flow value near a block reference is not refused",
            {"a": "nodeSelector: {}\nimage:\n    repository: mirror/w/w\n    tag: 3.7.3\n"},
            0,
            0,
        ),
        (
            "a quoted key in a flow mapping is still refused",
            {"a": "image: {\"repository\": mirror/grafana/grafana, \"tag\": 12.4.16}\n"},
            1,
            0,
        ),
        (
            "a quoted key in block style is still paired",
            {"a": "image:\n    \"repository\": mirror/grafana/grafana\n    \"tag\": 12.9.9\n"},
            1,
            0,
        ),
        (
            "an alias tag reads no version, so it is unchecked",
            {"a": "image:\n    repository: mirror/grafana/grafana\n    tag: *ver\n"},
            0,
            1,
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
