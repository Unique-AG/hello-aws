// Model calls under load, through the gateway.
//
// This measures the hop the platform owns — gateway, routing, fallbacks —
// which is why it drives the gateway directly rather than through chat. The
// provider's own latency is part of the number and cannot be separated from
// it here; what the suite can show is whether the gateway added failures,
// queueing or dropped arrivals on top of it.

import http from 'k6/http';
import { Trend, Rate, Counter } from 'k6/metrics';
import {
  opt, required, PUBLIC_SDK, arrivalScenario,
  SUMMARY_TREND_STATS, buildEvidence,
} from './common.js';

const RATE_PER_MINUTE = Number(opt('LOAD_RATE_PER_MINUTE', '30'));
const DURATION = opt('LOAD_DURATION', '10m');

const TARGET_P95_MS = Number(opt('LOAD_TARGET_P95_MS', '15000'));
const TARGET_P99_MS = Number(opt('LOAD_TARGET_P99_MS', '30000'));
const TARGET_ERROR_RATE = Number(opt('LOAD_TARGET_ERROR_RATE', '0.01'));

const REQUEST_TIMEOUT_MS = Number(opt('LOAD_REQUEST_TIMEOUT_MS', '60000'));
// The gateway speaks the OpenAI shape. The default is where it sits behind the
// public API; set this when the quarterly run drives it somewhere else.
const MODEL_URL = opt('LOAD_MODEL_URL', `${PUBLIC_SDK}/chat/completions`);
const MODEL = opt('LOAD_MODEL', '');
const MAX_TOKENS = Number(opt('LOAD_MAX_TOKENS', '64'));
const PROMPT = opt('LOAD_MODEL_PROMPT', 'Reply with one short sentence about vector databases.');

const callMs = new Trend('model_call_ms', true);
const failures = new Rate('model_failures');
const answered = new Counter('model_answered');
const attempts = new Counter('model_attempts');
const completions = new Counter('model_completions');
const throttled = new Counter('model_throttled');
const tokensOut = new Trend('model_completion_tokens');

export const options = {
  scenarios: arrivalScenario('model', RATE_PER_MINUTE, DURATION, REQUEST_TIMEOUT_MS),
  thresholds: {
    model_call_ms: [`p(95)<${TARGET_P95_MS}`, `p(99)<${TARGET_P99_MS}`],
    model_failures: [`rate<${TARGET_ERROR_RATE}`],
    dropped_iterations: ['count==0'],
  },
  summaryTrendStats: SUMMARY_TREND_STATS,
};

export function setup() {
  if (MODEL === '') {
    throw new Error('LOAD_MODEL must name the model to drive, as the gateway exposes it.');
  }
  return { key: required('LOAD_MODEL_API_KEY') };
}

export default function (data) {
  attempts.add(1);
  const started = Date.now();
  const res = http.post(MODEL_URL, JSON.stringify({
    model: MODEL,
    max_tokens: MAX_TOKENS,
    messages: [{ role: 'user', content: PROMPT }],
  }), {
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${data.key}`,
    },
    tags: { name: 'model-call' },
    timeout: `${REQUEST_TIMEOUT_MS}ms`,
  });
  const elapsed = Date.now() - started;
  completions.add(1);

  // 429 is the gateway's limit answering, not a fault. Counted separately
  // because "the gateway held the line" and "the gateway broke" are different
  // findings, and the report is asked which limits a scenario hit.
  if (res.status === 429) {
    throttled.add(1);
    failures.add(1);
    return;
  }
  if (res.status !== 200) {
    failures.add(1);
    return;
  }

  let text = '';
  let completionTokens = null;
  try {
    const json = res.json();
    const choice = (json.choices && json.choices[0]) || {};
    text = (choice.message && choice.message.content) || '';
    if (json.usage && typeof json.usage.completion_tokens === 'number') {
      completionTokens = json.usage.completion_tokens;
    }
  } catch (e) {
    failures.add(1);
    return;
  }

  // An empty completion is a 200 that answered nothing, and must not pass.
  if (String(text).trim() === '') {
    failures.add(1);
    return;
  }

  callMs.add(elapsed);
  if (completionTokens !== null) tokensOut.add(completionTokens);
  answered.add(1);
  failures.add(0);
}

export function handleSummary(summaryData) {
  const m = summaryData.metrics || {};
  const t = (m.model_completion_tokens && m.model_completion_tokens.values) || {};
  const evidence = buildEvidence({
    scenario: 'model',
    metrics: m,
    trendName: 'model_call_ms',
    failuresName: 'model_failures',
    completedName: 'model_answered',
    attemptsName: 'model_attempts',
    completionsName: 'model_completions',
    targets: { p95_ms: TARGET_P95_MS, p99_ms: TARGET_P99_MS, error_rate: TARGET_ERROR_RATE },
    load: {
      rate_per_minute: RATE_PER_MINUTE, duration: DURATION,
      model: MODEL, max_tokens: MAX_TOKENS,
    },
    extra: {
      // The limit the gateway applied, reported rather than hidden in errors.
      throttled_429: (m.model_throttled && m.model_throttled.values.count) || 0,
      completion_tokens_median: t.med === undefined ? null : Math.round(t.med),
    },
  });
  return {
    'load-summary.json': JSON.stringify(evidence, null, 2),
    stdout: `\nmodel load: ${evidence.verdict}  p50=${evidence.measured.p50_ms}ms p95=${evidence.measured.p95_ms}ms p99=${evidence.measured.p99_ms}ms errors=${evidence.measured.error_rate} answered=${evidence.measured.succeeded} throttled=${evidence.measured.throttled_429}\n`,
  };
}
