"""Fail when an IAM role this blueprint creates does not set a permissions boundary.

Rules and exemptions: docs/security-baseline.md. Run from the repository root.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# Every layer that may declare a role. Widening this to a bare glob would pull
# in the module fixtures and report roles the blueprint does not create.
LAYERS = [
    "01-bootstrap",
    "02-governance",
    "03-infrastructure",
    "04-data-and-ai",
    "05-compute",
]

RESOURCE = re.compile(r'^resource\s+"aws_iam_role"\s+"([A-Za-z0-9_]+)"\s*\{', re.M)

# Anchored on the assignment at the block's own indent: a mention in a comment,
# or the word inside a nested policy document, must not read as the argument.
BOUNDARY = re.compile(r"^\s{2}permissions_boundary\s*=", re.M)


def block_at(text: str, open_brace: int) -> str:
    """Return the resource block starting at the brace, by matching braces."""
    depth = 0
    for i in range(open_brace, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[open_brace : i + 1]
    raise ValueError("unterminated block")


def findings(files: list[tuple[str, str]]) -> list[str]:
    out = []
    for name, text in files:
        for m in RESOURCE.finditer(text):
            block = block_at(text, m.end() - 1)
            if not BOUNDARY.search(block):
                out.append(f"{name}: aws_iam_role.{m.group(1)} sets no permissions_boundary")
    return out


def selftest() -> int:
    good = 'resource "aws_iam_role" "a" {\n  name                 = "x"\n  permissions_boundary = local.permissions_boundary\n}\n'
    bad = 'resource "aws_iam_role" "b" {\n  name = "x"\n}\n'
    commented = 'resource "aws_iam_role" "c" {\n  name = "x"\n  # permissions_boundary = local.permissions_boundary\n}\n'
    nested = 'resource "aws_iam_role" "d" {\n  name = "x"\n  inline_policy {\n    permissions_boundary = "no"\n  }\n}\n'
    cases = [
        ("accepts a role that sets it", [("f", good)], 0),
        ("catches a role that does not", [("f", bad)], 1),
        ("a comment is not the argument", [("f", commented)], 1),
        ("a nested block is not the argument", [("f", nested)], 1),
        ("reads every role in a file", [("f", good + "\n" + bad)], 1),
    ]
    failed = 0
    for label, files, want in cases:
        got = len(findings(files))
        status = "ok" if got == want else "FAILED"
        if got != want:
            failed += 1
        print(f"  {status}: {label} (expected {want}, got {got})")
    print("selftest failed" if failed else "selftest passed")
    return 1 if failed else 0


def main() -> int:
    if "--selftest" in sys.argv:
        return selftest()

    files = []
    for layer in LAYERS:
        for path in sorted((ROOT / layer / "terraform").glob("*.tf")):
            files.append((str(path.relative_to(ROOT)), path.read_text(encoding="utf-8")))

    problems = findings(files)
    if problems:
        for p in problems:
            print(f"::error::{p}")
        print(
            "\nEvery role the blueprint creates carries the estate permissions boundary.\n"
            "Add: permissions_boundary = local.permissions_boundary\n"
            "A layer that had no roles before has no iam-boundary.tf either; copy one.",
            file=sys.stderr,
        )
        return 1

    roles = sum(len(RESOURCE.findall(t)) for _, t in files)
    print(f"{roles} roles, all setting a permissions boundary")
    return 0


if __name__ == "__main__":
    sys.exit(main())
