'use strict';
// BullMQ worker: pulls jobs from Redis, "works" for durationSec seconds, records the student ID.
// KEDA owns the replica count of the Deployment that runs this file.
const { Worker } = require('bullmq');

const STUDENT_ID = process.env.STUDENT_ID;
if (!STUDENT_ID) { console.error('STUDENT_ID is required'); process.exit(1); }
const QUEUE_NAME = process.env.QUEUE_NAME || `orch-${STUDENT_ID}`;
const POD_NAME = process.env.POD_NAME || require('os').hostname();
const SHUTDOWN_WAIT_MS = Number(process.env.SHUTDOWN_WAIT_MS || 25000);

const connection = {
  host: process.env.REDIS_HOST || 'localhost',
  port: Number(process.env.REDIS_PORT || 6379),
  password: process.env.REDIS_PASSWORD || undefined,
};

function log(obj) {
  console.log(JSON.stringify({ ts: new Date().toISOString(), studentId: STUDENT_ID, svc: 'worker', pod: POD_NAME, ...obj }));
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const worker = new Worker(QUEUE_NAME, async (job) => {
  const { durationSec } = job.data;
  log({ event: 'start', jobId: job.id, attempt: job.attemptsMade + 1, durationSec });
  await sleep(durationSec * 1000);          // the "long task"
  const result = {
    studentId: STUDENT_ID, processedBy: POD_NAME, jobId: job.id, durationSec,
    attempt: job.attemptsMade + 1, finishedAt: new Date().toISOString(),
  };
  log({ event: 'done', ...result });
  return result;                            // stored in Redis with the job
}, {
  connection,
  concurrency: 1,          // one job per Pod, so replicas == jobs in flight
  lockDuration: 15000,     // a worker must renew its lock every ~7s ...
  stalledInterval: 10000,  // ... otherwise a surviving worker finds the job "stalled"
  maxStalledCount: 3,      // and puts it back on the wait list (up to 3 times)
});

worker.on('failed', (job, err) => log({ event: 'failed', jobId: job && job.id, error: String(err) }));
worker.on('stalled', (jobId) => log({ event: 'stalled_detected', jobId }));
worker.on('error', (err) => log({ event: 'error', error: String(err) }));
worker.on('ready', () => log({ event: 'ready', queue: QUEUE_NAME }));

// Graceful stop (scale-down, rollout, `kubectl delete pod`): stop taking jobs and give the
// running one a short time to finish. If it does not, the process exits anyway and the job is
// recovered from the active list by another worker once its lock expires.
let stopping = false;
async function shutdown(sig) {
  if (stopping) return; stopping = true;
  log({ event: 'shutdown', signal: sig });
  await Promise.race([worker.close(), sleep(SHUTDOWN_WAIT_MS)]);
  process.exit(0);
}
process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
