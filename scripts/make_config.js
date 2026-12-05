// Usage: node make_config.js <sample.json> <out.json> <baseURL|-> [--overlay]
// Copies a rendered sample config, sets the fake API key, and (unless baseURL is "-") points the provider at a local fake server.
// With --overlay, writes only the part that overrides the provider endpoint (for OPENCODE_CONFIG on top of the installed file).
'use strict';
const fs = require('fs');

const [src, dst, base] = process.argv.slice(2);
const overlay = process.argv.includes('--overlay');
const FAKE_KEY = 'sk-test-FAKEKEY-0123456789abcdef';
const cfg = JSON.parse(fs.readFileSync(src, 'utf8'));
const key = cfg.provider ? 'provider' : 'providers';
const sub = key === 'provider' ? 'options' : 'settings';
const p = cfg[key].jichuan;
p[sub].apiKey = FAKE_KEY;
if (base && base !== '-') p[sub].baseURL = base;
if (overlay) {
  const o = {};
  o[key] = { jichuan: {} };
  o[key].jichuan[sub] = { baseURL: p[sub].baseURL };
  fs.writeFileSync(dst, JSON.stringify(o, null, 2));
} else {
  fs.writeFileSync(dst, JSON.stringify(cfg, null, 2));
}
console.log(JSON.stringify({ key, model: cfg.model, small_model: cfg.small_model, models: Object.keys(p.models) }));
