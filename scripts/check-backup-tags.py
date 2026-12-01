"""Fail when a classified store in the data layer is not selectable for backup.

A store without the tag is not backed up less often — it is not backed up at
all, and nothing at apply time says so. Rules: docs/security-baseline.md.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

from hcl_text import balanced_end, expressions_only, lex, split_top_level

ROOT = Path(__file__).resolve().parent.parent
LAYER = ROOT / "04-data-and-ai" / "terraform"

RESOURCE = re.compile(r'resource\s+"([A-Za-z0-9_-]+)"\s+"([A-Za-z0-9_-]+)"\s*\{')
# No line anchor: an inline map is the house style for short tag sets.
CLASSIFIED = re.compile(r'"data:Classification"\s*=')
TAGS = re.compile(r"\btags\s*=")
BACKUP = "local.backup_tag"
MERGE = re.compile(r"merge\((.*)\)", re.S)

# Stores the control text excludes, with the reason it gives. A store is either
# selected for backup or listed here; silence is what this check exists to stop.
EXCLUDED = {
    "aws_s3_bucket.observability": "telemetry, which the control text excludes from backup",
    "aws_elasticache_replication_group.redis": "a cache, rebuilt rather than restored",
    "aws_cloudwatch_log_group.aurora_postgresql": "a log group, which AWS Backup has no resource type for; retention and the CMK are what protect it",
}


def selects_backup(tags: str) -> bool:
    """True only where the backup map is applied unconditionally.

    A mere mention is not selection: `false ? local.backup_tag : {}` carries
    the reference and applies no tag. Anything this cannot read as an
    unconditional contribution is reported rather than assumed good.
    """
    expr = " ".join(tags.split())
    if expr == BACKUP:
        return True
    m = MERGE.fullmatch(expr)
    return bool(m) and any(a == BACKUP for a in split_top_level(m.group(1)))


def findings(files: list[tuple[str, str]], excluded: dict[str, str]) -> list[str]:
    out = []
    for name, text in files:
        try:
            code, clean = lex(text)
        except ValueError as e:
            out.append(f"{name}: cannot be read reliably ({e})")
            continue
        bare = expressions_only(text, code)
        for m in RESOURCE.finditer(clean):
            if not code[m.end() - 1]:
                continue
            end = balanced_end(text, code, m.end() - 1)
            block = clean[m.start() : end]
            if not CLASSIFIED.search(block):
                continue
            address = f"{m.group(1)}.{m.group(2)}"
            if address in excluded:
                continue
            # Only inside the tags expression: a reference in a comment is
            # already gone, and one in a description is not a tag.
            tm = TAGS.search(block)
            if tm:
                stop = balanced_end(block, code[m.start() : end], tm.end())
                # Matched against expressions only: a quoted "local.backup_tag"
                # is a value someone typed, not a tag that is applied.
                tags = bare[m.start() + tm.end() : m.start() + stop]
            else:
                tags = ""
            if selects_backup(tags):
                continue
            out.append(
                f"{name}: {address} holds classified data but carries no backup tag. "
                f"Add local.backup_tag as a direct argument of the tags merge, "
                f"or record it in EXCLUDED with the reason."
            )
    return out


def selftest() -> int:
    body = '    "data:Classification" = var.data_classification\n'
    tagged = 'resource "aws_s3_bucket" "a" {\n  tags = merge(local.backup_tag, {\n' + body + "  })\n}\n"
    among = ('resource "aws_s3_bucket" "i" {\n  tags = merge(module.naming.tags, local.backup_tag, {\n'
             + body + "  })\n}\n")
    bare = 'resource "aws_s3_bucket" "b" {\n  tags = {\n' + body + "  }\n}\n"
    inline = 'resource "aws_s3_bucket" "d" {\n  tags = { "data:Classification" = var.x, Name = "n" }\n}\n'
    commented = ('resource "aws_s3_bucket" "e" {\n  # TODO: add local.backup_tag\n'
                 "  tags = {\n" + body + "  }\n}\n")
    brace_str = ('resource "aws_s3_bucket" "f" {\n  tags = {\n    Name = "}}"\n' + body + "  }\n}\n")
    described = ('resource "aws_s3_bucket" "g" {\n  description = "local.backup_tag"\n'
                 "  tags = {\n" + body + "  }\n}\n")
    unclassified = 'resource "aws_s3_bucket" "c" {\n  tags = { Name = "x" }\n}\n'
    hyphen = 'resource "aws_s3_bucket" "customer-data" {\n  tags = {\n' + body + "  }\n}\n"
    literal = ('resource "aws_s3_bucket" "h" {\n  tags = {\n'
               '    Note = "local.backup_tag"\n' + body + "  }\n}\n")
    ternary = ('resource "aws_s3_bucket" "k" {\n  tags = merge({\n' + body
               + "  }, false ? local.backup_tag : {})\n}\n")
    nested = ('resource "aws_s3_bucket" "l" {\n  tags = merge(merge(local.backup_tag, {}), {\n'
              + body + "  })\n}\n")
    cases = [
        ("accepts a classified store that is selected", tagged, {}, 0),
        ("accepts it among other merged maps", among, {}, 0),
        ("catches a classified store that is not", bare, {}, 1),
        ("a conditional reference is not selection", ternary, {}, 1),
        ("an expression it cannot read is reported", nested, {}, 1),
        ("an unclassified resource is not its business", unclassified, {}, 0),
        ("an excluded store needs no tag", bare, {"aws_s3_bucket.b": "why"}, 0),
        ("sees an inline tag map", inline, {}, 1),
        ("a comment does not satisfy it", commented, {}, 1),
        ("a brace in a string does not end the block", brace_str, {}, 1),
        ("a reference outside tags does not satisfy it", described, {}, 1),
        ("a hyphen in the label is still a resource", hyphen, {}, 1),
        ("a quoted literal is not a reference", literal, {}, 1),
        ("reads every resource in a file", tagged + "\n" + bare, {}, 1),
    ]
    failed = 0
    for label, src, exc, want in cases:
        got = len(findings([("f", src)], exc))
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

    classified = 0
    for _, text in files:
        code, clean = lex(text)
        for m in RESOURCE.finditer(clean):
            if code[m.end() - 1] and CLASSIFIED.search(
                clean[m.start() : balanced_end(text, code, m.end() - 1)]
            ):
                classified += 1
    print(f"{classified} classified stores, {len(EXCLUDED)} excluded by the control text, "
          f"the rest selectable for backup")
    return 0


if __name__ == "__main__":
    sys.exit(main())
