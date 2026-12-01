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

RESOURCE = re.compile(r'resource\s+"([A-Za-z0-9_-]+)"\s+"([A-Za-z0-9_-]+)"\s*\{')
# No line anchor: an inline map is the house style for short tag sets.
CLASSIFIED = re.compile(r'"data:Classification"\s*=')
SELECTED = re.compile(r"\blocal\.backup_tag\b")
TAGS = re.compile(r"\btags\s*=")
OPEN, CLOSE = "{([", "})]"

# Stores the control text excludes, with the reason it gives. A store is either
# selected for backup or listed here; silence is what this check exists to stop.
EXCLUDED = {
    "aws_s3_bucket.observability": "telemetry, which the control text excludes from backup",
    "aws_elasticache_replication_group.redis": "a cache, rebuilt rather than restored",
}


def lex(text: str) -> tuple[list[bool], str]:
    """Split HCL into structure and prose.

    Returns a mask that is True only where a character is structural code, and
    a copy with comments blanked. Braces inside a string or a comment are
    content, not structure: `Name = "}}"` must not close the block.
    """
    code = [True] * len(text)
    out = list(text)
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        two = text[i : i + 2]
        if c == '"':  # string: keep it, but its braces are not structure
            code[i] = False
            i += 1
            while i < n and text[i] != '"':
                if text[i] == "\\":
                    code[i] = False
                    i += 1
                    if i < n:
                        code[i] = False
                        i += 1
                    continue
                code[i] = False
                i += 1
            if i < n:
                code[i] = False
                i += 1
            continue
        if c == "#" or two == "//":  # to end of line
            while i < n and text[i] != "\n":
                code[i], out[i] = False, " "
                i += 1
            continue
        if two == "/*":
            while i < n and text[i : i + 2] != "*/":
                code[i], out[i] = False, (" " if text[i] != "\n" else "\n")
                i += 1
            for _ in range(min(2, n - i)):
                code[i], out[i] = False, " "
                i += 1
            continue
        if two == "<<":  # heredoc: body is content
            m = re.match(r"<<-?([A-Za-z_][A-Za-z0-9_]*)", text[i:])
            if m:
                end = re.compile(r"^\s*" + re.escape(m.group(1)) + r"\s*$", re.M)
                nl = text.find("\n", i)
                stop = end.search(text, nl + 1) if nl != -1 else None
                last = stop.end() if stop else n
                for j in range(i, last):
                    code[j] = False
                i = last
                continue
        i += 1
    return code, "".join(out)


def expressions_only(text: str, code: list[bool]) -> str:
    """The text with everything that is not code blanked.

    Keys are quoted, so matching them needs the strings; references are not, so
    matching those must not. `Note = "local.backup_tag"` is a value, not a tag.
    """
    return "".join(
        c if code[i] else ("\n" if c == "\n" else " ") for i, c in enumerate(text)
    )


def balanced_end(text: str, code: list[bool], start: int) -> int:
    """Index just past the expression beginning at start, ignoring non-code."""
    depth = 0
    i = start
    while i < len(text):
        if code[i]:
            if text[i] in OPEN:
                depth += 1
            elif text[i] in CLOSE:
                depth -= 1
                if depth == 0:
                    return i + 1
                if depth < 0:
                    return i
            elif text[i] == "\n" and depth == 0 and i > start:
                return i
        i += 1
    return len(text)


def findings(files: list[tuple[str, str]], excluded: dict[str, str]) -> list[str]:
    out = []
    for name, text in files:
        code, clean = lex(text)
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
            if SELECTED.search(tags):
                continue
            out.append(
                f"{name}: {address} holds classified data but carries no backup tag. "
                f"Add local.backup_tag, or record it in EXCLUDED with the reason."
            )
    return out


def selftest() -> int:
    body = '    "data:Classification" = var.data_classification\n'
    tagged = 'resource "aws_s3_bucket" "a" {\n  tags = merge(local.backup_tag, {\n' + body + "  })\n}\n"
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
    cases = [
        ("accepts a classified store that is selected", tagged, {}, 0),
        ("catches a classified store that is not", bare, {}, 1),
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
