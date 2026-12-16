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
  opt, required, PUBLIC_SDK, sdkHeaders, arrivalScenario,
  SUMMARY_TREND_STATS, buildEvidence,
} from './common.js';

const RATE_PER_MINUTE = Number(opt('LOAD_RATE_PER_MINUTE', '30'));
const DURATION = opt('LOAD_DURATION', '10m');

// Time to the FIRST token, not to the whole completion.
const TARGET_P95_MS = Number(opt('LOAD_TARGET_P95_MS', '3000'));
const TARGET_P99_MS = Number(opt('LOAD_TARGET_P99_MS', '8000'));
// Throttles count against this, so the gateway refusing load is a failure
// here even though it is working as configured.
const TARGET_ERROR_RATE = Number(opt('LOAD_TARGET_ERROR_RATE', '0.02'));

const REQUEST_TIMEOUT_MS = Number(opt('LOAD_REQUEST_TIMEOUT_MS', '60000'));
// The gateway speaks the OpenAI shape. The default is where it sits behind the
// public API; set this when the quarterly run drives it somewhere else.
const MODEL_URL_OVERRIDE = opt('LOAD_MODEL_URL', '');
const MODEL_URL = MODEL_URL_OVERRIDE || `${PUBLIC_SDK}/chat/completions`;
// The public API authenticates per caller, so the default path needs the
// PUBLIC_API_* headers beside the bearer. An override is driven somewhere that
// does not, and carries the bearer alone.
const VIA_PUBLIC_API = MODEL_URL_OVERRIDE === '';
const MODEL = opt('LOAD_MODEL', '');
const MAX_TOKENS = Number(opt('LOAD_MAX_TOKENS', '64'));
const PROMPT = opt('LOAD_MODEL_PROMPT', 'Reply with one short sentence about vector databases.');
const STREAM = opt('LOAD_MODEL_STREAM', 'true') !== 'false';

// k6 cannot consume an SSE body chunk by chunk, so first-token time is taken
// from time-to-first-byte on a streamed request: with stream enabled the
// gateway sends the first chunk as soon as the first token exists, so the two
// coincide to within one chunk. Reported as what it is, not relabelled.
const ttftMs = new Trend('model_ttft_ms', true);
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
    model_ttft_ms: [`p(95)<${TARGET_P95_MS}`, `p(99)<${TARGET_P99_MS}`],
    model_failures: [`rate<${TARGET_ERROR_RATE}`],
    dropped_iterations: ['count==0'],
  },
  summaryTrendStats: SUMMARY_TREND_STATS,
};

export function setup() {
  if (MODEL === '') {
    throw new Error('LOAD_MODEL must name the model to drive, as the gateway exposes it.');
  }
  const key = required('LOAD_MODEL_API_KEY');
  return {
    headers: VIA_PUBLIC_API
      ? sdkHeaders(key)
      : { 'Content-Type': 'application/json', Authorization: `Bearer ${key}` },
  };
}

export default function (data) {
  attempts.add(1);
  const started = Date.now();
  const res = http.post(MODEL_URL, JSON.stringify({
    model: MODEL,
    max_tokens: MAX_TOKENS,
    // Streamed so the first byte is the first token; unstreamed, the response
    // arrives only once generation has finished and the number would be the
    // whole completion wearing the name of the first token.
    stream: STREAM,
    messages: [{ role: 'user', content: PROMPT }],
  }), {
    headers: data.headers,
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
  if (STREAM) {
    // Read the deltas rather than count "content" fields: a role event carries
    // an empty one, which a count reads as a completion that never came.
    for (const line of String(res.body || '').split('\n')) {
      const trimmed = line.trim();
      if (trimmed.slice(0, 5) !== 'data:') continue;
      const payload = trimmed.slice(5).trim();
      if (payload === '' || payload === '[DONE]') continue;
      let event;
      try {
        event = JSON.parse(payload);
      } catch (e) {
        continue;
      }
      for (const choice of event.choices || []) {
        const piece = (choice.delta && choice.delta.content) || '';
        if (piece !== '') text += piece;
      }
      if (event.usage && typeof event.usage.completion_tokens === 'number') {
        completionTokens = event.usage.completion_tokens;
      }
    }
    // No fallback to the delta count: that counts how the gateway chunked
    // the stream, not tokens, so model_completion_tokens stays unreported.
  } else {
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
  }

  // An empty completion is a 200 that answered nothing, and must not pass.
  if (String(text).trim() === '') {
    failures.add(1);
    return;
  }

  callMs.add(elapsed);
  // waiting is time to first byte: the gateway's first chunk.
  ttftMs.add(res.timings.waiting);
  if (completionTokens !== null) tokensOut.add(completionTokens);
  answered.add(1);
  failures.add(0);
}

const r2 = (m, name, stat) => {
  const v = (m[name] && m[name].values) || {};
  return v[stat] === undefined ? null : Math.round(v[stat]);
};

export function handleSummary(summaryData) {
  const m = summaryData.metrics || {};
  const t = (m.model_completion_tokens && m.model_completion_tokens.values) || {};
  const evidence = buildEvidence({
    scenario: 'model',
    metrics: m,
    trendName: 'model_ttft_ms',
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
      // The whole call, reported beside the first token it is not gated on.
      call_ms: { p50: r2(m, 'model_call_ms', 'med'), p95: r2(m, 'model_call_ms', 'p(95)') },
      streamed: STREAM,
      // The limit the gateway applied, reported rather than hidden in errors.
      throttled_429: (m.model_throttled && m.model_throttled.values.count) || 0,
      completion_tokens_median: t.med === undefined ? null : Math.round(t.med),
    },
  });
  return {
    'load-summary.json': JSON.stringify(evidence, null, 2),
    stdout: `\nmodel load: ${evidence.verdict}  ttft p50=${evidence.measured.p50_ms}ms ttft p95=${evidence.measured.p95_ms}ms ttft p99=${evidence.measured.p99_ms}ms errors=${evidence.measured.error_rate} answered=${evidence.measured.succeeded} throttled=${evidence.measured.throttled_429}\n`,
  };
}
