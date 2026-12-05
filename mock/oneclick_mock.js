// Stand-in for the installer's claim/report API and the download mirrors.
// Usage: node oneclick_mock.js --port-file FILE --log FILE --shape v1|native [--samples DIR]
// Claim: answers success for any pickup with a config rendered from samples/ (fake key only).
// Mirrors: /dl/<asset>, /opencode/v2.4.4/<asset>, /ripgrep/15.2.0/<asset> answer 302 to the official GitHub release URL,
// so the client under test really downloads the official files (and verifies the pinned sha256 itself).
'use strict';
const http = require('http');
const fs = require('fs');
const path = require('path');

const args = {};
for (let i = 2; i < process.argv.length; i += 2) args[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];
const SHAPE = args.shape || 'v1';
const SAMPLES = args.samples || path.join(__dirname, '..', 'samples');
const FAKE_KEY = 'sk-test-FAKEKEY-0123456789abcdef';
const FAKE_PW = 'Pw-Fake-98765432';
const OC_BASE = 'https://github.com/anomalyco/opencode/releases/download/v2.4.4/';
const RG_BASE = 'https://github.com/BurntSushi/ripgrep/releases/download/15.2.0/';

function claimBody() {
  const native = SHAPE === 'native';
  const cfg = JSON.parse(fs.readFileSync(path.join(SAMPLES, native ? 'B_native_openai_kimi57.json' : 'A_v1_openai_glm54.json'), 'utf8'));
  const key = native ? 'providers' : 'provider';
  cfg[key].jichuan[native ? 'settings' : 'options'].apiKey = FAKE_KEY;
  return {
    code: 0,
    message: 'success',
    data: {
      base_url: 'https://cn.jichuanai.com/v1',
      api_key: FAKE_KEY,
      model: cfg.model.replace(/^jichuan\//, ''),
      account: { login: 'jc7k3m2q9x@oneclick-connect.invalid', password: FAKE_PW, login_url: 'https://cn.jichuanai.com/login' },
      card: { spec: 'CI test card', expires_at: '2027-12-31T00:00:00Z' },
      opencode: { provider_id: 'jichuan', shape: native ? 'native' : 'v1', model: cfg.model, small_model: cfg.small_model, provider: cfg[key].jichuan, config: cfg },
    },
  };
}

const log = (o) => fs.appendFileSync(args.log, JSON.stringify(Object.assign({ t: new Date().toISOString() }, o)) + '\n');

http.createServer((req, res) => {
  let data = '';
  req.on('data', (c) => { data += c; });
  req.on('end', () => {
    const url = req.url.split('?')[0];
    let body = null;
    try { body = data ? JSON.parse(data) : null; } catch (e) { /* keep null */ }
    log({ method: req.method, path: url, body: body && url.endsWith('/report') ? body : undefined, range: req.headers.range || undefined });
    if (req.method === 'POST' && url === '/api/v1/oneclick/claim') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      return res.end(JSON.stringify(claimBody()));
    }
    if (req.method === 'POST' && url === '/api/v1/oneclick/report') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      return res.end(JSON.stringify({ code: 0, message: 'success', data: { ok: true } }));
    }
    const m = /^\/(?:dl|opencode\/v2\.4\.4|ripgrep\/15\.2\.0)\/([A-Za-z0-9._-]+)$/.exec(url);
    if ((req.method === 'GET' || req.method === 'HEAD') && m) {
      const asset = m[1];
      const base = asset.startsWith('opencode-desktop-') ? OC_BASE : asset.startsWith('ripgrep-') ? RG_BASE : null;
      if (base) { res.writeHead(302, { Location: base + asset }); return res.end(); }
    }
    res.writeHead(404);
    res.end('not found');
  });
}).listen(0, '127.0.0.1', function () {
  fs.writeFileSync(args['port-file'], String(this.address().port));
});
