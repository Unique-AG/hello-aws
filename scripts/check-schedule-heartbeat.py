"""Report a scheduled workflow that stopped running, or stopped succeeding.

A scheduled workflow's only output is a row in a run list nobody reads, so one
can fail every night for weeks without anyone noticing. This reads the run
history of each workflow below and reports two separate faults:

  stale   — no scheduled run started inside the window, so the cron is not
            firing at all. A failure handler inside the workflow cannot catch
            this, because a workflow that never runs never fails.
  failing — it runs, but has not succeeded inside the window.

Some workflows fail by design and are listed with expect_failure: the image
scan fails on a HIGH or CRITICAL finding, the drift check fails on drift and
opens its own issue, and this heartbeat fails when it finds a fault. For those
only staleness is a fault.

The caller turns the report into one labelled issue, refreshed while it holds
and closed when it clears, the way sbx.drift.yaml does for drift.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone

REPO = "Unique-AG/hello-aws"

# hours: how long after a run is due before its absence is a fault. Each allows
# one missed occurrence plus slack, so a single skipped night is not an alert.
WATCHED = {
    "image.scan.yaml": dict(hours=36, expect_failure=True, note="daily 02:23; fails on a HIGH or CRITICAL finding"),
    "sbx.drift.yaml": dict(hours=36, expect_failure=True, note="daily 03:17; fails on drift and opens its own issue"),
    "zitadel.reconcile.yaml": dict(hours=30, expect_failure=False, note="daily 06:41"),
    "e2e-smoke.yaml": dict(hours=96, expect_failure=False, note="weekdays 04:30; the window spans a weekend"),
    "e2e-watchdog.yaml": dict(hours=3, expect_failure=False, note="every few minutes"),
    "management-server.refresh.yaml": dict(hours=408, expect_failure=False, note="the 1st and 15th, 04:41"),
    # Itself: it fails whenever it finds a fault, so requiring success would make
    # one fault keep it red for ever. Listed so the coverage check stays complete.
    "schedule.heartbeat.yaml": dict(hours=30, expect_failure=True, note="daily 08:53; fails when it finds a fault"),
}


def gh_json(path: str) -> dict:
    out = subprocess.run(
        ["gh", "api", path], capture_output=True, text=True, check=False
    )
    if out.returncode != 0:
        raise RuntimeError(f"gh api {path} failed: {out.stderr.strip()[:200]}")
    return json.loads(out.stdout or "{}")


def newest(runs: list[dict], event: str | None = None, success: bool = False) -> dict | None:
    for r in runs:
        if event and r.get("event") != event:
            continue
        if success and r.get("conclusion") != "success":
            continue
        return r
    return None


def check(now: datetime, fetch=gh_json) -> list[dict]:
    faults = []
    for wf, cfg in sorted(WATCHED.items()):
        limit = now - timedelta(hours=cfg["hours"])
        try:
            meta = fetch(f"repos/{REPO}/actions/workflows/{wf}")
        except RuntimeError as e:
            faults.append(dict(workflow=wf, kind="unreadable", detail=str(e), note=cfg["note"]))
            continue

        if meta.get("state") != "active":
            faults.append(dict(workflow=wf, kind="disabled",
                               detail=f"workflow state is {meta.get('state')}", note=cfg["note"]))
            continue

        # 2: one unreadable run list must not lose the faults already found.
        try:
            runs = fetch(f"repos/{REPO}/actions/workflows/{wf}/runs?event=schedule&per_page=50").get("workflow_runs", [])
        except RuntimeError as e:
            faults.append(dict(workflow=wf, kind="unreadable", detail=str(e), note=cfg["note"]))
            continue

        # Scheduled history decides both answers. A hand dispatch proves nothing
        # about the cron, and a successful one would otherwise clear a failing
        # schedule -- which is what someone does to correct the very drift the
        # nightly run keeps failing to report.
        last = newest(runs, event="schedule")
        if last is None or parse(last["created_at"]) < limit:
            when = last["created_at"][:16] if last else "never"
            faults.append(dict(workflow=wf, kind="stale",
                               detail=f"last scheduled run {when}, window {cfg['hours']}h", note=cfg["note"]))
            continue

        if not cfg["expect_failure"]:
            ok = newest(runs, event="schedule", success=True)
            if ok is None or parse(ok["created_at"]) < limit:
                when = ok["created_at"][:16] if ok else "never"
                faults.append(dict(workflow=wf, kind="failing",
                                   detail=f"last success {when}, window {cfg['hours']}h;"
                                          f" newest run {last['conclusion']}", note=cfg["note"]))
    return faults


def parse(ts: str) -> datetime:
    return datetime.fromisoformat(ts.replace("Z", "+00:00"))


def scheduled_on_disk() -> set[str]:
    """Every workflow in this repository that carries a cron."""
    d = pathlib.Path(__file__).resolve().parent.parent / ".github" / "workflows"
    return {f.name for f in sorted(d.glob("*.y*ml"))
            if re.search(r"^\s*-?\s*cron:", f.read_text(encoding="utf-8"), re.M)}


def selftest() -> int:
    now = datetime(2026, 12, 28, 12, 0, tzinfo=timezone.utc)
    fresh, old = "2026-12-28T06:41:00Z", "2026-12-08T06:41:00Z"

    assert parse(fresh) > now - timedelta(hours=30)
    assert parse(old) < now - timedelta(hours=30)

    runs = [dict(event="schedule", conclusion="failure", created_at=fresh),
            dict(event="schedule", conclusion="success", created_at=old)]
    # It is running, so not stale; it has not succeeded in the window, so failing.
    assert newest(runs, event="schedule")["created_at"] == fresh
    assert newest(runs, success=True)["created_at"] == old

    # A hand dispatch must not count as the cron firing ...
    assert newest([dict(event="workflow_dispatch", conclusion="success", created_at=fresh)],
                  event="schedule") is None
    # ... nor satisfy the success check, or correcting drift by hand would
    # silence the schedule that is failing to report it.
    mixed = [dict(event="workflow_dispatch", conclusion="success", created_at=fresh),
             dict(event="schedule", conclusion="failure", created_at=fresh)]
    assert newest(mixed, success=True)["event"] == "workflow_dispatch"
    assert newest(mixed, event="schedule", success=True) is None

    assert all(c["hours"] > 0 for c in WATCHED.values())

    # Recovery: everything is healthy but the previous heartbeat was red, because
    # it had found a fault. That must read as clear, or the issue never closes.
    def fake(path: str) -> dict:
        if "/runs" not in path:
            return dict(state="active")
        red = "schedule.heartbeat.yaml" in path
        return dict(workflow_runs=[dict(event="schedule", created_at=now.isoformat(),
                                        conclusion="failure" if red else "success")])
    assert check(now, fake) == []

    # The list above is the thing most likely to rot: a workflow gains a cron
    # and nobody adds it here, which is this tool's own failure mode one level
    # up. Both directions are checked, so CI says so instead of the watch
    # quietly narrowing.
    on_disk = scheduled_on_disk()
    assert not (on_disk - set(WATCHED)), \
        f"scheduled but unwatched: {sorted(on_disk - set(WATCHED))}"
    assert not (set(WATCHED) - on_disk), \
        f"watched but no longer scheduled: {sorted(set(WATCHED) - on_disk)}"
    print(f"selftest ok: {len(WATCHED)} workflows watched")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--selftest", action="store_true", help="check the logic without the network")
    args = ap.parse_args()
    if args.selftest:
        return selftest()

    faults = check(datetime.now(timezone.utc))
    print(json.dumps(faults, indent=2))
    if not faults:
        print("every watched schedule is running and, where required, succeeding", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
