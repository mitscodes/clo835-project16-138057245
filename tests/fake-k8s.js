'use strict';
// Tiny stand-in for the Kubernetes API server, used only by tests/smoke.sh on a laptop.
// It accepts Job creation in ONE namespace (like the real Role does) and answers 403 elsewhere.
const http = require('http');
const fs = require('fs');
const NS = process.env.ALLOWED_NS || 'orch-138057245';
const OUT = process.env.OUT || '/tmp/fake-k8s-jobs.jsonl';
http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    const auth = req.headers.authorization || '';
    const send = (code, obj) => { res.writeHead(code, { 'content-type': 'application/json' }); res.end(JSON.stringify(obj)); };
    if (!auth.startsWith('Bearer ')) return send(401, { message: 'Unauthorized' });
    const m = req.url.match(/^\/apis\/batch\/v1\/namespaces\/([^/]+)\/jobs/);
    if (!m) return send(404, { message: 'not found' });
    if (m[1] !== NS) return send(403, { message: `jobs.batch is forbidden in namespace "${m[1]}"` });
    if (req.method === 'POST') { fs.appendFileSync(OUT, JSON.stringify({ auth: auth.slice(0, 14), path: req.url, job: JSON.parse(body) }) + '\n'); return send(201, JSON.parse(body)); }
    return send(200, { items: [] });
  });
}).listen(Number(process.env.PORT || 18080));
