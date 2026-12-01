"""Split HCL into structure and prose, so a checker never matches a comment.

Shared by the Terraform checks in this directory. A pattern that reads a
commented-out argument as the argument reports a file clean that is not.
"""

from __future__ import annotations

import re

OPEN, CLOSE = "{([", "})]"


def scan_template(text: str, code: list[bool], i: int) -> int:
    """Consume a quoted template from its opening quote; return the index past it.

    A template is not just "the text between two quotes". `"${f(")")}"` holds a
    quoted string inside an interpolation, `$${` is literal and introduces
    nothing, and an object expression's braces do not close the interpolation
    around them. Reading any of those wrongly ends the string early, and
    whatever follows is then mistaken for structure.
    """
    n = len(text)
    code[i] = False
    i += 1
    stack: list[int] = []  # one entry per open interpolation: its object depth
    while i < n:
        if text[i] == "\\":  # escape: the next character is content too
            code[i] = False
            i += 1
            if i < n:
                code[i] = False
                i += 1
            continue
        if text[i : i + 3] in ("$${", "%%{"):  # escaped, so literal text
            for _ in range(3):
                code[i] = False
                i += 1
            continue
        if text[i : i + 2] in ("${", "%{"):
            stack.append(0)
            code[i] = code[i + 1] = False
            i += 2
            continue
        ch = text[i]
        if stack:
            if ch == "{":  # an object expression, not the end of the template
                stack[-1] += 1
            elif ch == "}":
                if stack[-1]:
                    stack[-1] -= 1
                else:
                    stack.pop()
            elif ch == '"':
                i = scan_template(text, code, i)
                continue
        elif ch == '"':
            code[i] = False
            return i + 1
        code[i] = False
        i += 1
    return i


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
        if c == '"':
            i = scan_template(text, code, i)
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
