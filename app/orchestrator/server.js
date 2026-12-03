'use strict';
// Job Orchestrator Server.
//   POST /queueJob      -> pushes jobs onto the Redis/BullMQ queue (KEDA scales the workers)
//   POST /ephemeralJob  -> creates a one-shot Kubernetes Job through the native API,
//                          authenticated with this Pod's own ServiceAccount token
const express = require('express');
const fs = require('fs');
const http = require('http');
const https = require('https');
const nodePath = require('path');
const crypto = require('crypto');
const { Queue } = require('bullmq');

const STUDENT_ID = process.env.STUDENT_ID;
if (!STUDENT_ID) { console.error('STUDENT_ID is required'); process.exit(1); }
const PORT = Number(process.env.PORT || 8080);
const QUEUE_NAME = process.env.QUEUE_NAME || `orch-${STUDENT_ID}`;
const SA_DIR = process.env.SA_DIR || '/var/run/secrets/kubernetes.io/serviceaccount';
const K8S_API_URL = process.env.K8S_API_URL ||
  `https://${process.env.KUBERNETES_SERVICE_HOST}:${process.env.KUBERNETES_SERVICE_PORT}`;
const NAMESPACE = process.env.NAMESPACE ||
  (fs.existsSync(nodePath.join(SA_DIR, 'namespace')) ? fs.readFileSync(nodePath.join(SA_DIR, 'namespace'), 'utf8').trim() : `orch-${STUDENT_ID}`);
const EPHEMERAL_IMAGE = process.env.EPHEMERAL_IMAGE || 'busybox:1.37.0';
const MAX_DURATION = 600;
const MAX_COUNT = 500;

const connection = {
  host: process.env.REDIS_HOST || 'localhost',
  port: Number(process.env.REDIS_PORT || 6379),
  password: process.env.REDIS_PASSWORD || undefined,
};

// attempts + backoff: a job that throws is retried. removeOnComplete keeps the last
// 1000 finished jobs in Redis so each job's record (with the student ID) can be read back.
const queue = new Queue(QUEUE_NAME, {
  connection,
  defaultJobOptions: {
    attempts: 3,
    backoff: { type: 'fixed', delay: 2000 },
    removeOnComplete: { count: 1000 },
    removeOnFail: { count: 1000 },
  },
});
queue.on('error', (err) => log({ event: 'redis_error', error: String(err) }));

function log(obj) {
  console.log(JSON.stringify({ ts: new Date().toISOString(), studentId: STUDENT_ID, svc: 'orchestrator', ...obj }));
}

// ---- minimal Kubernetes API client (no library: plain HTTPS + the mounted token) ----
function k8s(method, apiPath, body) {
  return new Promise((resolve, reject) => {
    let token;
    try { token = fs.readFileSync(nodePath.join(SA_DIR, 'token'), 'utf8').trim(); }
    catch (e) { return reject(new Error('cannot read ServiceAccount token: ' + e.message)); }
    const url = new URL(K8S_API_URL + apiPath);
    const isHttps = url.protocol === 'https:';
    const payload = body ? JSON.stringify(body) : null;
    const opts = {
      method, hostname: url.hostname, port: url.port || (isHttps ? 443 : 80), path: url.pathname + url.search,
      headers: { Authorization: `Bearer ${token}`, Accept: 'application/json',
                 ...(payload ? { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(payload) } : {}) },
      timeout: 5000,
    };
    if (isHttps) opts.ca = fs.readFileSync(nodePath.join(SA_DIR, 'ca.crt'));
    const req = (isHttps ? https : http).request(opts, (res) => {
      let data = '';
      res.on('data', (c) => (data += c));
      res.on('end', () => {
        let parsed = {};
        try { parsed = data ? JSON.parse(data) : {}; } catch (_) { parsed = { raw: data }; }
        resolve({ status: res.statusCode, body: parsed });
      });
    });
    req.on('timeout', () => req.destroy(new Error('Kubernetes API timeout')));
    req.on('error', reject);
    if (payload) req.write(payload);
    req.end();
  });
}

function parseDuration(v) {
  const n = v === undefined ? 30 : Number(v);
  return Number.isInteger(n) && n >= 1 && n <= MAX_DURATION ? n : null;
}

const app = express();
app.use(express.json({ limit: '10kb' }));

app.get('/healthz', (req, res) => res.json({ ok: true }));
app.get('/readyz', async (req, res) => {
  try { await (await queue.client).ping(); res.json({ ok: true }); }
  catch (e) { res.status(503).json({ ok: false, error: String(e) }); }
});

// ---- POST /queueJob : enqueue `count` jobs of `durationSec` seconds ----
app.post('/queueJob', async (req, res) => {
  const durationSec = parseDuration(req.body && req.body.durationSec);
  const count = req.body && req.body.count !== undefined ? Number(req.body.count) : 1;
  if (durationSec === null) return res.status(400).json({ error: `durationSec must be an integer 1..${MAX_DURATION}` });
  if (!Number.isInteger(count) || count < 1 || count > MAX_COUNT) return res.status(400).json({ error: `count must be an integer 1..${MAX_COUNT}` });
  const requestId = crypto.randomBytes(4).toString('hex');
  try {
    const jobs = await queue.addBulk(Array.from({ length: count }, (_, i) => ({
      name: 'task',
      data: { studentId: STUDENT_ID, requestId, seq: i + 1, durationSec, enqueuedAt: new Date().toISOString() },
    })));
    log({ event: 'queued', requestId, count, durationSec, firstJobId: jobs[0].id });
    res.status(202).json({ accepted: true, queue: QUEUE_NAME, requestId, count, durationSec,
                           jobId: jobs[0].id, jobIds: jobs.map((j) => j.id) });
  } catch (err) {
    log({ event: 'queue_error', error: String(err) });
    res.status(503).json({ error: 'queue unavailable', detail: String(err) });
  }
});

