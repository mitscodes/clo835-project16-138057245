'use strict';
// Main Server: the only thing the client talks to.
// Long-running work is forwarded to the Job Orchestrator and this server
// returns immediately with a job id. It never waits for the work to finish.
const express = require('express');

const STUDENT_ID = process.env.STUDENT_ID;
if (!STUDENT_ID) { console.error('STUDENT_ID is required'); process.exit(1); }
const PORT = Number(process.env.PORT || 8080);
const ORCH_URL = process.env.ORCH_URL || 'http://localhost:8081';
const ORCH_TIMEOUT_MS = Number(process.env.ORCH_TIMEOUT_MS || 3000);

const app = express();
app.use(express.json({ limit: '10kb' }));

function log(obj) {
  console.log(JSON.stringify({ ts: new Date().toISOString(), studentId: STUDENT_ID, svc: 'main', ...obj }));
}

// one log line per request (health checks are skipped to keep the log readable)
app.use((req, res, next) => {
  const t0 = process.hrtime.bigint();
  res.on('finish', () => {
    if (req.path === '/healthz') return;
    log({ event: 'request', method: req.method, path: req.path, status: res.statusCode,
          ms: Number(process.hrtime.bigint() - t0) / 1e6 });
  });
  next();
});

app.get('/healthz', (req, res) => res.json({ ok: true }));

// Quick request: answered by the Main Server itself, no downstream calls.
app.get('/ping', (req, res) => res.json({ ok: true, studentId: STUDENT_ID, ts: new Date().toISOString() }));

// Forward to the orchestrator and return as soon as it has accepted the work.
async function forward(path, body) {
  const r = await fetch(ORCH_URL + path, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body || {}),
    signal: AbortSignal.timeout(ORCH_TIMEOUT_MS),
  });
  const data = await r.json().catch(() => ({}));
  return { status: r.status, data };
}

function offload(type) {
  return async (req, res) => {
    const t = type || (req.body && req.body.type) || 'queue';
    const path = t === 'ephemeral' ? '/ephemeralJob' : t === 'queue' ? '/queueJob' : null;
    if (!path) return res.status(400).json({ error: "type must be 'queue' or 'ephemeral'" });
    try {
      const { status, data } = await forward(path, req.body);
      res.status(status === 202 ? 202 : status).json({ studentId: STUDENT_ID, type: t, ...data });
    } catch (err) {
      log({ event: 'orchestrator_error', error: String(err) });
      res.status(502).json({ error: 'orchestrator unavailable', detail: String(err) });
    }
  };
}

app.post('/work', offload(null));            // body: {"type":"queue"|"ephemeral","durationSec":30,"count":1}
app.post('/queueJob', offload('queue'));     // same as /work with type=queue
app.post('/ephemeralJob', offload('ephemeral'));

app.get('/queueStats', async (req, res) => {
  try {
    const r = await fetch(ORCH_URL + '/queueStats', { signal: AbortSignal.timeout(ORCH_TIMEOUT_MS) });
    res.status(r.status).json(await r.json());
  } catch (err) { res.status(502).json({ error: 'orchestrator unavailable', detail: String(err) }); }
});

app.listen(PORT, () => log({ event: 'listening', port: PORT, orchestrator: ORCH_URL }));
process.on('SIGTERM', () => process.exit(0));
