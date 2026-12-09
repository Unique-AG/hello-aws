// Chat load scenario for AWS-RES-20: time from a question to its finished
// answer, measured at the gateway, under a driven arrival rate.
//
// Run:  k6 run e2e/load/chat.js
// The pass rule and the default load are documented in docs/load-testing.md.
import http from 'k6/http';
import { sleep } from 'k6';
import exec from 'k6/execution';
import encoding from 'k6/encoding';
import { Trend, Rate, Counter } from 'k6/metrics';

// ── Configuration ────────────────────────────────────────────────────
// Resolved the same way e2e/config.ts resolves it, so the load test and the
// smoke suite address one deployment from one credentials secret.
const blank = (v) => !v || String(v).trim() === '';
const opt = (name, fallback) => (blank(__ENV[name]) ? fallback : __ENV[name]);

function required(name) {
  if (blank(__ENV[name])) {
    throw new Error(`Missing required env var ${name}. See docs/load-testing.md.`);
  }
  return __ENV[name];
}

const BASE_DOMAIN = opt('BASE_DOMAIN', '');
const API_DOMAIN = opt('API_DOMAIN', `api.${BASE_DOMAIN}`);
const IDENTITY_DOMAIN = opt('IDENTITY_DOMAIN', `id.${BASE_DOMAIN}`);

const CHAT_API = opt('CHAT_BACKEND_API_URL', `https://${API_DOMAIN}/chat/graphql`);
const ZITADEL = opt('ZITADEL_DOMAIN', `https://${IDENTITY_DOMAIN}`);

// Empty assistant id means the tenant's default chat space, which is what the
// browser watchdog exercises; messageCreate takes a nullable assistantId.
const ASSISTANT_ID = opt('LOAD_ASSISTANT_ID', '');

// The driven arrival rate. Its source is the latest quarterly load ticket
// (1.5x the quarter's peak); the default stands in until the first one exists.
const RATE_PER_MINUTE = Number(opt('LOAD_RATE_PER_MINUTE', '6'));
const DURATION = opt('LOAD_DURATION', '10m');

// The pass rule. Defaults are the documented chat targets; a deployment that
// publishes its own overrides them and names where they came from.
const TARGET_P95_MS = Number(opt('LOAD_TARGET_P95_MS', '30000'));
const TARGET_P99_MS = Number(opt('LOAD_TARGET_P99_MS', '60000'));
const TARGET_ERROR_RATE = Number(opt('LOAD_TARGET_ERROR_RATE', '0.01'));
const TARGETS_SOURCE = opt('LOAD_TARGETS_SOURCE', '');

// A turn past this counts as a failure rather than holding a VU indefinitely.
const TURN_TIMEOUT_MS = Number(opt('LOAD_TURN_TIMEOUT_MS', '120000'));
const POLL_INTERVAL_MS = Number(opt('LOAD_POLL_INTERVAL_MS', '1000'));

const PROMPT = opt('LOAD_PROMPT', 'In one short sentence, what is a vector database?');

// ── Metrics ──────────────────────────────────────────────────────────
const answerMs = new Trend('chat_answer_ms', true);
const failures = new Rate('chat_failures');
const answered = new Counter('chat_answered');
// Entry and end-of-measurement. k6 has no interrupted-iteration metric, so the
// difference between these two is how a question lost at the stop is seen.
const attempts = new Counter('chat_attempts');
const completions = new Counter('chat_completions');

// preAllocatedVUs must cover rate x slowest iteration, or k6 drops arrivals it
// has no VU for and the run under-drives while reporting good percentiles.
const preAllocatedVUs = Math.max(
  2,
  Math.ceil((RATE_PER_MINUTE / 60) * (TURN_TIMEOUT_MS / 1000) * 1.2),
);

