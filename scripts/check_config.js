// Usage: node check_config.js <opencode.json> <v1|native> <model>
// Prints one line per problem; exit code 0 only when the installed configuration is exactly what the installer must leave behind.
'use strict';
const fs = require('fs');

const [file, shape, model] = process.argv.slice(2);
const raw = fs.readFileSync(file);
const problems = [];
if (raw.length >= 3 && raw[0] === 0xef && raw[1] === 0xbb && raw[2] === 0xbf) problems.push('file has a UTF-8 BOM');
const cfg = JSON.parse(raw.toString('utf8'));
const native = shape === 'native';
const p = (native ? cfg.providers : cfg.provider) && (native ? cfg.providers : cfg.provider).jichuan;
if (!p) problems.push('provider jichuan missing under ' + (native ? 'providers' : 'provider'));
else {
  const s = native ? p.settings : p.options;
  if (!s || s.baseURL !== 'https://cn.jichuanai.com/v1') problems.push('baseURL is ' + (s && s.baseURL));
  if (!s || s.apiKey !== 'sk-test-FAKEKEY-0123456789abcdef') problems.push('apiKey is not the claimed key');
  if (!p.models || !p.models[model]) problems.push('model ' + model + ' missing from provider.models');
}
if (cfg.model !== 'jichuan/' + model) problems.push('model is ' + cfg.model);
if (cfg.small_model !== 'jichuan/' + model) problems.push('small_model is ' + cfg.small_model);
if (!Array.isArray(cfg.disabled_providers) || !cfg.disabled_providers.includes('opencode')) problems.push('disabled_providers lacks opencode');
if (cfg.share !== 'disabled') problems.push('share is ' + cfg.share);
for (const l of problems) console.log(l);
process.exit(problems.length ? 1 : 0);
