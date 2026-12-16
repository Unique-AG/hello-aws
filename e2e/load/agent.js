// Agent and tool use under load.
//
// An agent turn is not one request: the assistant emits segments as it works —
// PREFACE, then PROCESS for each step it takes, then ANSWER. Those segments
// are the steps, so the suite times each one as it completes rather than
// timing the turn and calling the inside of it unknowable.

import { sleep } from 'k6';
import exec from 'k6/execution';
import { Trend, Rate, Counter } from 'k6/metrics';
import {
  opt, gqlData, serviceToken, arrivalScenario,
  SUMMARY_TREND_STATS, buildEvidence,
} from './common.js';

const RATE_PER_MINUTE = Number(opt('LOAD_RATE_PER_MINUTE', '4'));
const DURATION = opt('LOAD_DURATION', '10m');

// Per step, not per turn: a turn of twelve quick steps and one long stall
// passes a turn threshold and fails the target that matters.
const TARGET_P95_MS = Number(opt('LOAD_TARGET_P95_MS', '20000'));
const TARGET_P99_MS = Number(opt('LOAD_TARGET_P99_MS', '45000'));
const TARGET_ERROR_RATE = Number(opt('LOAD_TARGET_ERROR_RATE', '0.02'));
// The turn as a whole is reported but not gated; no target governs it.
const REPORT_TURN_P95_MS = Number(opt('LOAD_REPORT_TURN_P95_MS', '180000'));

const TURN_TIMEOUT_MS = Number(opt('LOAD_TURN_TIMEOUT_MS', '180000'));
const POLL_INTERVAL_MS = Number(opt('LOAD_POLL_INTERVAL_MS', '1000'));
const STEP_BUDGET_MS = Number(opt('LOAD_STEP_BUDGET_MS', '30000'));
const ASSISTANT_ID = opt('LOAD_ASSISTANT_ID', '');
// A prompt the assistant cannot answer from the model alone, so the run
// exercises tools rather than measuring a plain completion twice.
const PROMPT = opt(
  'LOAD_AGENT_PROMPT',
  'Search the knowledge base and say in one sentence what it covers. Use your tools.',
);
// Below this the turn answered without working, which is not what is measured.
const MIN_STEPS = Number(opt('LOAD_MIN_STEPS', '1'));

const turnMs = new Trend('agent_turn_ms', true);
const firstSegmentMs = new Trend('agent_first_segment_ms', true);
const stepMs = new Trend('agent_step_ms', true);
const stepsPerTurn = new Trend('agent_steps');
const failures = new Rate('agent_failures');
const answered = new Counter('agent_answered');
const stepless = new Counter('agent_stepless');
const attempts = new Counter('agent_attempts');
const completions = new Counter('agent_completions');

export const options = {
  scenarios: arrivalScenario('agent', RATE_PER_MINUTE, DURATION, TURN_TIMEOUT_MS),
  thresholds: {
    agent_step_ms: [`p(95)<${TARGET_P95_MS}`, `p(99)<${TARGET_P99_MS}`],
    agent_failures: [`rate<${TARGET_ERROR_RATE}`],
    dropped_iterations: ['count==0'],
  },
  summaryTrendStats: SUMMARY_TREND_STATS,
};

const MESSAGE_CREATE = `mutation MessageCreate($chatId: String, $assistantId: String, $input: MessageCreateInput!) {
  messageCreate(chatId: $chatId, assistantId: $assistantId, input: $input) { id chatId }
}`;

const PAGINATED_MESSAGE = `query PaginatedMessage($chatId: String!, $take: Int, $orderBy: [MessageOrderByWithRelationInput!]) {
  paginatedMessage(chatId: $chatId, take: $take, orderBy: $orderBy) {
    nodes { id text role completedAt segmentKind }
  }
}`;

const CHAT_DELETE = `mutation ChatDeleteByChatIds($chatIds: [String!]!) {
  chatDeleteByChatIds(chatIds: $chatIds) { count }
}`;

export function setup() {
  return { token: serviceToken() };
}

