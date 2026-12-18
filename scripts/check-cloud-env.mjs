#!/usr/bin/env node
/**
 * Pure tests for cloud-environment classification and badge rendering (issue #55).
 * No browser needed: config.js and env-badge.js are CommonJS-exported as well.
 */
import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const require = createRequire(import.meta.url);
const { classifyCloudEnvironment } = require(join(root, 'extension', 'config.js'));
const en = JSON.parse(readFileSync(join(root, 'extension', '_locales', 'en', 'messages.json'), 'utf8'));

const PROD = 'https://hn-reader.whoareyou.ren';
const STAGE = 'https://test.hn-reader.whoareyou.ren';
let failed = 0;
function check(name, actual, want) {
  const ok = JSON.stringify(actual) === JSON.stringify(want);
  if (!ok) {
    failed++;
    console.error(`FAIL ${name}: got ${JSON.stringify(actual)}, want ${JSON.stringify(want)}`);
  } else {
    console.log(`ok ${name}`);
  }
}

// ---- official origins + env truth table -----------------------------------
const cases = [
  ['prod default (old server, env missing)', PROD, undefined, 'production'],
  ['prod with trailing slash', PROD + '/', undefined, 'production'],
  ['prod confirmed', PROD, 'production', 'production'],
  ['prod reported staging -> mismatch', PROD, 'staging', 'mismatch'],
  ['prod unknown env', PROD, 'unknown', 'unknown'],
  ['prod local env', PROD, 'local', 'unknown'],
  ['prod empty env', PROD, '', 'unknown'],
  ['prod non-string env', PROD, { env: 'production' }, 'unknown'],
  ['staging default (old server, env missing)', STAGE, undefined, 'staging'],
  ['staging confirmed', STAGE, 'staging', 'staging'],
  ['staging reported production -> mismatch', STAGE, 'production', 'mismatch'],
  ['staging unknown env', STAGE, 'unknown', 'unknown'],
  ['staging local env', STAGE, 'local', 'unknown'],
  ['staging bogus env', STAGE, 'stagng', 'unknown'],
  ['custom https server claiming production', 'https://reader.example.com', 'production', 'custom'],
  ['custom http localhost claiming production', 'http://localhost:8080', 'production', 'custom'],
  ['custom with path on official host', PROD + '/prefix', 'production', 'custom'],
  ['custom http on official host', 'http://hn-reader.whoareyou.ren', 'production', 'custom'],
  ['custom non-default port on official host', PROD + ':8443', 'production', 'custom'],
  ['custom userinfo on official host', 'https://user:pass@hn-reader.whoareyou.ren', 'production', 'custom'],
  ['custom suffix domain', 'https://test.hn-reader.whoareyou.ren.evil.example', 'staging', 'custom'],
  ['custom lookalike prefix', 'https://evil-test.hn-reader.whoareyou.ren', 'staging', 'custom'],
  ['custom query on official host', PROD + '/?x=1', 'production', 'custom'],
  ['custom hash on official host', PROD + '/#x', 'production', 'custom'],
  ['host is case-insensitive', 'https://HN-READER.WHOAREYOU.REN/', 'production', 'production'],
  ['default :443 is canonical', PROD + ':443', 'production', 'production'],
  ['unparseable baseUrl', 'not a url', 'production', 'unknown'],
  ['empty baseUrl', '', undefined, 'unknown'],
];
for (const [name, baseUrl, serverEnv, want] of cases) {
  check(name, classifyCloudEnvironment(baseUrl, serverEnv), want);
}

// ---- badge rendering (shared popup/welcome helper) -----------------------
const messages = en;
globalThis.t = (key, subs) => {
  const entry = messages[key];
  if (!entry) return key;
  let msg = entry.message;
  for (const [placeholder, spec] of Object.entries(entry.placeholders || {})) {
    const index = Number(String(spec.content).replace('$', '')) - 1;
    msg = msg.split('$' + placeholder + '$').join(subs && subs[index] != null ? String(subs[index]) : '');
  }
  return msg;
};
globalThis.classifyCloudEnvironment = classifyCloudEnvironment;
const { renderEnvironmentBadge } = require(join(root, 'extension', 'env-badge.js'));

