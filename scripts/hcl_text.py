"""Split HCL into structure and prose, so a checker never matches a comment.

Shared by the Terraform checks in this directory. A pattern that reads a
commented-out argument as the argument reports a file clean that is not.
"""

from __future__ import annotations

import re

OPEN, CLOSE = "{([", "})]"

# A block header at column zero. Terraform files put every one there, and a
# string or comment never starts a line that way, so the reader must see all
# of them. Counting them is how a masked declaration is noticed.
TOP_LEVEL = re.compile(r"^(resource|data|module|locals|variable|output)\b", re.M)


def skip_heredoc(text: str, code: list[bool], i: int, out: list[str] | None = None) -> int:
    """Mask a heredoc from its `<<` to past its terminator; return that index.

    Returns i+2 when what follows `<<` is not a heredoc opener, so the caller
    treats it as ordinary text. `out` blanks the body in the prose copy too, so
    a block header quoted inside a heredoc is not counted as a declaration.
    """
    # HCL identifiers admit hyphens, so <<-ROLE-DOC ends at ROLE-DOC.
    m = re.match(r"<<-?([A-Za-z_][A-Za-z0-9_-]*)", text[i:])
    if not m:
        return i + 2
    end = re.compile(r"^\s*" + re.escape(m.group(1)) + r"\s*$", re.M)
    nl = text.find("\n", i)
    stop = end.search(text, nl + 1) if nl != -1 else None
    if stop is None:
        # Masking to the end would hide every later resource, and a checker
        # that sees nothing reports the file clean.
        raise ValueError(f"heredoc {m.group(1)} is never terminated")
    for j in range(i, stop.end()):
        code[j] = False
        if out is not None:
            out[j] = " " if text[j] != "\n" else "\n"
    return stop.end()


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
            # An interpolation holds an expression, which may carry comments
            # and heredocs of its own. A quote inside either is content: read
            # as syntax it consumes the real closing quote, and everything
            # after this string is then masked.
            if ch == "#" or text[i : i + 2] == "//":
                while i < n and text[i] != "\n":
                    code[i] = False
                    i += 1
                continue
            if text[i : i + 2] == "/*":
                while i < n and text[i : i + 2] != "*/":
                    code[i] = False
                    i += 1
                for _ in range(min(2, n - i)):
                    code[i] = False
                    i += 1
                continue
            if text[i : i + 2] == "<<":
                i = skip_heredoc(text, code, i)
                continue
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
            j = skip_heredoc(text, code, i, out)
            if j != i + 2:
                i = j
                continue
        i += 1

    # Every defect found in this reader has had one shape: a mis-read masks
    # text, the checker sees fewer resources, and the file passes. These two
    # assertions are against that shape rather than against any one construct,
    # so an unmodelled one stops CI instead of quietly narrowing the scan.
    depth = 0
    for k, ch in enumerate(text):
        if not code[k]:
            continue
        if ch in OPEN:
            depth += 1
        elif ch in CLOSE:
            depth -= 1
            if depth < 0:
                raise ValueError(f"unbalanced {ch!r} at offset {k}; the reader lost its place")
    if depth != 0:
        raise ValueError(f"{depth} unclosed delimiter(s); the reader lost its place")

    # Balance alone is not enough: a mis-read can mask a whole declaration and
    # still balance. A top-level header is never inside a string, so one the
    # prose copy shows and the code view does not is one a checker would skip.
    # Both sides exclude comments and heredoc bodies, so a header quoted inside
    # either is counted by neither and valid Terraform is not rejected.
    clean = "".join(out)
    declared = len(TOP_LEVEL.findall(clean))
    visible = len(TOP_LEVEL.findall(expressions_only(text, code)))
    if declared != visible:
        raise ValueError(
            f"{declared - visible} of {declared} top-level blocks are masked; "
            "the reader lost its place"
        )
    return code, clean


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
