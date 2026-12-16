# Load testing a release candidate

What is driven, what the pass rule is, and what a passing run does and does not
prove. The companion to `observability-baseline.md`: an entry here is a
decision with a reason, not a reminder to do something later.

A release candidate is load-tested on the non-production installation before it
is published (CA 13.5, AWS-RES-20). `release.yaml` refuses to publish a release
that has no passing load test at its commit, unless a CISO exception is
recorded against it.

## What is measured

Five scenarios, each its own k6 suite under `e2e/load/`, selected by the
`suite` input on `load-test.yaml`. The release gate drives **chat** alone; the
others are for the quarterly run.

| Suite | What it drives | Clock stops when |
|---|---|---|
| `chat` | A question through the gateway | The answer is complete |
| `ingestion` | Reserve, upload, finalize, index | A chunk exists — searchable, not merely accepted |
| `retrieval` | Search at the retrieval service | The hits come back |
| `agent` | An agent turn that uses tools | The ANSWER segment completes |
| `model` | Calls through the model gateway | The completion returns |

Each ends in the same PASS/FAIL verdict and writes the same `load-summary.json`,
so one reader handles every scenario's evidence.

Two of them refuse to pass on a technicality the others cannot hit:

- **Ingestion** waits for a chunk, not for a finished state. A document can be
  marked ingested and still not be findable, and findable is the promise.
- **Agent** fails a turn that answered with no intermediate step. That is a
  plain completion, not an agent run, and letting it pass would mean the
  scenario silently stopped testing tools.

Each suite carries its own default arrival rate, because a rate that suits chat
(6/min) would barely exercise retrieval (60/min) and would overwhelm ingestion
(3/min). The quarterly run overrides them to 1.5x the quarter's production peak.

## The targets

Each suite's defaults are the agreed targets from the performance-targets page.
They can still be overridden per run with `LOAD_TARGET_*`, and the evidence
records which source was used in `targets_source`.

| Suite | Gated on | p95 | p99 | Error rate |
|---|---|---|---|---|
| chat | answer time | 30 s | 60 s | < 1% of questions |
| ingestion | upload to searchable | 5 min | 15 min | < 1% of documents |
| retrieval | search request time | 1 s | 2.5 s | < 0.5% of requests |
| agent | **each step**, not the turn | 20 s | 45 s | < 2% |
| model | **time to first token** | 3 s | 8 s | < 2%, throttles included |

Two of these are easy to measure wrongly, and both would read as passing:

- **The agent target governs steps, not turns.** A turn of twelve quick steps
  and one long stall passes a turn threshold and fails the target that matters,
  so the threshold is on `agent_step_ms`. The turn is reported beside it,
  ungated, because it is the number a reader expects to see.
- **The model target is the first token, not the whole completion.** k6 cannot
  consume a server-sent-event body chunk by chunk, so the suite streams the
  request and takes time-to-first-byte: with streaming on, the gateway's first
  chunk leaves as soon as the first token exists, so the two coincide to within
  one chunk. The evidence calls the field `ttft` and reports the whole call
  separately, rather than relabelling one as the other.

### What the suites do not cover

- **The ingestion queue-drain condition.** The target also asks that the queue
  drain within 30 minutes of the load stopping. That is a measurement taken
  after the run, not during it, so it belongs with the report rather than
  inside k6.
- **Per-tool-call times.** The suite times each agent *step*; a step may be one
  tool call or none. Tool-call times come from the traces at report time.
- **Throughput per replica and per node.** A function of the driven rate and
  the replica count at the time of the run, so it is derived in the report from
  the evidence and the cluster state, not emitted by k6.
- **The reference document.** The ingestion targets are set against a 10 MB PDF
  of about 50 pages. Point `LOAD_DOC_PATH` at it for a run the targets apply
  to; without one the suite generates text of the same size, which exercises
  the pipeline but not PDF parsing. The evidence records which was used, so a
  generated-text run is not mistaken for one that met the target.

The measurement is deliberately conservative at both ends:

- The clock starts before the `messageCreate` request leaves and stops on the
  first poll that sees the answer completed. Polling can only **over**-report
  latency, never flatter it.
- An answer that comes back empty, or carrying an error notice, counts as a
  failed question rather than a fast one.
- Each question carries a distinct suffix. An identical prompt would be served
  from the model's prompt cache and report a latency no real user ever sees.

k6, not the Playwright suite in `e2e/`: Playwright's parallelism is workers,
not arrival rate, and it has no percentile machinery. The two suites share the
`e2e-aws-suite` concurrency group — one tenant and one test user cannot serve
two suites at once, and a competing suite would distort the very latency this
one measures.

## The pass rule

A run is a PASS only when **all five** hold. The defaults below are chat's;
every suite applies the same five rules against its own targets:

| Check | Default | Why it is there |
|---|---|---|
| p95 answer time | < 30 000 ms | The chat latency target |
| p99 answer time | < 60 000 ms | The chat tail target |
| Failed questions | < 1% | A fast deployment that errors is not a passing one |
| Dropped iterations | 0 | It sustained the driven rate |
| Interrupted iterations | 0 | No question vanished at the end of the run |

The last two are the easy ones to leave out and they matter most, because both
hide a question rather than failing it. k6 **drops** an arrival it has no free
VU for, so a deployment that cannot keep up quietly under-drives itself and
reports flattering percentiles. It **interrupts** a question still in flight
when the run stops, and an interrupted question is neither answered nor
counted as an error — at 60 questions against a 1% threshold, one silently
omitted question is enough to turn a FAIL into a PASS. Both are hard zeros.

The two are enforced differently, which is worth knowing before changing
either. `dropped_iterations` is a k6 metric, so it is a k6 threshold. There is
**no** interrupted-iteration metric in k6 — it has been proposed and never
shipped — so a threshold naming one would reference a metric that does not
exist. Interruptions are counted instead as the gap between two counters the
scenario keeps itself, one incremented when a question starts and one when its
measurement ends, and the verdict carries that check. The gate reads the
verdict rather than k6's exit status, so the check lands in the right place.

Because completion is counted before each question deletes its chat, a run
that stops during that housekeeping does not read as a lost question: the
question was asked, answered and measured. The graceful stop still allows the
turn budget plus 30 seconds, and the cleanup request is capped at 10 seconds.

Comparisons are strict, so a p95 of exactly 30 000 ms is a FAIL. A run that
answered **nothing** is a FAIL as well — empty percentiles must not read as a
pass, the same way an empty test suite must not.

Override any threshold with `LOAD_TARGET_P95_MS`, `LOAD_TARGET_P99_MS` or
`LOAD_TARGET_ERROR_RATE`. A deployment with targets of its own should set the
`LOAD_TARGETS_SOURCE` repository variable to the versioned document they come
from; it is copied into the evidence so a reader a year later can check the
numbers against their source.

## The driven load

**Default: 6 questions per minute for 10 minutes — 60 questions.**

This is a stated baseline, not a measurement. The real number comes from the
latest quarterly load ticket, which sets it at 1.5× the quarter's peak; until
one exists the default stands in, and the evidence records whichever value the
run actually used, so it is never ambiguous which it was. Pass it as the
`rate_per_minute` and `duration` inputs.

**Cost.** Every question is a real model call on the sandbox and spends real
Bedrock quota (AWS-RES-21) and real money. The run itself is cheap; the rate is
what to watch:

```
cost per run  =  rate_per_minute × duration_minutes × cost per question
```

At the default that is 60 questions. A short question and answer is on the
order of a couple of thousand tokens all told, so at the default the run costs
well under a dollar for a mid-priced model — but the figure scales linearly
with the rate, and the fleet's larger models cost several times more per token.
Work it out for the model the space is actually configured with before raising
the rate; a 10× rate for an hour is a different conversation from a 10-minute
baseline. **The procedure owner for the driven-load number is the Platform
engineering lead.**

## How it runs

`load-test.yaml` has three triggers:

- `workflow_dispatch` — run it by hand, with the rate, duration and release
  candidate as inputs. The gate matches the evidence to the commit being
  released, so a first publication wants a run from the tip of `main`. To
  re-publish an existing tag, **start the run from `main` and name the tag in
  `release_tag`**: the run attests that tag's commit instead of the branch
  tip. Starting it from the tag ref itself does not work — the AWS role's
  trust policy lists `main` and the deploy branch only, so a tag-ref run
  cannot authenticate and never reaches the cluster.
- `workflow_call` — for another workflow in this repository.
- `repository_dispatch`, type `monorepo-release` — the intended automatic
  path: the monorepo's release workflow fires it when a release is cut, so the
  candidate is tested without anyone remembering to start it.

The run waits for the front door to serve three consecutive good checks before
driving anything. Measuring latency through a rollout measures the rollout.

The k6 version is pinned in the workflow. Pinning the setup action's digest
does not pin k6 — its `k6-version` input has no default and an unset one
installs whatever is latest that day — and a gate whose tool can change
without a commit is not a gate. The scenario's assumptions about which metrics
k6 provides were checked against the pinned version.

### Prerequisites someone has to provision

These are deliberately listed rather than silently defaulted. Until the first
is in place the control is satisfied by `workflow_dispatch`, and the automatic
trigger is a one-line addition to the monorepo afterwards.