function el() {
  return {
    hidden: true,
    textContent: '',
    className: '',
    title: '',
    parentElement: { hidden: false, classList: { contains: (name) => name === 'welcome-env' } },
    removeAttribute(n) { delete this[n]; }
  };
}
function badgeState(e) {
  return { hidden: e.hidden, text: e.textContent, title: e.title || '', className: e.className };
}
function render(cfg, serverEnv, e = el()) {
  renderEnvironmentBadge(e, cfg, serverEnv);
  return badgeState(e);
}

const hiddenState = { hidden: true, text: '', title: '', className: 'env-badge' };
check('local mode hides badge', render({ mode: 'local', baseUrl: 'http://localhost:8080' }, undefined), {
  hidden: true, text: '', title: '', className: 'env-badge'
});
// Production is the default: no positive badge, clean DOM state, no
// "Production" text/title — for both old servers (no env) and env=production.
check('official production (old server, no env) hides badge', render({ mode: 'cloud', baseUrl: PROD }, undefined), hiddenState);
check('official production confirmed hides badge', render({ mode: 'cloud', baseUrl: PROD }, 'production'), hiddenState);
check('official production + production emits no Production text', (() => {
  const s = render({ mode: 'cloud', baseUrl: PROD }, 'production');
  return s.text.includes('Production') || s.title.includes('Production');
})(), false);

const stagingState = render({ mode: 'cloud', baseUrl: STAGE }, 'staging');
check('staging badge text/class', [stagingState.hidden, stagingState.text, stagingState.className],
  [false, 'Staging', 'env-badge env-badge--staging']);
check('staging badge title warns data may be reset', stagingState.title, messages.envStagingHint.message);
check('old staging server (no env) still shows staging from address',
  render({ mode: 'cloud', baseUrl: STAGE }, undefined).text, 'Staging');
check('custom badge text', render({ mode: 'cloud', baseUrl: 'https://reader.example.com' }, 'production'), {
  hidden: false, text: 'Custom cloud', title: '', className: 'env-badge env-badge--custom'
});
check('unknown badge text', render({ mode: 'cloud', baseUrl: PROD }, 'qa').text, 'Unknown environment');
const mismatch = render({ mode: 'cloud', baseUrl: STAGE }, 'production');
check('mismatch badge text/class', [mismatch.text, mismatch.className], ['Environment mismatch', 'env-badge env-badge--mismatch']);
check('mismatch title explains both sides', mismatch.title, 'The address suggests Staging, but the server reports Production.');
check('mismatch other direction title', render({ mode: 'cloud', baseUrl: PROD }, 'staging').title,
  'The address suggests Production, but the server reports Staging.');

// A reused element must fully reset when going staging -> production (popup
// refresh and welcome re-render both reuse the same element).
const reused = el();
render({ mode: 'cloud', baseUrl: STAGE }, 'staging', reused);
check('staging -> production resets every rendered field', render({ mode: 'cloud', baseUrl: PROD }, 'production', reused), hiddenState);
check('production -> staging shows again', render({ mode: 'cloud', baseUrl: STAGE }, 'staging', reused), {
  hidden: false, text: 'Staging', title: messages.envStagingHint.message, className: 'env-badge env-badge--staging'
});
check('staging shows the welcome wrapper', reused.parentElement.hidden, false);
render({ mode: 'cloud', baseUrl: PROD }, 'production', reused);
check('production hides the welcome wrapper (no empty slot)', reused.parentElement.hidden, true);

// Wiring checks for both extension surfaces (headless Chrome covers the popup
// behavior in check-popup.mjs; welcome.html has no separate browser harness).
const popupHtml = readFileSync(join(root, 'extension', 'popup.html'), 'utf8');
const welcomeHtml = readFileSync(join(root, 'extension', 'welcome.html'), 'utf8');
const welcomeJs = readFileSync(join(root, 'extension', 'welcome.js'), 'utf8');
check('popup wires the environment badge', popupHtml.includes('id="envBadge"') && popupHtml.includes('src="env-badge.js"'), true);
check('welcome wires the environment badge', welcomeHtml.includes('id="envBadge"')
  && welcomeHtml.includes('src="env-badge.js"')
  && welcomeJs.includes('renderEnvironmentBadge(envBadge, cfg, env)'), true);

if (failed) {
  console.error(`\n${failed} environment check(s) failed`);
  process.exit(1);
}
console.log('cloud environment classifier and badge checks passed');
