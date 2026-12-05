// Summarize the requests captured by mock/fake_llm.js.
// Usage: node summarize_requests.js <capture-dir> [--expect-model M] [--expect-key K]
// Prints one JSON document on stdout; exit code is always 0 (the caller makes the assertions).
'use strict';
const fs = require('fs');
const path = require('path');

const dir = process.argv[2];
const args = {};
for (let i = 3; i < process.argv.length; i += 2) args[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];

const files = fs.existsSync(dir) ? fs.readdirSync(dir).filter((f) => f.endsWith('.json')).sort() : [];
const out = { count: files.length, requests: [], chat: [], toolResults: [], toolNames: [] };

for (const f of files) {
  const j = JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8'));
  const b = j.body && typeof j.body === 'object' ? j.body : null;
  const row = {
    file: f,
    method: j.method,
    url: j.url,
    auth: j.headers && j.headers.authorization ? j.headers.authorization.replace(/(Bearer\s+.{0,12}).*/, '$1...') : null,
    authOk: !!(args['expect-key'] && j.headers && j.headers.authorization === 'Bearer ' + args['expect-key']),
    userAgent: j.headers && j.headers['user-agent'],
    contentType: j.headers && j.headers['content-type'],
    headerNames: Object.keys(j.headers || {}).sort(),
  };
  if (b) {
    row.bodyKeys = Object.keys(b).sort();
    row.model = b.model;
    row.stream = b.stream;
    row.stream_options = b.stream_options;
    for (const k of ['max_tokens', 'max_completion_tokens', 'temperature', 'top_p', 'reasoning_effort', 'thinking', 'tool_choice', 'parallel_tool_calls', 'store']) {
      if (k in b) row[k] = b[k];
    }
    row.toolNames = (b.tools || []).map((t) => (t.function ? t.function.name : t.name)).sort();
    row.roles = (b.messages || []).map((m) => m.role);
    const isChat = /\/chat\/completions$/.test(j.url.split('?')[0]);
    if (isChat) {
      out.chat.push(row);
      for (const t of row.toolNames) if (!out.toolNames.includes(t)) out.toolNames.push(t);
      for (const m of b.messages || []) {
        if (m.role === 'tool') out.toolResults.push(typeof m.content === 'string' ? m.content.slice(0, 600) : JSON.stringify(m.content).slice(0, 600));
      }
    }
  }
  out.requests.push(row);
}
out.toolNames.sort();
out.models = [...new Set(out.chat.map((r) => r.model))];
out.paths = [...new Set(out.requests.map((r) => r.url.split('?')[0]))];
console.log(JSON.stringify(out, null, 2));