export default function (data) {
  const token = data.token;
  attempts.add(1);
  const started = Date.now();
  const deadline = started + TURN_TIMEOUT_MS;

  const vars = { input: { text: PROMPT } };
  if (ASSISTANT_ID !== '') vars.assistantId = ASSISTANT_ID;
  const created = gqlData(token, MESSAGE_CREATE, vars, 'message-create', STEP_BUDGET_MS);
  if (!created.ok || !created.data || !created.data.messageCreate) {
    failures.add(1); completions.add(1); return;
  }
  const chatId = created.data.messageCreate.chatId;

  // Each assistant segment is seen once, the moment it is first observed as
  // complete. Re-counting one on the next poll would invent steps.
  const seen = {};
  let lastFinishedAt = NaN;
  let steps = 0;
  let firstAt = null;
  let answer = null;

  while (Date.now() < deadline) {
    sleep(POLL_INTERVAL_MS / 1000);
    const left = Math.max(1000, deadline - Date.now());
    const page = gqlData(token, PAGINATED_MESSAGE, {
      chatId, take: 50, orderBy: [{ createdAt: 'desc' }],
    }, 'paginated-message', left);
    if (!page.ok) continue;
    const nodes = (page.data && page.data.paginatedMessage && page.data.paginatedMessage.nodes) || [];

    // Oldest first by completion, not by creation: a step is measured between
    // completedAt values, so the order has to be the order they finished in.
    const done = nodes
      .filter((m) => m.role === 'ASSISTANT' && m.completedAt)
      .slice()
      .sort((a, b) => Date.parse(a.completedAt) - Date.parse(b.completedAt));

    for (const m of done) {
      if (seen[m.id]) continue;
      seen[m.id] = true;
      const finishedAt = Date.parse(m.completedAt);
      if (firstAt === null) {
        // Client clock, end to end; agent_first_segment_ms is the only metric
        // that crosses from the turn start to the server's timeline.
        firstAt = Date.now();
        firstSegmentMs.add(firstAt - started);
      } else if (isFinite(finishedAt) && isFinite(lastFinishedAt)) {
        // Both ends on the server clock, so several segments seen in one poll
        // no longer record about zero and flatter the p95.
        stepMs.add(Math.max(0, finishedAt - lastFinishedAt));
      }
      if (isFinite(finishedAt)) lastFinishedAt = finishedAt;
      if (!m.segmentKind || m.segmentKind === 'ANSWER') {
        answer = m;
      } else if (m.segmentKind === 'PROCESS') {
        // Only PROCESS is intermediate work. PREFACE and ELICITATION would let a
        // plain answer clear MIN_STEPS, which is the turn this suite must fail.
        steps += 1;
      }
    }
    if (answer !== null) break;
  }

  completions.add(1);

  // Answered after the budget ran out is a failed turn, not a slow success.
  if (answer === null || Date.now() > deadline) {
    failures.add(1);
  } else {
    const text = String(answer.text || '');
    stepsPerTurn.add(steps);
    if (text.trim() === '') {
      failures.add(1);
    } else if (steps < MIN_STEPS) {
      // Answered without working: a plain completion, not an agent run. It
      // must not pass as one, or the scenario silently stops testing tools.
      stepless.add(1);
      failures.add(1);
    } else {
      turnMs.add(Date.now() - started);
      answered.add(1);
      failures.add(0);
    }
  }

  // Best effort: a chat left behind costs the next run nothing but clutter.
  gqlData(token, CHAT_DELETE, { chatIds: [chatId] }, 'chat-delete', STEP_BUDGET_MS);
}

export function handleSummary(summaryData) {
  const m = summaryData.metrics || {};
  const v = (n) => (m[n] && m[n].values) || {};
  const r = (x) => (x === undefined ? null : Math.round(x));
  const step = v('agent_step_ms');
  const first = v('agent_first_segment_ms');
  const sc = v('agent_steps');
  const evidence = buildEvidence({
    scenario: 'agent',
    metrics: m,
    trendName: 'agent_step_ms',
    failuresName: 'agent_failures',
    completedName: 'agent_answered',
    attemptsName: 'agent_attempts',
    completionsName: 'agent_completions',
    targets: { p95_ms: TARGET_P95_MS, p99_ms: TARGET_P99_MS, error_rate: TARGET_ERROR_RATE },
    load: {
      rate_per_minute: RATE_PER_MINUTE, duration: DURATION,
      assistant: ASSISTANT_ID === '' ? 'default' : 'explicit',
      min_steps: MIN_STEPS,
    },
    // What the turn did, not just how long it took: a regression that doubles
    // the steps and keeps the total is a different fault from a slower model.
    extra: {
      // The turn is the headline number a reader expects, so it is reported
      // even though the target governs the steps inside it.
      turn_ms: { p50: r(v('agent_turn_ms').med), p95: r(v('agent_turn_ms')['p(95)']), max: r(v('agent_turn_ms').max) },
      turn_p95_reference_ms: REPORT_TURN_P95_MS,
      steps_median: r(sc.med),
      steps_max: r(sc.max),
      first_segment_ms: { p50: r(first.med), p95: r(first['p(95)']) },
      answered_without_steps: (m.agent_stepless && m.agent_stepless.values.count) || 0,
    },
  });
  return {
    'load-summary.json': JSON.stringify(evidence, null, 2),
    stdout: `\nagent load: ${evidence.verdict}  step p50=${evidence.measured.p50_ms}ms step p95=${evidence.measured.p95_ms}ms p99=${evidence.measured.p99_ms}ms errors=${evidence.measured.error_rate} answered=${evidence.measured.succeeded} steps_median=${evidence.measured.steps_median}\n`,
  };
}
