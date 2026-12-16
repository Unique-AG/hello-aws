// Retrieval under load: search requests at the retrieval service.
//
// A search that returns nothing in 40ms is faster than one that returns the
// right chunk in 400ms, and worse. The verdict therefore counts a search as
// succeeded only when it answered with hits.

import http from 'k6/http';
import { Trend, Rate, Counter } from 'k6/metrics';
import {
  opt, PUBLIC_SDK, sdkHeaders, arrivalScenario,
  SUMMARY_TREND_STATS, buildEvidence,
} from './common.js';

const RATE_PER_MINUTE = Number(opt('LOAD_RATE_PER_MINUTE', '60'));
const DURATION = opt('LOAD_DURATION', '10m');

const TARGET_P95_MS = Number(opt('LOAD_TARGET_P95_MS', '1000'));
const TARGET_P99_MS = Number(opt('LOAD_TARGET_P99_MS', '2500'));
// Tighter than the other scenarios: retrieval is a step inside them.
const TARGET_ERROR_RATE = Number(opt('LOAD_TARGET_ERROR_RATE', '0.005'));

const REQUEST_TIMEOUT_MS = Number(opt('LOAD_REQUEST_TIMEOUT_MS', '30000'));
// COMBINED exercises both the vector store and full-text, which is what the
// product actually serves; a single-mode run would miss a half that is down.
const SEARCH_TYPE = opt('LOAD_SEARCH_TYPE', 'COMBINED');
const LIMIT = Number(opt('LOAD_SEARCH_LIMIT', '20'));
const SCOPE_IDS = opt('LOAD_SEARCH_SCOPE_IDS', '');

// Varied terms, so the run measures retrieval rather than one cached answer.
const TERMS = opt(
  'LOAD_SEARCH_TERMS',
  'vector database,retrieval augmented generation,embedding model,chunk overlap,semantic search,index refresh,similarity threshold,document ingestion',
).split(',').map((s) => s.trim()).filter(Boolean);

const searchMs = new Trend('retrieval_ms', true);
const failures = new Rate('retrieval_failures');
const answered = new Counter('retrieval_answered');
const empty = new Counter('retrieval_empty');
const hits = new Trend('retrieval_hits');
const attempts = new Counter('retrieval_attempts');
const completions = new Counter('retrieval_completions');

export const options = {
  scenarios: arrivalScenario('retrieval', RATE_PER_MINUTE, DURATION, REQUEST_TIMEOUT_MS),
  thresholds: {
    retrieval_ms: [`p(95)<${TARGET_P95_MS}`, `p(99)<${TARGET_P99_MS}`],
    retrieval_failures: [`rate<${TARGET_ERROR_RATE}`],
    dropped_iterations: ['count==0'],
  },
  summaryTrendStats: SUMMARY_TREND_STATS,
};

// Resolved once: sdkHeaders throws on a missing variable, and thrown from the
// iteration that burns the whole window instead of failing the run at the start.
export function setup() {
  return { headers: sdkHeaders() };
}

export default function (data) {
  attempts.add(1);
  const term = TERMS[Math.floor(Math.random() * TERMS.length)];
  const body = {
    searchString: term,
    searchType: SEARCH_TYPE,
    limit: LIMIT,
  };
  if (SCOPE_IDS !== '') body.scopeIds = SCOPE_IDS.split(',').map((s) => s.trim());

  const started = Date.now();
  const res = http.post(`${PUBLIC_SDK}/search/search`, JSON.stringify(body), {
    headers: data.headers,
    tags: { name: 'search' },
    timeout: `${REQUEST_TIMEOUT_MS}ms`,
  });
  const elapsed = Date.now() - started;
  completions.add(1);

  if (res.status !== 200) {
    failures.add(1);
    return;
  }

  let count = 0;
  try {
    const json = res.json();
    const list = Array.isArray(json) ? json : (json.data || json.results || []);
    count = Array.isArray(list) ? list.length : 0;
  } catch (e) {
    failures.add(1);
    return;
  }

  hits.add(count);
  searchMs.add(elapsed);
  if (count > 0) {
    answered.add(1);
    failures.add(0);
  } else {
    // A 200 with nothing in it is not an error at the transport, but it is not
    // retrieval either. Counted apart so the report can tell them apart.
    empty.add(1);
    failures.add(1);
  }
}

export function handleSummary(summaryData) {
  const m = summaryData.metrics || {};
  const h = (m.retrieval_hits && m.retrieval_hits.values) || {};
  const evidence = buildEvidence({
    scenario: 'retrieval',
    metrics: m,
    trendName: 'retrieval_ms',
    failuresName: 'retrieval_failures',
    completedName: 'retrieval_answered',
    attemptsName: 'retrieval_attempts',
    completionsName: 'retrieval_completions',
    targets: { p95_ms: TARGET_P95_MS, p99_ms: TARGET_P99_MS, error_rate: TARGET_ERROR_RATE },
    load: {
      rate_per_minute: RATE_PER_MINUTE, duration: DURATION,
      search_type: SEARCH_TYPE, limit: LIMIT, distinct_terms: TERMS.length,
    },
    extra: {
      empty_results: (m.retrieval_empty && m.retrieval_empty.values.count) || 0,
      hits_median: h.med === undefined ? null : Math.round(h.med),
    },
  });
  return {
    'load-summary.json': JSON.stringify(evidence, null, 2),
    stdout: `\nretrieval load: ${evidence.verdict}  p50=${evidence.measured.p50_ms}ms p95=${evidence.measured.p95_ms}ms p99=${evidence.measured.p99_ms}ms errors=${evidence.measured.error_rate} answered=${evidence.measured.succeeded} empty=${evidence.measured.empty_results}\n`,
  };
}
