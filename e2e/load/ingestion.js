// Ingestion under load: upload to searchable, end to end.
//
// The measured span is the whole path a customer waits on — reserve, bytes,
// finalize, then indexing — because a deployment can accept uploads quickly
// and still take minutes to make them findable, and only the second is the
// promise the product makes.

import http from 'k6/http';
import { sleep } from 'k6';
import exec from 'k6/execution';
import { Trend, Rate, Counter } from 'k6/metrics';
import {
  opt, required, gqlData, serviceToken, arrivalScenario,
  SUMMARY_TREND_STATS, buildEvidence,
} from './common.js';

const RATE_PER_MINUTE = Number(opt('LOAD_RATE_PER_MINUTE', '3'));
const DURATION = opt('LOAD_DURATION', '10m');

const TARGET_P95_MS = Number(opt('LOAD_TARGET_P95_MS', '300000'));
const TARGET_P99_MS = Number(opt('LOAD_TARGET_P99_MS', '900000'));
const TARGET_ERROR_RATE = Number(opt('LOAD_TARGET_ERROR_RATE', '0.01'));

// Must outlast the p99 target, or the suite's own clock fails runs the
// target would have passed.
const INGEST_TIMEOUT_MS = Number(opt('LOAD_INGEST_TIMEOUT_MS', '1200000'));
const POLL_INTERVAL_MS = Number(opt('LOAD_POLL_INTERVAL_MS', '2000'));
const STEP_BUDGET_MS = Number(opt('LOAD_STEP_BUDGET_MS', '60000'));
// The targets are set against a reference document — a 10 MB PDF of about 50
// pages. Point LOAD_DOC_PATH at it for a run those targets apply to. Without
// one the suite generates text of the same size: the pipeline is exercised,
// but parsing a real PDF is not, so the numbers are not comparable.
const DOC_PATH = opt('LOAD_DOC_PATH', '');
const DOC_BYTES = Number(opt('LOAD_DOC_BYTES', '10485760'));
// open() is init-context only, so the bytes are read once and shared.
const REFERENCE = DOC_PATH === '' ? null : open(DOC_PATH, 'b');
const DOC_MIME = opt('LOAD_DOC_MIME', DOC_PATH === '' ? 'text/plain' : 'application/pdf');
const DOC_SUFFIX = DOC_MIME === 'application/pdf' ? 'pdf' : 'txt';

const ingestMs = new Trend('ingestion_total_ms', true);
const reserveMs = new Trend('ingestion_reserve_ms', true);
const putMs = new Trend('ingestion_put_ms', true);
const finalizeMs = new Trend('ingestion_finalize_ms', true);
const indexMs = new Trend('ingestion_index_ms', true);
const failures = new Rate('ingestion_failures');
const searchable = new Counter('ingestion_searchable');
const attempts = new Counter('ingestion_attempts');
const completions = new Counter('ingestion_completions');

export const options = {
  scenarios: arrivalScenario('ingestion', RATE_PER_MINUTE, DURATION, INGEST_TIMEOUT_MS),
  thresholds: {
    ingestion_total_ms: [`p(95)<${TARGET_P95_MS}`, `p(99)<${TARGET_P99_MS}`],
    ingestion_failures: [`rate<${TARGET_ERROR_RATE}`],
    dropped_iterations: ['count==0'],
  },
  summaryTrendStats: SUMMARY_TREND_STATS,
};

const CREATE_SCOPE = `mutation CreateSubScope($name: String!, $parentId: String, $inheritAccess: Boolean) {
  createSubScope(name: $name, parentId: $parentId, inheritAccess: $inheritAccess) { id }
}`;

const CONTENT_UPSERT = `mutation ContentUpsert($input: ContentCreateInput!, $fileUrl: String, $scopeId: String, $sourceOwnerType: String, $storeInternally: Boolean) {
  contentUpsert(input: $input, fileUrl: $fileUrl, scopeId: $scopeId, sourceOwnerType: $sourceOwnerType, storeInternally: $storeInternally) {
    id writeUrl readUrl
  }
}`;

const CONTENT_BY_ID = `query ContentByIdWithMetadata($contentIds: [String!]!) {
  contentById(contentIds: $contentIds) { id ingestionState }
}`;

const CHUNK = `query Chunk($contentId: String!, $skip: Int, $take: Int) {
  chunk(contentId: $contentId, skip: $skip, take: $take) { id }
}`;

const DELETE_SCOPE = `mutation DeleteScope($scopeId: String!) { deleteScope(scopeId: $scopeId) { id } }`;

export function setup() {
  const token = serviceToken();
  // One folder for the whole run: creating one per iteration would measure
  // scope creation as much as ingestion.
  const name = `load-ingestion-${Date.now()}`;
  const r = gqlData(token, CREATE_SCOPE, { name, inheritAccess: true }, 'scope-create', STEP_BUDGET_MS);
  if (!r.ok || !r.data || !r.data.createSubScope) {
    throw new Error(`Could not create the load folder: ${r.reason || 'no scope returned'}`);
  }
  return { token, scopeId: r.data.createSubScope.id };
}

export function teardown(data) {
  if (!data || !data.scopeId) return;
  gqlData(data.token, DELETE_SCOPE, { scopeId: data.scopeId }, 'scope-delete', STEP_BUDGET_MS);
}

