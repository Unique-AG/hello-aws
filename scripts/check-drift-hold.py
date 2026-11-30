"""Hold a deploy advance while a layer it changes has unadopted drift.

Merging to the deploy branch is the apply, so the hold is a check on the
advance's pull request rather than a pause in a runner. See docs/security-baseline.md.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys

LAYER = re.compile(r"^(0[1-5]-[a-z-]+)/")
LABEL = re.compile(r"^drift:(0[1-5]-[a-z-]+)$")

# Inputs every layer is planned with. The deploy workflow triggers on exactly
# these three path shapes, so the hold reads a change the same way the apply
# does — a shared input that reaches no layer would be a hole straight through.
SHARED = (re.compile(r"^common\.auto\.tfvars$"), re.compile(r"^modules/"))


def layers_changed(paths: list[str], known: set[str]) -> set[str]:
    out = set()
    for p in paths:
        if any(r.match(p) for r in SHARED):
            return set(known)
        if m := LAYER.match(p):
            out.add(m.group(1))
    return out


def drift_by_layer(issues: list[dict]) -> dict[str, int]:
    """Map layer -> issue number for every open drift issue."""
    out = {}
    for issue in issues:
        for label in issue.get("labels", []):
            name = label["name"] if isinstance(label, dict) else label
            if m := LABEL.match(name):
                out[m.group(1)] = issue["number"]
    return out


def referenced(text: str, number: int) -> bool:
    """True when the pull request cites the issue, as #n and not as #nn."""
    return re.search(rf"#{number}(?![0-9])", text or "") is not None


def findings(paths: list[str], issues: list[dict], pr_text: str) -> list[str]:
    drift = drift_by_layer(issues)
    changed = layers_changed(paths, set(drift))
    out = []
    for layer in sorted(changed & set(drift)):
        number = drift[layer]
        if not referenced(pr_text, number):
            out.append(
                f"{layer} has unadopted drift: issue #{number}. "
                f"Reference #{number} in this pull request once the change adopts "
                f"the difference in code or removes it."
            )
    return out


def selftest() -> int:
    issues = [
        {"number": 7, "labels": [{"name": "drift:03-infrastructure"}]},
        {"number": 12, "labels": [{"name": "drift:05-compute"}]},
    ]
    cases = [
        ("holds a changed layer with drift", ["03-infrastructure/terraform/vpc.tf"], issues, "advance", 1),
        ("releases it when referenced", ["03-infrastructure/terraform/vpc.tf"], issues, "adopts #7", 0),
        ("ignores a layer the advance does not change", ["04-data-and-ai/x.tf"], issues, "advance", 0),
        ("holds each drifted layer it changes", ["03-infrastructure/a.tf", "05-compute/b.tf"], issues, "", 2),
        ("one reference does not release the other", ["03-infrastructure/a.tf", "05-compute/b.tf"], issues, "#7", 1),
        ("#70 is not a reference to #7", ["03-infrastructure/a.tf"], issues, "see #70", 1),
        ("no open drift, nothing held", ["03-infrastructure/a.tf"], [], "", 0),
        ("paths outside a layer are ignored", ["README.md", ".github/workflows/x.yaml"], issues, "", 0),
        ("a shared tfvars reaches every layer", ["common.auto.tfvars"], issues, "", 2),
        ("a shared module reaches every layer", ["modules/naming/main.tf"], issues, "", 2),
        ("a shared input can still be adopted", ["common.auto.tfvars"], issues, "#7 and #12", 0),
    ]
    failed = 0
    for label, paths, iss, text, want in cases:
        got = len(findings(paths, iss, text))
        ok = got == want
        failed += 0 if ok else 1
        print(f"  {'ok' if ok else 'FAILED'}: {label} (expected {want}, got {got})")
    print("selftest failed" if failed else "selftest passed")
    return 1 if failed else 0


def main() -> int:
    if "--selftest" in sys.argv:
        return selftest()

    base = os.environ["BASE_REF"]
    pr_text = os.environ.get("PR_TITLE", "") + "\n" + os.environ.get("PR_BODY", "")

    paths = subprocess.run(
        ["git", "diff", "--name-only", f"origin/{base}...HEAD"],
        capture_output=True, text=True, check=True,
    ).stdout.split()

    # One query per layer label: bounded and complete, where a single list call
    # would cap at --limit and silently drop a drift issue past the cap, which
    # releases the hold rather than holding it.
    #
    # From the base tree as well as the checkout. A pull request that deletes a
    # layer still lists its paths in the diff, so the layer counts as changed —
    # but it is gone from the checkout, so discovering it there would skip its
    # drift issue and let the deletion through unheld. The base carries every
    # layer that can hold drift; the checkout carries any the advance adds.
    in_base = subprocess.run(
        ["git", "ls-tree", "--name-only", f"origin/{base}"],
        capture_output=True, text=True, check=True,
    ).stdout.split()
    in_tree = [d.name for d in os.scandir(".") if d.is_dir()]
    layers = sorted({n for n in in_base + in_tree if LAYER.match(n + "/")})
    issues = []
    for layer in layers:
        out = subprocess.run(
            ["gh", "issue", "list", "--state", "open", "--label", f"drift:{layer}",
             "--json", "number,labels"],
            capture_output=True, text=True, check=True,
        ).stdout
        issues.extend(json.loads(out))

    problems = findings(paths, issues, pr_text)
    if problems:
        for p in problems:
            print(f"::error::{p}")
        return 1

    held = set(drift_by_layer(issues))
    changed = layers_changed(paths, set(layers))
    print(f"{len(changed)} layers changed, {len(held & changed)} with drift, all adopted")
    return 0


if __name__ == "__main__":
    sys.exit(main())
