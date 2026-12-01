"""Fail when an IAM role this blueprint creates does not set a permissions boundary.

Rules and exemptions: docs/security-baseline.md. Run from the repository root.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

from hcl_text import balanced_end, expressions_only, lex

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

# Anchored on the assignment at the block's own indent: the word inside a
# nested policy document must not read as the argument. Matched against code
# only, so neither a comment nor a heredoc body can satisfy it.
BOUNDARY = re.compile(r"^\s{2}permissions_boundary\s*=", re.M)


def findings(files: list[tuple[str, str]]) -> list[str]:
    out = []
    for name, text in files:
        try:
            code, clean = lex(text)
        except ValueError as e:
            # A file the reader cannot account for is reported, never skipped:
            # skipping is what would let an unchecked role through.
            out.append(f"{name}: cannot be read reliably ({e})")
            continue
        bare = expressions_only(text, code)
        for m in RESOURCE.finditer(clean):
            if not code[m.end() - 1]:
                continue
            block = bare[m.start() : balanced_end(text, code, m.end() - 1)]
            if not BOUNDARY.search(block):
                out.append(f"{name}: aws_iam_role.{m.group(1)} sets no permissions_boundary")
    return out


def selftest() -> int:
    good = 'resource "aws_iam_role" "a" {\n  name                 = "x"\n  permissions_boundary = local.permissions_boundary\n}\n'
    bad = 'resource "aws_iam_role" "b" {\n  name = "x"\n}\n'
    commented = 'resource "aws_iam_role" "c" {\n  name = "x"\n  # permissions_boundary = local.permissions_boundary\n}\n'
    blocked = ('resource "aws_iam_role" "e" {\n  name = "x"\n  /*\n'
               "  permissions_boundary = local.permissions_boundary\n  */\n}\n")
    nested = 'resource "aws_iam_role" "d" {\n  name = "x"\n  inline_policy {\n    permissions_boundary = "no"\n  }\n}\n'
    braced = 'resource "aws_iam_role" "g" {\n  name                 = "}"\n  permissions_boundary = local.permissions_boundary\n}\n'
    heredoc = ('resource "aws_iam_role" "h" {\n  description = <<-DOC\n  }\n'
               "  permissions_boundary = local.permissions_boundary\n  DOC\n}\n")
    interp = ('resource "aws_iam_role" "i" {\n  name                 = "${replace(var.d, \")\", \"\")}"\n'
              "  permissions_boundary = local.permissions_boundary\n}\n")
    escaped = ('resource "aws_iam_role" "j" {\n  name                 = "$${literal}"\n'
               "  permissions_boundary = local.permissions_boundary\n}\n")
    objinterp = ('resource "aws_iam_role" "k" {\n'
                 '  name                 = "${replace(jsonencode({ a = 1 }), \")\", \"\")}"\n'
                 "  permissions_boundary = local.permissions_boundary\n}\n")
    hidden = 'locals {\n  marker = "$${"\n}\n\n' + bad
    comment_q = 'locals {\n  marker = "${ /* " */ 1 }"\n}\n\n' + bad
    heredoc_q = 'locals {\n  marker = "${chomp(<<-DOC\n"\nDOC\n)}"\n}\n\n' + bad
    # A declaration quoted inside a heredoc is prose. Counting it would make
    # the reader reject valid Terraform rather than catch a mis-read.
    heredoc_decl = ('locals {\n  example = <<-EOT\nresource "aws_iam_role" "x" {}\n'
                    "EOT\n}\n\n") + bad
    # A heredoc whose body nests one reusing its marker is read wrongly, and
    # the mis-read masks the role after it. It must be loud, not skipped.
    masked = ('resource "aws_iam_role" "m" {\n  permissions_boundary = local.permissions_boundary\n'
              '  description = <<-DOC\n${<<-DOC\ninner\nDOC\n}\n"\nDOC\n}\n\n') + bad
    cases = [
        ("accepts a role that sets it", [("f", good)], 0),
        ("catches a role that does not", [("f", bad)], 1),
        ("a line comment is not the argument", [("f", commented)], 1),
        ("a block comment is not the argument", [("f", blocked)], 1),
        ("a nested block is not the argument", [("f", nested)], 1),
        ("a brace in a string does not end the block", [("f", braced)], 0),
        ("a heredoc body is not the argument", [("f", heredoc)], 1),
        ("a quote inside an interpolation does not end the string", [("f", interp)], 0),
        ("$${ is literal, not an interpolation", [("f", escaped)], 0),
        ("an object inside an interpolation does not close it", [("f", objinterp)], 0),
        ("an escaped introducer does not hide a later role", [("f", hidden)], 1),
        ("a quote in an expression comment hides nothing", [("f", comment_q)], 1),
        ("a quote in an embedded heredoc hides nothing", [("f", heredoc_q)], 1),
        ("a declaration inside a heredoc is prose, not a block", [("f", heredoc_decl)], 1),
        ("a file the reader cannot account for is reported", [("f", masked)], 1),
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
