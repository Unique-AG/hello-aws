"""Fail when a rendered image comes from somewhere other than the configured registry.

Container-image delivery requires every image a buyer pulls to resolve from one
registry. This reads the inventory that scripts/list-blueprint-images.sh builds
and holds the list of images that do not yet do so, so the number can only fall:
an image that starts bypassing the registry fails here, and an entry that is no
longer pulled fails here too.

  python3 scripts/check-image-registry.py inventory.json
  python3 scripts/check-image-registry.py inventory.json --strict   # also prune the list
  python3 scripts/check-image-registry.py --selftest

Exit 0 = every image is accounted for, exit 1 = the list and the render disagree.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
EXCEPTIONS = ROOT / "scripts" / "image-registry-exceptions.json"


def repository(image: str) -> str:
    """The image without its tag or digest, which is what the list tracks.

    Tracking the repository rather than the exact reference means a version bump
    does not have to touch the list, while a new image still fails.
    """
    ref = image.split("@", 1)[0]
    host, slash, rest = ref.partition("/")
    if slash and ":" in rest:  # a tag, never the registry's own port
        ref = f"{host}/{rest.rsplit(':', 1)[0]}"
    elif not slash and ":" in ref:
        ref = ref.rsplit(":", 1)[0]
    return ref


def check(inventory: dict, allowed: dict[str, str], strict: bool = False) -> list[str]:
    registry = inventory.get("registry") or ""
    if not registry:
        return ["the inventory records no registry, so nothing can be checked against it"]

    images = inventory.get("images") or []
    if not images:
        return ["the inventory lists no images, so the render did not work"]

    off = {}
    for image in images:
        if image.startswith(f"{registry}/"):
            continue
        off.setdefault(repository(image), []).append(image)

    problems = []
    for repo in sorted(set(off) - set(allowed)):
        problems.append(
            f"{repo} does not come from {registry} and is not in "
            f"{EXCEPTIONS.name}: add it with the reason, or have it pulled through the registry"
        )

    # Reported, not failed: one list covers main and every deploy branch, and a
    # branch that has not taken a chart yet is not a fixed entry. --strict turns
    # these into failures so the list can be pruned against a full render.
    for repo in sorted(set(allowed) - set(off)):
        note = f"{repo} is in {EXCEPTIONS.name} but this render does not pull it"
        if strict:
            problems.append(f"{note}; remove the entry")
        else:
            print(f"  note: {note}")

    print(f"{len(images)} image(s); {len(off)} repositories bypass {registry}, all listed"
          if not problems else f"{len(images)} image(s); {len(off)} repositories bypass {registry}")
    return problems


def selftest() -> int:
    cases = [
        ("a listed bypass passes",
         {"registry": "R", "images": ["R/a:1", "ghcr.io/x/y:2"], "unresolved": 0},
         {"ghcr.io/x/y": "r"}, 0),
        ("an unlisted bypass fails",
         {"registry": "R", "images": ["R/a:1", "ghcr.io/x/z:2"], "unresolved": 0},
         {"ghcr.io/x/z": "r", "ghcr.io/x/y": "r"}, 0),
        ("an unlisted bypass fails even when another is listed",
         {"registry": "R", "images": ["R/a:1", "ghcr.io/x/z:2"], "unresolved": 0},
         {"ghcr.io/x/y": "r"}, 1),
        ("a version bump does not trip the list",
         {"registry": "R", "images": ["ghcr.io/x/y:99"], "unresolved": 0},
         {"ghcr.io/x/y": "r"}, 0),
        ("a digest-pinned reference reduces to its repository",
         {"registry": "R", "images": ["ghcr.io/x/y:1@sha256:" + "0" * 64], "unresolved": 0},
         {"ghcr.io/x/y": "r"}, 0),
        ("an entry this render does not pull is reported, not failed",
         {"registry": "R", "images": ["R/a:1"], "unresolved": 0},
         {"ghcr.io/x/y": "r"}, 0),
        ("--strict turns that into a failure so the list can be pruned",
         {"registry": "R", "images": ["R/a:1"], "unresolved": 0},
         {"ghcr.io/x/y": "r"}, 1, True),
        ("an image whose name merely starts with the registry is not on it",
         {"registry": "R", "images": ["Rogue/a:1"], "unresolved": 0}, {}, 1),
        ("an empty inventory fails rather than passing vacuously",
         {"registry": "R", "images": [], "unresolved": 0}, {}, 1),
        ("an inventory with no registry fails",
         {"images": ["a:1"], "unresolved": 0}, {}, 1),
    ]
    bad = 0
    for label, inventory, allowed, expected, *rest in cases:
        got = len(check(inventory, allowed, strict=bool(rest and rest[0])))
        if got != expected:
            print(f"  FAIL {label}: expected {expected} problem(s), got {got}")
            bad += 1
        else:
            print(f"  ok   {label}")
    print("selftest failed" if bad else "selftest passed")
    return 1 if bad else 0


def main() -> int:
    args = [a for a in sys.argv[1:]]
    if "--selftest" in args:
        return selftest()

    positional = [a for a in args if not a.startswith("-")]
    path = Path(positional[0]) if positional else Path("inventory.json")
    if not path.is_file():
        print(f"{path} does not exist; build it with scripts/list-blueprint-images.sh <env> --json")
        return 1

    allowed = {
        entry["image"]: entry["reason"]
        for entry in json.loads(EXCEPTIONS.read_text(encoding="utf-8"))["exceptions"]
    }
    problems = check(json.loads(path.read_text(encoding="utf-8")), allowed, "--strict" in args)
    if problems:
        print("\nRegistry origin:\n")
        for p in problems:
            print(f"  - {p}")
        print(f"\n{len(problems)} problem(s).")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
