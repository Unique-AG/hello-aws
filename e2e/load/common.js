// Shared harness for the load suites.
//
// chat.js deliberately does not import this. It backs the release gate, and a
// refactor that touched it would put that gate at risk for no gain here.

import http from 'k6/http';
import encoding from 'k6/encoding';

export function opt(name, fallback) {
  const v = __ENV[name];
  return v === undefined || v === '' ? fallback : v;
}

export function required(name) {
  const v = __ENV[name];
  if (v === undefined || v === '') {
    throw new Error(`${name} must be set.`);
  }
  return v;
}

export const BASE_DOMAIN = opt('BASE_DOMAIN', '');
export const API_DOMAIN = opt('API_DOMAIN', `api.${BASE_DOMAIN}`);
export const IDENTITY_DOMAIN = opt('IDENTITY_DOMAIN', `id.${BASE_DOMAIN}`);
export const ZITADEL = opt('ZITADEL_DOMAIN', `https://${IDENTITY_DOMAIN}`);
export const PUBLIC_SDK = opt('PUBLIC_SDK_URL', `https://${API_DOMAIN}/public/chat`);
export const CHAT_API = opt('CHAT_BACKEND_API_URL', `https://${API_DOMAIN}/chat/graphql`);

// Same exchange chat.js performs; the suites differ in what they drive, not in
// who they are.
export function serviceToken() {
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
  if (res.status !== 200) throw new Error(`Token exchange failed: HTTP ${res.status}`);
  const token = res.json('access_token');
  if (!token) throw new Error('Token response carried no access_token.');
  return token;
}

// The public SDK authenticates per caller rather than by bearer alone. A
// caller with its own key passes it, so PUBLIC_API_KEY is not also required.
export function sdkHeaders(bearer) {
  return {
    Accept: '*/*',
    'Content-Type': 'application/json',
    'x-api-version': opt('PUBLIC_API_VERSION', '2023-12-06'),
    'x-company-id': required('PUBLIC_API_COMPANY_ID'),
    'x-user-id': required('PUBLIC_API_USER_ID'),
    'x-app-id': required('PUBLIC_API_APP_ID'),
    Authorization: `Bearer ${bearer || required('PUBLIC_API_KEY')}`,
  };
}

export function gql(token, query, variables, tag, budgetMs) {
  return http.post(
    CHAT_API,
    JSON.stringify({ query, variables }),
    {
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
      tags: { name: tag },
      timeout: `${budgetMs}ms`,
    },
  );
}

export function gqlData(token, query, variables, tag, budgetMs) {
  const res = gql(token, query, variables, tag, budgetMs);
  if (res.status !== 200) return { ok: false, reason: `HTTP ${res.status}` };
  let body;
  try {
    body = res.json();
  } catch (e) {
    return { ok: false, reason: 'unparseable response' };
  }
  if (body.errors && body.errors.length) {
    return { ok: false, reason: String(body.errors[0].message).slice(0, 120) };
  }
  return { ok: true, data: body.data };
}

// rate x slowest iteration, or k6 drops arrivals it has no VU for and the run
// under-drives while reporting good percentiles.
export function vusFor(ratePerMinute, slowestMs) {
  return Math.max(2, Math.ceil((ratePerMinute / 60) * (slowestMs / 1000) * 1.2));
}

export function arrivalScenario(name, ratePerMinute, duration, slowestMs) {
  const preAllocatedVUs = vusFor(ratePerMinute, slowestMs);
  return {
    [name]: {
      executor: 'constant-arrival-rate',
      rate: ratePerMinute,
      timeUnit: '1m',
      duration,
      preAllocatedVUs,
      maxVUs: preAllocatedVUs * 2,
      gracefulStop: `${Math.ceil(slowestMs / 1000) + 30}s`,
    },
  };
}

// p(99) is not in k6's default set, and every pass rule here needs it.
export const SUMMARY_TREND_STATS = ['min', 'med', 'avg', 'p(90)', 'p(95)', 'p(99)', 'max'];

export const num = (v) => (typeof v === 'number' && isFinite(v) ? Math.round(v) : null);
export const finite = (v) => typeof v === 'number' && isFinite(v);

// One verdict shape for every suite, so the quarterly report reads the same
// fields whichever scenario produced them.
export function buildEvidence(opts) {
  const {
    scenario, metrics, trendName, failuresName, completedName,
    attemptsName, completionsName, targets, load, extra,
  } = opts;
  const m = metrics || {};
  const trend = (m[trendName] && m[trendName].values) || {};
  const errorRate = (m[failuresName] && m[failuresName].values.rate) || 0;
  const dropped = (m.dropped_iterations && m.dropped_iterations.values.count) || 0;
  const attempted = (m[attemptsName] && m[attemptsName].values.count) || 0;
  const completed = (m[completionsName] && m[completionsName].values.count) || 0;
  // Started and never finished: the run stopped while it was in flight. Neither
  // succeeded nor failed, so nothing else would notice it.
  const interrupted = Math.max(0, attempted - completed);
  const succeeded = (m[completedName] && m[completedName].values.count) || 0;

  // Compared raw and reported rounded: rounding first would turn a 29999.6 that
  // k6's own threshold passed into a 30000 that this verdict failed.
  const rawP95 = trend['p(95)'];
  const rawP99 = trend['p(99)'];

  const pass =
    succeeded > 0 &&
    finite(rawP95) &&
    finite(rawP99) &&
    rawP95 < targets.p95_ms &&
    rawP99 < targets.p99_ms &&
    errorRate < targets.error_rate &&
    dropped === 0 &&
    interrupted === 0;

  return {
    scenario,
    targets_source: opt('LOAD_TARGETS_SOURCE', ''),
    targets,
    load,
    measured: Object.assign(
      {
        succeeded,
        p50_ms: num(trend.med),
        p95_ms: num(rawP95),
        p99_ms: num(rawP99),
        max_ms: num(trend.max),
        error_rate: Number(errorRate.toFixed(4)),
        dropped_iterations: dropped,
        interrupted_iterations: interrupted,
        throughput_per_minute:
          m[completedName] && m[completedName].values.rate
            ? Number((m[completedName].values.rate * 60).toFixed(2))
            : 0,
      },
      extra || {},
    ),
    verdict: pass ? 'PASS' : 'FAIL',
  };
}