// ---- POST /ephemeralJob : create a one-shot Kubernetes Job through the API ----
app.post('/ephemeralJob', async (req, res) => {
  const durationSec = parseDuration(req.body && req.body.durationSec);
  if (durationSec === null) return res.status(400).json({ error: `durationSec must be an integer 1..${MAX_DURATION}` });
  const id = crypto.randomBytes(3).toString('hex');
  const name = `ephemeral-${STUDENT_ID}-${id}`;
  const labels = { app: 'ephemeral-worker', 'student-id': STUDENT_ID, 'created-by': 'orchestrator' };
  // durationSec is a validated integer; everything else in the script is a fixed string.
  const script =
    `echo "{\\"studentId\\":\\"$STUDENT_ID\\",\\"job\\":\\"$JOB_NAME\\",\\"event\\":\\"start\\",\\"durationSec\\":${durationSec}}"; ` +
    `sleep ${durationSec}; ` +
    `echo "{\\"studentId\\":\\"$STUDENT_ID\\",\\"job\\":\\"$JOB_NAME\\",\\"event\\":\\"done\\"}"`;
  const job = {
    apiVersion: 'batch/v1', kind: 'Job',
    metadata: { name, namespace: NAMESPACE, labels },
    spec: {
      backoffLimit: 0,
      activeDeadlineSeconds: durationSec + 120,
      ttlSecondsAfterFinished: 900,
      template: {
        metadata: { labels },
        spec: {
          restartPolicy: 'Never',
          automountServiceAccountToken: false,
          containers: [{
            name: 'task', image: EPHEMERAL_IMAGE, command: ['sh', '-c', script],
            env: [{ name: 'STUDENT_ID', value: STUDENT_ID }, { name: 'JOB_NAME', value: name }],
            resources: { requests: { cpu: '50m', memory: '16Mi' }, limits: { cpu: '100m', memory: '32Mi' } },
            securityContext: { allowPrivilegeEscalation: false, runAsNonRoot: true, runAsUser: 1000,
                               capabilities: { drop: ['ALL'] } },
          }],
        },
      },
    },
  };
  try {
    const r = await k8s('POST', `/apis/batch/v1/namespaces/${NAMESPACE}/jobs`, job);
    if (r.status !== 201) {
      log({ event: 'job_create_failed', status: r.status, message: r.body && r.body.message });
      return res.status(502).json({ error: 'kubernetes API refused the Job', status: r.status, message: r.body && r.body.message });
    }
    log({ event: 'job_created', job: name, durationSec });
    res.status(202).json({ accepted: true, jobId: name, jobName: name, namespace: NAMESPACE, durationSec, labels });
  } catch (err) {
    log({ event: 'job_create_error', error: String(err) });
    res.status(502).json({ error: 'kubernetes API unreachable', detail: String(err) });
  }
});

// ---- read-only helpers used by the runbook ----
app.get('/ephemeralJob/:name', async (req, res) => {
  try {
    const r = await k8s('GET', `/apis/batch/v1/namespaces/${NAMESPACE}/jobs/${encodeURIComponent(req.params.name)}`);
    const s = (r.body && r.body.status) || {};
    res.status(r.status === 200 ? 200 : r.status).json(r.status === 200
      ? { jobName: req.params.name, active: s.active || 0, succeeded: s.succeeded || 0, failed: s.failed || 0 }
      : { error: r.body && r.body.message });
  } catch (err) { res.status(502).json({ error: String(err) }); }
});

app.get('/queueStats', async (req, res) => {
  try {
    const counts = await queue.getJobCounts('wait', 'active', 'delayed', 'completed', 'failed');
    res.json({ studentId: STUDENT_ID, queue: QUEUE_NAME, ...counts });
  } catch (err) { res.status(503).json({ error: String(err) }); }
});

app.get('/jobs/:id', async (req, res) => {
  try {
    const job = await queue.getJob(req.params.id);
    if (!job) return res.status(404).json({ error: 'not found (never existed, or trimmed from the last-1000 history)' });
    res.json({ id: job.id, state: await job.getState(), attemptsMade: job.attemptsMade, data: job.data,
               result: job.returnvalue, failedReason: job.failedReason || null });
  } catch (err) { res.status(503).json({ error: String(err) }); }
});

// RBAC self-test: asks the API server, with THIS Pod's token, to list Jobs in a namespace.
// 200 in orch-<id>, 403 everywhere else. Read-only.
app.get('/selfTest/:namespace', async (req, res) => {
  try {
    const r = await k8s('GET', `/apis/batch/v1/namespaces/${encodeURIComponent(req.params.namespace)}/jobs?limit=1`);
    res.json({ namespace: req.params.namespace, apiStatus: r.status, allowed: r.status === 200, message: r.status === 200 ? 'ok' : (r.body && r.body.message) });
  } catch (err) { res.status(502).json({ error: String(err) }); }
});

const server = app.listen(PORT, () => log({ event: 'listening', port: PORT, queue: QUEUE_NAME, namespace: NAMESPACE }));
process.on('SIGTERM', async () => { server.close(); await queue.close(); process.exit(0); });