| What | Where | Note |
|---|---|---|
| Credential for the cross-repository dispatch | the monorepo | A **GitHub App** scoped to `contents: write` on this repository, not a PAT — same reasoning as AWS-IAM-13. A PAT carries a person's whole access and outlives their need for it |
| `LOAD_ASSISTANT_ID` | repository variable | Optional. Unset drives the tenant's default chat space, which is what the browser watchdog exercises |
| `LOAD_TARGETS_SOURCE` | repository variable | Optional. The versioned document the targets come from |
| `CISO_EXCEPTION_HOST` | repository variable | Required before any exception can be published. Restricts exception links to one host; see below |

## The evidence

Each run publishes a `load-validation` artifact holding `validation.json`, kept
for 90 days. It carries **numbers only** — artifacts on this repository are
public, so no answer text and no request body ever reaches the file.

```json
{
  "target": "<commit the run tested>",
  "release_candidate": "2026.46.1",
  "deploy_start": "<deploy/sbx before the run>",
  "deploy_end": "<deploy/sbx after the run>",
  "deploy_pins": ["2026.46.1"],
  "scenario": "chat",
  "targets": { "p95_ms": 30000, "p99_ms": 60000, "error_rate": 0.01 },
  "load": { "rate_per_minute": 6, "duration": "10m", "assistant": "default" },
  "measured": {
    "answered": 60, "p50_ms": 8000, "p95_ms": 21000, "p99_ms": 45000,
    "max_ms": 46000, "error_rate": 0, "dropped_iterations": 0,
    "interrupted_iterations": 0, "throughput_per_minute": 6
  },
  "verdict": "PASS"
}
```

`release.yaml` publishes only when the evidence clears every one of these:

- `target` is the commit being released,
- `verdict` is `PASS`,
- `deploy_start == deploy_end`, and both equal `deploy/sbx` as it stands at
  publication — the cluster did not move during or after the run,
- `deploy_pins` is exactly the release version — the load fell on a cluster
  carrying this release,
- `measured.answered > 0`.

It finds that evidence by reading the recent `load-validation` artifacts and
keeping the newest whose `target` is the commit being released, that came from
a run of `load-test.yaml` — or of a workflow that called it — in this
repository rather than in a fork.

Searching the artifacts rather than the runs is what makes a `workflow_call`
run count at all: its run belongs to its caller, so no filter on workflow name
can reach it.

It does **not** rescue every `repository_dispatch` run. Such a run records the
tip of `main` at the moment it was dispatched, and the gate asks only that the
recorded commit be the one being released. What that means depends on which
release you are cutting:

- **First publication of a version.** The target is the tip of `main` at
  publication. If `main` has advanced past the commit the dispatch tested, the
  evidence no longer names the target and another run is needed.
- **Re-publishing an existing tag.** The target is the tag's own commit, so
  evidence recorded at that commit still counts however far `main` has moved
  since.

Closing the first case needs the dispatch payload to carry the release SHA and
the run to record it, which is a change on the monorepo side; until then the
automatic path is reliable for publishing the commit it actually tested.

## What a passing run does not prove

`deploy_pins` is what the deploy branch **declares**, read from the app specs
at the revision the run observed. It is not what the cluster observably ran. A
silent Argo sync that skips a resource would leave the two apart, and nothing
here would report it. This is the same strength of evidence the smoke gate
already relies on, and it is accepted on the same terms.

Two things narrow the gap: the branch is asserted not to have moved around the
run, and a run that passes at the driven rate is itself evidence the cluster
was serving working traffic. Closing it properly needs a VPC-attached runner
that can reach the private Kubernetes API — `sbx.deploy.yaml` already
anticipates one — and that is its own piece of work, not a change to this gate.

Note also that an `-aws.N` revision touches no app spec, so it carries the same
`deploy_pins` as the release it revises. That is correct, not a loophole: the
application layer under load genuinely did not change.

## Publishing without a passing load test

A release may be published on a recorded CISO exception. Pass the
`ciso_exception` input to `release.yaml` with a link to the comment recording
the approval. The gate checks the link's **shape**, not its content — it cannot
read the tracker — and refuses anything that is not an `https` URL with a path.
The `CISO_EXCEPTION_HOST` repository variable names the one host the link may
point at, and the gate refuses to publish on an exception while it is unset:
without it the shape check alone would accept a link to anywhere.

The link is echoed into the release notes, so a published release always says
on its face whether it was load-tested or excepted. The run also logs a warning
rather than passing quietly.

Hardening worth considering, not configured here: put the release workflow
behind a protected environment naming the CISO as a required reviewer. That
turns the exception from a self-asserted input into an approval. It is a
repository-settings change and belongs to whoever owns this repository.

## Scenarios not yet covered

Ingestion, retrieval, and agent/tool step timings are the aspired set. The last
of those needs per-step spans the sandbox cluster does not currently receive,
so it is blocked on tracing reaching `deploy/sbx` rather than on this suite.
The quarterly load test can reuse whatever lands here.