export default function (data) {
  const token = data.token;
  attempts.add(1);
  const started = Date.now();
  const key = `load-${exec.scenario.iterationInTest}-${Date.now()}.${DOC_SUFFIX}`;
  // A distinct key per upload; the reference document's bytes are reused, so
  // the content is identical but each piece of content is new.
  const bytes = REFERENCE !== null
    ? REFERENCE
    : `load ${key} `.repeat(Math.ceil(DOC_BYTES / 16)).slice(0, DOC_BYTES);
  const size = REFERENCE !== null ? REFERENCE.byteLength : bytes.length;

  const base = { key, mimeType: DOC_MIME, ownerType: 'SCOPE' };

  const t0 = Date.now();
  const reserve = gqlData(token, CONTENT_UPSERT, {
    input: Object.assign({}, base, { byteSize: 0 }),
    sourceOwnerType: 'USER', scopeId: data.scopeId, storeInternally: true,
  }, 'content-reserve', STEP_BUDGET_MS);
  if (!reserve.ok || !reserve.data || !reserve.data.contentUpsert) {
    failures.add(1); completions.add(1); return;
  }
  reserveMs.add(Date.now() - t0);
  const { writeUrl, readUrl } = reserve.data.contentUpsert;

  const t1 = Date.now();
  const put = http.put(writeUrl, bytes, {
    headers: { 'Content-Type': DOC_MIME },
    tags: { name: 'content-put' },
    timeout: `${STEP_BUDGET_MS}ms`,
  });
  if (put.status < 200 || put.status >= 300) {
    failures.add(1); completions.add(1); return;
  }
  putMs.add(Date.now() - t1);

  const t2 = Date.now();
  const finalize = gqlData(token, CONTENT_UPSERT, {
    input: Object.assign({}, base, { byteSize: size }),
    fileUrl: readUrl, sourceOwnerType: 'USER', scopeId: data.scopeId, storeInternally: true,
  }, 'content-finalize', STEP_BUDGET_MS);
  if (!finalize.ok || !finalize.data || !finalize.data.contentUpsert) {
    failures.add(1); completions.add(1); return;
  }
  finalizeMs.add(Date.now() - t2);
  const contentId = finalize.data.contentUpsert.id;

  // Indexed, then actually chunked. A finished state with no chunk is not
  // searchable, and that is the thing being promised.
  const t3 = Date.now();
  let indexed = false;
  while (Date.now() - started < INGEST_TIMEOUT_MS) {
    const got = gqlData(token, CONTENT_BY_ID, { contentIds: [contentId] }, 'content-state', STEP_BUDGET_MS);
    if (got.ok && got.data && got.data.contentById && got.data.contentById.length) {
      const state = String(got.data.contentById[0].ingestionState || '');
      if (/FAILED|ERROR/i.test(state)) break;
      if (/FINISHED|COMPLETED|DONE/i.test(state)) {
        const c = gqlData(token, CHUNK, { contentId, skip: 0, take: 1 }, 'content-chunk', STEP_BUDGET_MS);
        if (c.ok && c.data && c.data.chunk && c.data.chunk.length > 0) { indexed = true; }
        break;
      }
    }
    sleep(POLL_INTERVAL_MS / 1000);
  }
  indexMs.add(Date.now() - t3);

  completions.add(1);
  if (indexed) {
    searchable.add(1);
    failures.add(0);
    ingestMs.add(Date.now() - started);
  } else {
    failures.add(1);
  }
}

export function handleSummary(summaryData) {
  const m = summaryData.metrics || {};
  const stage = (n) => {
    const v = (m[n] && m[n].values) || {};
    return { p50_ms: v.med === undefined ? null : Math.round(v.med), p95_ms: v['p(95)'] === undefined ? null : Math.round(v['p(95)']) };
  };
  const evidence = buildEvidence({
    scenario: 'ingestion',
    metrics: m,
    trendName: 'ingestion_total_ms',
    failuresName: 'ingestion_failures',
    completedName: 'ingestion_searchable',
    attemptsName: 'ingestion_attempts',
    completionsName: 'ingestion_completions',
    targets: { p95_ms: TARGET_P95_MS, p99_ms: TARGET_P99_MS, error_rate: TARGET_ERROR_RATE },
    load: {
      rate_per_minute: RATE_PER_MINUTE, duration: DURATION,
      document_bytes: REFERENCE !== null ? REFERENCE.byteLength : DOC_BYTES,
      // The targets are set against the reference document. Say which was
      // used, so a run on generated text is not read as meeting them.
      document: REFERENCE !== null ? 'reference' : 'generated',
      document_mime: DOC_MIME,
    },
    // Where the time went, so a regression is attributable to a stage rather
    // than to "ingestion".
    extra: {
      stages: {
        reserve: stage('ingestion_reserve_ms'),
        put: stage('ingestion_put_ms'),
        finalize: stage('ingestion_finalize_ms'),
        index: stage('ingestion_index_ms'),
      },
    },
  });
  return {
    'load-summary.json': JSON.stringify(evidence, null, 2),
    stdout: `\ningestion load: ${evidence.verdict}  p50=${evidence.measured.p50_ms}ms p95=${evidence.measured.p95_ms}ms p99=${evidence.measured.p99_ms}ms errors=${evidence.measured.error_rate} searchable=${evidence.measured.succeeded}\n`,
  };
}
