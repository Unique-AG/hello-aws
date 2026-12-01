"""Hold a deploy advance while any layer has unadopted drift.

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


def deploys(paths: list[str]) -> bool:
    """True when merging this change starts the apply."""
    return any(
        any(r.match(p) for r in SHARED) or LAYER.match(p) for p in paths
    )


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


def findings(
    paths: list[str],
    issues: list[dict],
    pr_text: str,
    deploying: bool | None = None,
) -> list[str]:
    # The apply runs every layer, whatever the advance touched, so a change
    # that deploys at all must adopt every open drift rather than only its own.
    if deploying is None:
        deploying = deploys(paths)
    if not deploying:
        return []
    drift = drift_by_layer(issues)
    out = []
    for layer in sorted(drift):
        number = drift[layer]
        if not referenced(pr_text, number):
            out.append(
                f"{layer} has unadopted drift: issue #{number}. "
                f"The apply runs every layer, so reference #{number} in this pull "
                f"request once the change adopts the difference in code or removes it."
            )
    return out


def selftest() -> int:
    issues = [
        {"number": 7, "labels": [{"name": "drift:03-infrastructure"}]},
        {"number": 12, "labels": [{"name": "drift:05-compute"}]},
    ]
    cases = [
        ("holds every open drift once the change deploys", ["03-infrastructure/terraform/vpc.tf"], issues, "advance", None, 2),
        ("one reference does not release the other", ["03-infrastructure/a.tf"], issues, "adopts #7", None, 1),
        ("releases when every drift is adopted", ["03-infrastructure/a.tf"], issues, "adopts #7 and #12", None, 0),
        ("a layer the advance does not touch is applied too", ["04-data-and-ai/x.tf"], issues, "advance", None, 2),
        ("#70 is not a reference to #7", ["03-infrastructure/a.tf"], issues, "see #70 and #12", None, 1),
        ("no open drift, nothing held", ["03-infrastructure/a.tf"], [], "", None, 0),
        ("a change that does not deploy is exempt", ["README.md", ".github/workflows/x.yaml"], issues, "", None, 0),
        ("a shared tfvars reaches every layer", ["common.auto.tfvars"], issues, "", None, 2),
        ("a shared module reaches every layer", ["modules/naming/main.tf"], issues, "", None, 2),
        ("a shared input can still be adopted", ["common.auto.tfvars"], issues, "#7 and #12", None, 0),
        ("the deploy path holds with no diff to read", [], issues, "", True, 2),
        ("the deploy path releases on the same evidence", [], issues, "#7 and #12", True, 0),
    ]
    failed = 0
    for label, paths, iss, text, deploying, want in cases:
        got = len(findings(paths, iss, text, deploying))
        ok = got == want
        failed += 0 if ok else 1
        print(f"  {'ok' if ok else 'FAILED'}: {label} (expected {want}, got {got})")
    print("selftest failed" if failed else "selftest passed")
    return 1 if failed else 0


def main() -> int:
    if "--selftest" in sys.argv:
        return selftest()

    # On the deploy branch the apply is already running: there is no base to
    # diff against, and every layer is applied whatever the push contained.
    deploying = True if "--deploying" in sys.argv else None
    pr_text = os.environ.get("PR_TITLE", "") + "\n" + os.environ.get("PR_BODY", "")

    paths: list[str] = []
    names = [d.name for d in os.scandir(".") if d.is_dir()]
    if deploying:
        # A layer the advance deletes is gone from the checkout, but the apply
        # still ran and its drift label is still there. Discovering only from
        # the tree would drop that layer and release the hold.
        # Paginated, not capped: a fixed --limit counts every label in the
        # repository, so a drift label past the cap would release the hold.
        labels = subprocess.run(
            ["gh", "api", "--paginate", "repos/{owner}/{repo}/labels",
             "--jq", ".[].name"],
            capture_output=True, text=True, check=True,
        ).stdout.split()
        names += [n.split(":", 1)[1] for n in labels if n.startswith("drift:")]
    if deploying is None:
        base = os.environ["BASE_REF"]
        paths = subprocess.run(
            ["git", "diff", "--name-only", f"origin/{base}...HEAD"],
            capture_output=True, text=True, check=True,
        ).stdout.split()
        # From the base tree as well as the checkout. A pull request that
        # deletes a layer still lists its paths in the diff, so the layer
        # counts as changed — but it is gone from the checkout, so discovering
        # it there alone would skip its drift issue.
        names += subprocess.run(
            ["git", "ls-tree", "--name-only", f"origin/{base}"],
            capture_output=True, text=True, check=True,
        ).stdout.split()

    # One query per layer label: bounded and complete, where a single list call
    # would cap at --limit and silently drop a drift issue past the cap, which
    # releases the hold rather than holding it.
    layers = sorted({n for n in names if LAYER.match(n + "/")})
    issues = []
    for layer in layers:
        out = subprocess.run(
            ["gh", "issue", "list", "--state", "open", "--label", f"drift:{layer}",
             "--json", "number,labels"],
            capture_output=True, text=True, check=True,
        ).stdout
        issues.extend(json.loads(out))

    problems = findings(paths, issues, pr_text, deploying)
    if problems:
        for p in problems:
            print(f"::error::{p}")
        return 1

    held = len(drift_by_layer(issues))
    if deploying or deploys(paths):
        print(f"{held} layers with open drift, all adopted")
    else:
        print("this change does not reach the apply; drift is not held against it")
    return 0


if __name__ == "__main__":
    sys.exit(main())
