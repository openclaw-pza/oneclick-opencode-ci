// Fake OpenAI-compatible server used to capture the exact requests OpenCode sends.
// Usage: node fake_llm.js --port-file FILE --out DIR [--tool NAME --tool-pattern TEXT]   (the tool call is {"pattern": TEXT})
// Every request is saved raw to DIR/NNN_<method>_<path>.json ({headers, body}). The Authorization value is kept as sent
// (it is a fake key). With --tool, the first chat completion that offers that tool is answered with a call to it; later
// requests (which carry the tool result) are answered with plain text. Everything else gets plain text.
'use strict';
const http = require('http');
const fs = require('fs');
const path = require('path');

const args = {};
for (let i = 2; i < process.argv.length; i += 2) args[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];
fs.mkdirSync(args.out, { recursive: true });
let seq = 0;
let toolCalled = false;
const TOOL_ARGS = JSON.stringify({ pattern: args['tool-pattern'] || 'x' });

function sse(res, chunks) {
  res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' });
  for (const c of chunks) res.write('data: ' + (typeof c === 'string' ? c : JSON.stringify(c)) + '\n\n');
  res.end();
}

function chat(req, res, body) {
  const model = body.model || 'fake';
  const base = { id: 'chatcmpl-fake', object: 'chat.completion.chunk', created: 1, model };
  const hasTool = (body.tools || []).some((t) => t.function && t.function.name === args.tool);
  const wantCall = args.tool && !toolCalled && hasTool;
  const usage = { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 };
  if (wantCall) toolCalled = true;
  if (!body.stream) {
    const message = wantCall
      ? { role: 'assistant', content: null, tool_calls: [{ id: 'call_1', type: 'function', function: { name: args.tool, arguments: TOOL_ARGS } }] }
      : { role: 'assistant', content: 'FAKE-REPLY-OK' };
    res.writeHead(200, { 'Content-Type': 'application/json' });
    return res.end(JSON.stringify({ id: 'chatcmpl-fake', object: 'chat.completion', created: 1, model, choices: [{ index: 0, message, finish_reason: wantCall ? 'tool_calls' : 'stop' }], usage }));
  }
  const chunks = [];
  if (wantCall) {
    chunks.push(Object.assign({}, base, { choices: [{ index: 0, delta: { role: 'assistant', content: null, tool_calls: [{ index: 0, id: 'call_1', type: 'function', function: { name: args.tool, arguments: '' } }] }, finish_reason: null }] }));
    chunks.push(Object.assign({}, base, { choices: [{ index: 0, delta: { tool_calls: [{ index: 0, function: { arguments: TOOL_ARGS } }] }, finish_reason: null }] }));
    chunks.push(Object.assign({}, base, { choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }] }));
  } else {
    chunks.push(Object.assign({}, base, { choices: [{ index: 0, delta: { role: 'assistant', content: '' }, finish_reason: null }] }));
    chunks.push(Object.assign({}, base, { choices: [{ index: 0, delta: { content: 'FAKE-REPLY-OK' }, finish_reason: null }] }));
    chunks.push(Object.assign({}, base, { choices: [{ index: 0, delta: {}, finish_reason: 'stop' }] }));
  }
  if (body.stream_options && body.stream_options.include_usage) chunks.push(Object.assign({}, base, { choices: [], usage }));
  chunks.push('[DONE]');
  sse(res, chunks);
}

http.createServer((req, res) => {
  let data = '';
  req.on('data', (c) => { data += c; });
  req.on('end', () => {
    const url = req.url.split('?')[0];
    let body = null;
    try { body = data ? JSON.parse(data) : null; } catch (e) { /* keep raw */ }
    seq += 1;
    const name = String(seq).padStart(3, '0') + '_' + req.method + '_' + url.replace(/[^A-Za-z0-9]+/g, '_') + '.json';
    fs.writeFileSync(path.join(args.out, name), JSON.stringify({ method: req.method, url: req.url, headers: req.headers, body, raw: body ? undefined : data }, null, 2));
    if (req.method === 'POST' && /\/chat\/completions$/.test(url) && body) return chat(req, res, body);
    if (req.method === 'GET' && /\/models$/.test(url)) {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      return res.end(JSON.stringify({ object: 'list', data: [{ id: 'fake-model', object: 'model', owned_by: 'ci' }] }));
    }
    res.writeHead(404, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { message: 'not found: ' + url } }));
  });
}).listen(0, '127.0.0.1', function () {
  fs.writeFileSync(args['port-file'], String(this.address().port));
});