export const options = {
  scenarios: {
    chat: {
      executor: 'constant-arrival-rate',
      rate: RATE_PER_MINUTE,
      timeUnit: '1m',
      duration: DURATION,
      preAllocatedVUs,
      maxVUs: preAllocatedVUs * 2,
      gracefulStop: `${Math.ceil(TURN_TIMEOUT_MS / 1000) + 30}s`,
    },
  },
  // dropped_iterations is the "it sustained the driven rate" half of the rule:
  // without it a deployment that cannot keep up reports flattering percentiles.
  // Its counterpart, a question lost at the stop, cannot be a threshold here:
  // it is the gap between two metrics, so the verdict below carries it.
  thresholds: {
    chat_answer_ms: [`p(95)<${TARGET_P95_MS}`, `p(99)<${TARGET_P99_MS}`],
    chat_failures: [`rate<${TARGET_ERROR_RATE}`],
    dropped_iterations: ['count==0'],
  },
  // p(99) is not in k6's default set, and the pass rule needs it.
  summaryTrendStats: ['min', 'med', 'avg', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

// ── GraphQL ──────────────────────────────────────────────────────────
const MESSAGE_CREATE = `mutation MessageCreate($chatId: String, $assistantId: String, $input: MessageCreateInput!) {
  messageCreate(chatId: $chatId, assistantId: $assistantId, input: $input) { chatId }
}`;

const PAGINATED_MESSAGE = `query PaginatedMessage($chatId: String!, $take: Int, $orderBy: [MessageOrderByWithRelationInput!]) {
  paginatedMessage(chatId: $chatId, take: $take, orderBy: $orderBy) {
    nodes { id text role completedAt segmentKind }
  }
}`;

const CHAT_DELETE = `mutation ChatDeleteByChatIds($chatIds: [String!]!) {
  chatDeleteByChatIds(chatIds: $chatIds) { id }
}`;

// budgetMs caps the request at what is left of the turn, so a slow response
// cannot carry an iteration past the deadline the VU was sized for.
function gql(token, query, variables, tag, budgetMs) {
  const ms = Math.min(60000, Math.max(1000, Math.round(budgetMs ?? 60000)));
  return http.post(CHAT_API, JSON.stringify({ query, variables }), {
    headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
    tags: { name: tag },
    timeout: `${ms}ms`,
  });
}

// Returns the parsed data, or null on any transport or GraphQL-level error.
// Never returns the raw body: it would carry model output into the summary.
function gqlData(token, query, variables, tag, budgetMs) {
  const res = gql(token, query, variables, tag, budgetMs);
  if (res.status !== 200) return null;
  let json;
  try {
    json = res.json();
  } catch (e) {
    return null;
  }
  if (json.errors && json.errors.length) return null;
  return json.data || null;
}

// ── Setup: one service-user token for the whole run ──────────────────
export function setup() {
  const projectId = required('ZITADEL_UNIQUE_APP_PROJECT_ID');
  const scope = [
    'openid',
    'profile',
    'email',
    'urn:zitadel:iam:user:resourceowner',
    'urn:zitadel:iam:org:projects:roles',
    `urn:zitadel:iam:org:project:id:${projectId}:aud`,
  ].join(' ');

  const basic = encoding.b64encode(
    `${required('SERVICE_USER_CLIENT_ID')}:${required('SERVICE_USER_CLIENT_SECRET')}`,
  );

  const res = http.post(
    `${ZITADEL}/oauth/v2/token`,
    { grant_type: 'client_credentials', scope },
    { headers: { Authorization: `Basic ${basic}` }, tags: { name: 'token' } },
  );
  if (res.status !== 200) {
    throw new Error(`Token exchange failed: HTTP ${res.status}`);
  }
  const token = res.json('access_token');
  if (!token) throw new Error('Token response carried no access_token.');
  return { token };
}

// ── The measured turn ────────────────────────────────────────────────
export default function (data) {
  attempts.add(1);
  const token = data.token;
  // A distinct suffix per question: an identical prompt would be served from
  // the model's prompt cache and report a latency no real user ever sees.
  const text = `${PROMPT} (ref ${exec.scenario.iterationInTest})`;
  const variables = {
    assistantId: ASSISTANT_ID === '' ? null : ASSISTANT_ID,
    input: { text, role: 'USER' },
  };

  const started = Date.now();
  const created = gqlData(token, MESSAGE_CREATE, variables, 'messageCreate');
  const chatId = created && created.messageCreate && created.messageCreate.chatId;
  if (!chatId) {
    failures.add(1);
    completions.add(1);
    return;
  }

  // Poll for the answer. The client clock bounds the measurement, so the poll
  // interval can only over-report latency, never flatter it.
  const deadline = started + TURN_TIMEOUT_MS;
  let answer = null;
  for (;;) {
    let left = deadline - Date.now();
    if (left <= 0) break;
    sleep(Math.min(POLL_INTERVAL_MS, left) / 1000);
    left = deadline - Date.now();
    if (left <= 0) break;
    const page = gqlData(
      token,
      PAGINATED_MESSAGE,
      { chatId, take: 20, orderBy: [{ createdAt: 'desc' }] },
      'paginatedMessage',
      left,
    );
    const nodes = (page && page.paginatedMessage && page.paginatedMessage.nodes) || [];
    // A Conduct space completes PROCESS and PREFACE segments before its
    // answer; timing one of those would report a turn that has not happened.
    const done = nodes.filter(
      (m) =>
        m.role === 'ASSISTANT' &&
        m.completedAt &&
        (!m.segmentKind || m.segmentKind === 'ANSWER'),
    );
    if (done.length > 0) {
      // Answered, but only after the turn's budget ran out: a failed turn,
      // not a slow success. Leaving answer null records it as one.
      if (Date.now() <= deadline) answer = done[0];
      break;
    }
  }

  if (answer === null) {
    failures.add(1);
  } else {
    // An answer that is empty or an error notice is a failed question, not a
    // fast one. Only these two booleans are kept; the text itself is dropped.
    const answerText = String(answer.text || '');
    const bad = answerText.trim() === '' || /unexpected error/i.test(answerText);
    failures.add(bad);
    if (!bad) {
      answerMs.add(Date.now() - started);
      answered.add(1);
    }
  }

  // Counted before the housekeeping below, so a question that was answered and
  // measured is not read as lost if the run stops during its cleanup.
  completions.add(1);

  // Housekeeping outside the measured window; a failed cleanup is not a failed
  // question, so its result is ignored and its budget kept short.
  gql(token, CHAT_DELETE, { chatIds: [chatId] }, 'chatDelete', 10000);
}

// ── Evidence ─────────────────────────────────────────────────────────
export function handleSummary(summaryData) {
  const m = summaryData.metrics || {};
  const trend = (m.chat_answer_ms && m.chat_answer_ms.values) || {};
  const num = (v) => (typeof v === 'number' && isFinite(v) ? Math.round(v) : null);

  const errorRate = (m.chat_failures && m.chat_failures.values.rate) || 0;
  const dropped = (m.dropped_iterations && m.dropped_iterations.values.count) || 0;
  const attempted = (m.chat_attempts && m.chat_attempts.values.count) || 0;
  const completed = (m.chat_completions && m.chat_completions.values.count) || 0;
  // Started and never finished: the run stopped while the question was in
  // flight. Neither answered nor failed, so nothing else would notice it.
  const interrupted = Math.max(0, attempted - completed);
  const answeredCount = (m.chat_answered && m.chat_answered.values.count) || 0;

  // Compared raw and reported rounded. Rounding first would turn a 29999.6 that
  // k6's own threshold passed into a 30000 that this verdict failed.
  const rawP95 = trend['p(95)'];
  const rawP99 = trend['p(99)'];
  const finite = (v) => typeof v === 'number' && isFinite(v);
  const p95 = num(rawP95);
  const p99 = num(rawP99);

  // Mirrors the thresholds above. A run that answered nothing is a FAIL: empty
  // percentiles must not read as a pass, the way an empty suite must not.
  const pass =
    answeredCount > 0 &&
    finite(rawP95) &&
    finite(rawP99) &&
    rawP95 < TARGET_P95_MS &&
    rawP99 < TARGET_P99_MS &&
    errorRate < TARGET_ERROR_RATE &&
    dropped === 0 &&
    interrupted === 0;

  const evidence = {
    scenario: 'chat',
    targets_source: TARGETS_SOURCE,
    targets: {
      p95_ms: TARGET_P95_MS,
      p99_ms: TARGET_P99_MS,
      error_rate: TARGET_ERROR_RATE,
    },
    load: {
      rate_per_minute: RATE_PER_MINUTE,
      duration: DURATION,
      assistant: ASSISTANT_ID === '' ? 'default' : 'explicit',
    },
    measured: {
      answered: answeredCount,
      p50_ms: num(trend.med),
      p95_ms: p95,
      p99_ms: p99,
      max_ms: num(trend.max),
      error_rate: Number(errorRate.toFixed(4)),
      dropped_iterations: dropped,
      interrupted_iterations: interrupted,
      throughput_per_minute:
        m.chat_answered && m.chat_answered.values.rate
          ? Number((m.chat_answered.values.rate * 60).toFixed(2))
          : 0,
    },
    verdict: pass ? 'PASS' : 'FAIL',
  };

  return {
    'load-summary.json': JSON.stringify(evidence, null, 2),
    stdout: `\nchat load: ${evidence.verdict}  p50=${evidence.measured.p50_ms}ms p95=${p95}ms p99=${p99}ms errors=${evidence.measured.error_rate} dropped=${dropped} interrupted=${interrupted} answered=${answeredCount}\n`,
  };
}
