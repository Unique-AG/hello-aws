"""Split HCL into structure and prose, so a checker never matches a comment.

Shared by the Terraform checks in this directory. A pattern that reads a
commented-out argument as the argument reports a file clean that is not.
"""

from __future__ import annotations

import re

OPEN, CLOSE = "{([", "})]"


def lex(text: str) -> tuple[list[bool], str]:
    """Return a mask that is True only on structural code, and a copy with
    comments blanked. Braces inside a string or a comment are content, not
    structure: `Name = "}}"` must not close the block.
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
            interp = 0  # a "${...}" may hold its own quoted strings
            while i < n:
                if text[i] == "\\":
                    code[i] = False
                    i += 1
                    if i < n:
                        code[i] = False
                        i += 1
                    continue
                if text[i : i + 2] in ("${", "%{"):
                    interp += 1
                    code[i] = code[i + 1] = False
                    i += 2
                    continue
                if interp and text[i] == "}":
                    interp -= 1
                elif interp and text[i] == '"':
                    # Inner string: consume it whole, escapes included.
                    code[i] = False
                    i += 1
                    while i < n and text[i] != '"':
                        if text[i] == "\\":
                            code[i] = False
                            i += 1
                        if i < n:
                            code[i] = False
                            i += 1
                    if i < n:
                        code[i] = False
                        i += 1
                    continue
                elif not interp and text[i] == '"':
                    break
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
            # HCL identifiers admit hyphens, so <<-ROLE-DOC ends at ROLE-DOC.
            m = re.match(r"<<-?([A-Za-z_][A-Za-z0-9_-]*)", text[i:])
            if m:
                end = re.compile(r"^\s*" + re.escape(m.group(1)) + r"\s*$", re.M)
                nl = text.find("\n", i)
                stop = end.search(text, nl + 1) if nl != -1 else None
                if stop is None:
                    # Masking to the end would hide every later resource, and
                    # a checker that sees nothing reports the file clean.
                    raise ValueError(f"heredoc {m.group(1)} is never terminated")
                for j in range(i, stop.end()):
                    code[j] = False
                i = stop.end()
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


def split_top_level(expr: str) -> list[str]:
    """Split a comma-separated argument list on its own nesting level."""
    parts, depth, start = [], 0, 0
    for i, c in enumerate(expr):
        if c in OPEN:
            depth += 1
        elif c in CLOSE:
            depth -= 1
        elif c == "," and depth == 0:
            parts.append(expr[start:i])
            start = i + 1
    parts.append(expr[start:])
    return [p.strip() for p in parts if p.strip()]
