"""Fail when a classified store in the data layer is not selectable for backup.

A store without the tag is not backed up less often — it is not backed up at
all, and nothing at apply time says so. Rules: docs/security-baseline.md.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LAYER = ROOT / "04-data-and-ai" / "terraform"

RESOURCE = re.compile(r'^resource\s+"([a-z0-9_]+)"\s+"([a-z0-9_]+)"\s*\{', re.M)
CLASSIFIED = re.compile(r'^\s+"data:Classification"\s*=', re.M)
SELECTED = re.compile(r"\blocal\.backup_tag\b")

# Stores the control text excludes, with the reason it gives. A store is either
# selected for backup or listed here; silence is what this check exists to stop.
EXCLUDED = {
    "aws_s3_bucket.observability": "telemetry, which the control text excludes from backup",
    "aws_elasticache_replication_group.redis": "a cache, rebuilt rather than restored",
}


def block_at(text: str, open_brace: int) -> str:
    depth = 0
    for i in range(open_brace, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[open_brace : i + 1]
    raise ValueError("unterminated block")


def findings(files: list[tuple[str, str]], excluded: dict[str, str]) -> list[str]:
    out = []
    for name, text in files:
        for m in RESOURCE.finditer(text):
            block = block_at(text, m.end() - 1)
            if not CLASSIFIED.search(block):
                continue
            address = f"{m.group(1)}.{m.group(2)}"
            if address in excluded or SELECTED.search(block):
                continue
            out.append(
                f"{name}: {address} holds classified data but carries no backup tag. "
                f"Add local.backup_tag, or record it in EXCLUDED with the reason."
            )
    return out


def selftest() -> int:
    tagged = ('resource "aws_s3_bucket" "a" {\n  tags = merge(local.backup_tag, {\n'
              '    "data:Classification" = var.data_classification\n  })\n}\n')
    bare = ('resource "aws_s3_bucket" "b" {\n  tags = {\n'
            '    "data:Classification" = var.data_classification\n  }\n}\n')
    unclassified = 'resource "aws_s3_bucket" "c" {\n  tags = { Name = "x" }\n}\n'
    cases = [
        ("accepts a classified store that is selected", [("f", tagged)], {}, 0),
        ("catches a classified store that is not", [("f", bare)], {}, 1),
        ("an unclassified resource is not its business", [("f", unclassified)], {}, 0),
        ("an excluded store needs no tag", [("f", bare)], {"aws_s3_bucket.b": "why"}, 0),
        ("reads every resource in a file", [("f", tagged + "\n" + bare)], {}, 1),
    ]
    failed = 0
    for label, files, exc, want in cases:
        got = len(findings(files, exc))
        ok = got == want
        failed += 0 if ok else 1
        print(f"  {'ok' if ok else 'FAILED'}: {label} (expected {want}, got {got})")
    print("selftest failed" if failed else "selftest passed")
    return 1 if failed else 0


def main() -> int:
    if "--selftest" in sys.argv:
        return selftest()

    files = [(str(p.relative_to(ROOT)), p.read_text(encoding="utf-8"))
             for p in sorted(LAYER.glob("*.tf"))]

    problems = findings(files, EXCLUDED)
    if problems:
        for p in problems:
            print(f"::error::{p}")
        return 1

    classified = sum(
        1 for _, t in files for m in RESOURCE.finditer(t)
        if CLASSIFIED.search(block_at(t, m.end() - 1))
    )
    print(f"{classified} classified stores, {len(EXCLUDED)} excluded by the control text, "
          f"the rest selectable for backup")
    return 0


if __name__ == "__main__":
    sys.exit(main())
