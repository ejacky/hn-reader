#!/usr/bin/env node
/**
 * Headless popup smoke test for the local-server version row.
 *
 * The real popup talks to chrome.storage / chrome.runtime; this harness copies
 * the extension into a temp directory, injects a small mock before i18n.js and
 * loads the page in headless Chrome. It is intentionally dependency-free: the
 * only requirement is a `google-chrome` (or `chromium`) binary.
 */
import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync } from 'node:child_process';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const extensionDir = join(root, 'extension');
const workRoot = join(root, '.gotmp', 'popup-test');
const messages = JSON.parse(readFileSync(join(extensionDir, '_locales', 'en', 'messages.json'), 'utf8'));
const manifest = JSON.parse(readFileSync(join(extensionDir, 'manifest.json'), 'utf8'));
const currentVersion = manifest.version;
const PROD_URL = 'https://hn-reader.whoareyou.ren';
const STAGE_URL = 'https://test.hn-reader.whoareyou.ren';
const STAGING_HINT = messages.envStagingHint.message;

function findChrome() {
  for (const name of [process.env.CHROME, 'google-chrome', 'chromium', 'chromium-browser']) {
    if (!name) continue;
    try {
      execFileSync(name, ['--version'], { stdio: 'ignore' });
      return name;
    } catch {
      // Try the next binary.
    }
  }
  throw new Error('Chrome/Chromium not found; set CHROME to the binary path');
}

const chrome = findChrome();
const cases = [
  { name: 'local-outdated', mode: 'local', serverVersion: '1.1.0', expectRow: true, expectLink: true,
    expectEnvHidden: true, expectConnText: 'Local server connected' },
  { name: 'local-current', mode: 'local', serverVersion: currentVersion, expectRow: true, expectLink: false,
    expectEnvHidden: true },
  // Old production server, no env field: address fallback must still say Production.
  { name: 'cloud', mode: 'cloud', serverVersion: '1.3.2', expectRow: false, expectLink: false,
    expectEnvHidden: true, expectConnText: 'Cloud service connected' },
  { name: 'cloud-production', mode: 'cloud', serverVersion: '1.3.5', expectRow: false, expectLink: false,
    baseUrl: PROD_URL, serverEnv: 'production', expectEnvHidden: true },
  { name: 'cloud-staging', mode: 'cloud', serverVersion: '1.3.5+abc', expectRow: false, expectLink: false,
    baseUrl: STAGE_URL, serverEnv: 'staging', expectEnvHidden: false, expectEnvText: 'Staging',
    expectEnvClass: 'env-badge env-badge--staging', expectEnvTitle: STAGING_HINT },
  // Old staging server, no env field: address fallback must still say Staging.
  { name: 'cloud-staging-old-server', mode: 'cloud', serverVersion: '1.3.5+abc', expectRow: false, expectLink: false,
    baseUrl: STAGE_URL, expectEnvHidden: false, expectEnvText: 'Staging',
    expectEnvClass: 'env-badge env-badge--staging', expectEnvTitle: STAGING_HINT },
  { name: 'cloud-staging-disconnected', mode: 'cloud', serverVersion: '1.3.5+abc', expectRow: false, expectLink: false,
    baseUrl: STAGE_URL, connected: false, expectEnvHidden: false, expectEnvText: 'Staging',
    expectEnvClass: 'env-badge env-badge--staging', expectEnvTitle: STAGING_HINT,
    expectConnText: 'Cloud service not connected' },
  { name: 'cloud-mismatch', mode: 'cloud', serverVersion: '1.3.5', expectRow: false, expectLink: false,
    baseUrl: STAGE_URL, serverEnv: 'production', expectEnvHidden: false, expectEnvText: 'Environment mismatch',
    expectEnvClass: 'env-badge env-badge--mismatch',
    expectEnvTitle: 'The address suggests Staging, but the server reports Production.' },
  { name: 'cloud-unknown', mode: 'cloud', serverVersion: '1.3.5+abc', expectRow: false, expectLink: false,
    baseUrl: PROD_URL, serverEnv: 'qa', expectEnvHidden: false, expectEnvText: 'Unknown environment',
    expectEnvClass: 'env-badge env-badge--unknown' },
  { name: 'cloud-custom', mode: 'cloud', serverVersion: '1.3.5', expectRow: false, expectLink: false,
    baseUrl: 'https://reader.example.com', serverEnv: 'production', expectEnvHidden: false,
    expectEnvText: 'Custom cloud', expectEnvClass: 'env-badge env-badge--custom' },
];

function mockScript(testCase) {
  return `
(function () {
  const messages = ${JSON.stringify(messages)};
  const state = {
    hn_reader_mode: ${JSON.stringify(testCase.mode)},
    hn_reader_server_url: 'http://localhost:8080'
    ${testCase.baseUrl ? `, hn_reader_cloud_url: ${JSON.stringify(testCase.baseUrl)}` : ''}
    ${testCase.token ? `, hn_reader_cloud_token: ${JSON.stringify(testCase.token)}` : ''}
  };
  const extDir = 'file://' + ${JSON.stringify(join(workRoot, testCase.name, 'extension'))};

  function getMessage(key, subs) {
    const entry = messages[key];
    if (!entry) return '';
    let msg = entry.message;
    for (const [name, spec] of Object.entries(entry.placeholders || {})) {
      const index = Number(String(spec.content).replace('$', '')) - 1;
      msg = msg.split('$' + name + '$').join(subs && subs[index] != null ? String(subs[index]) : '');
    }
    return msg;
  }

  function sendMessage(request, callback) {
    setTimeout(() => {
      let response = { ok: false, error: 'unexpected ' + request.action };
      switch (request.action) {
        case 'probeConnection':
          response = {
            ok: true,
            data: {
              connected: ${testCase.connected !== false},
              info: ${testCase.connected === false
                ? 'null'
                : `{ status: 'ok', version: ${JSON.stringify(testCase.serverVersion)}${testCase.serverEnv !== undefined ? `, env: ${JSON.stringify(testCase.serverEnv)}` : ''} }`},
              versionOk: true
            }
          };
          break;
        case 'apiRequest':
          response = { ok: true, data: { plan: 'free', quota_used: 0, quota_limit: 50, quota_reset_at: null } };
          break;
        case 'getLocaleMessages':
          response = { ok: true, data: messages };
          break;
      }
      callback(response);
    }, 0);
  }

  window.chrome = {
    i18n: {
      getUILanguage: () => 'en-US',
      getMessage: (key, subs) => getMessage(key, subs)
    },
    storage: {
      local: {
        get: (keys) => {
          const list = Array.isArray(keys) ? keys : [keys];
          const out = {};
          for (const key of list) {
            if (key in state) out[key] = state[key];
          }
          return Promise.resolve(out);
        },
        set: (values) => { Object.assign(state, values); return Promise.resolve(); },
        remove: (keys) => {
          for (const key of (Array.isArray(keys) ? keys : [keys])) delete state[key];
          return Promise.resolve();
        }
      }
    },
    runtime: {
      getManifest: () => ({ version: ${JSON.stringify(currentVersion)} }),
      getURL: (path) => extDir + '/' + path,
      sendMessage,
      lastError: undefined,
      onMessage: { addListener: () => {} },
      onInstalled: { addListener: () => {} }
    },
    tabs: { create: () => {} }
  };
})();
`;
}

function runCase(testCase) {
  const dir = join(workRoot, testCase.name);
  const ext = join(dir, 'extension');
  rmSync(dir, { recursive: true, force: true });
  mkdirSync(dir, { recursive: true });
  cpSync(extensionDir, ext, { recursive: true });

  const mock = `
<script>window.__TEST_CASE__ = ${JSON.stringify(testCase.name)};</script>
<script src="mock-chrome.js"></script>
`;
  writeFileSync(join(ext, 'mock-chrome.js'), mockScript(testCase));

  let html = readFileSync(join(ext, 'popup.html'), 'utf8');
  html = html.replace('<script src="i18n.js"></script>', mock + '<script src="i18n.js"></script>');
  html = html.replace('</body>', `
<script>
setTimeout(() => {
  const row = document.getElementById('localVersionRow');
  const link = document.getElementById('localUpdateLink');
  const payload = {
    hidden: !row || row.hidden,
    text: document.getElementById('localVersionText')?.textContent || '',
    linkHidden: !link || link.hidden,
    linkText: link?.textContent || '',
    envHidden: !document.getElementById('envBadge') || document.getElementById('envBadge').hidden,
    envText: document.getElementById('envBadge')?.textContent || '',
    envTitle: document.getElementById('envBadge')?.title || '',
    envClass: document.getElementById('envBadge')?.className || '',
    connText: document.getElementById('connText')?.textContent || '',
    statsPresent: ['cloudStatsToggle', 'cloudStatsSection', 'localStatsToggle', 'localStatsSection']
      .some((id) => document.getElementById(id)),
    recPresent: ['cloudRecSection', 'cloudRecContent', 'localRecSection', 'localRecContent']
      .some((id) => document.getElementById(id))
  };
  document.body.setAttribute('data-test-result', JSON.stringify(payload));
}, 2000);
</script>
</body>`);
  writeFileSync(join(ext, 'popup.html'), html);

  const userData = join(dir, 'chrome-profile');
  const output = execFileSync(chrome, [
    '--headless=new',
    '--disable-gpu',
    '--no-sandbox',
    '--allow-file-access-from-files',
    '--user-data-dir=' + userData,
    '--virtual-time-budget=5000',
    '--dump-dom',
    'file://' + join(ext, 'popup.html'),
  ], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });

  const match = output.match(/data-test-result="([^"]*)"/);
  if (!match) {
    throw new Error(`${testCase.name}: test result attribute missing`);
  }
  const result = JSON.parse(match[1]
    .replace(/&quot;/g, '"')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>'));
  return result;
}

// The welcome page is the other surface that renders the environment badge.
// It has no version row, so it gets its own small runner with the same mock:
// production must leave both the badge and its wrapper hidden (no 10px empty
// slot); staging must show the orange badge and its warning title.
function runWelcomeCase(testCase) {
  const dir = join(workRoot, testCase.name);
  const ext = join(dir, 'extension');
  rmSync(dir, { recursive: true, force: true });
  mkdirSync(dir, { recursive: true });
  cpSync(extensionDir, ext, { recursive: true });

  const mock = `
<script>window.__TEST_CASE__ = ${JSON.stringify(testCase.name)};</script>
<script src="mock-chrome.js"></script>
`;
  writeFileSync(join(ext, 'mock-chrome.js'), mockScript(testCase));
  let html = readFileSync(join(ext, 'welcome.html'), 'utf8');
  html = html.replace('<script src="i18n.js"></script>', mock + '<script src="i18n.js"></script>');
  html = html.replace('</body>', `
<script>
setTimeout(() => {
  const badge = document.getElementById('envBadge');
  const wrap = badge?.parentElement;
  const payload = {
    envHidden: !badge || badge.hidden,
    envText: badge?.textContent || '',
    envTitle: badge?.title || '',
    envClass: badge?.className || '',
    wrapperHidden: !wrap || wrap.hidden,
    wrapperDisplay: wrap ? getComputedStyle(wrap).display : '',
    wrapperHeight: wrap ? wrap.getBoundingClientRect().height : -1
  };
  document.body.setAttribute('data-test-result', JSON.stringify(payload));
}, 2000);
</script>
</body>`);
  writeFileSync(join(ext, 'welcome.html'), html);

  const output = execFileSync(chrome, [
    '--headless=new',
    '--disable-gpu',
    '--no-sandbox',
    '--allow-file-access-from-files',
    '--user-data-dir=' + join(dir, 'chrome-profile'),
    '--virtual-time-budget=5000',
    '--dump-dom',
    'file://' + join(ext, 'welcome.html'),
  ], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  const match = output.match(/data-test-result="([^"]*)"/);
  if (!match) throw new Error(`${testCase.name}: test result attribute missing`);
  return JSON.parse(match[1]
    .replace(/&quot;/g, '"')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>'));
}

let failed = 0;
for (const testCase of cases) {
  const result = runCase(testCase);
  const rowOk = result.hidden === !testCase.expectRow;
  const textOk = testCase.expectRow ? result.text === `Local server v${testCase.serverVersion}` : true;
  const linkOk = result.linkHidden === !testCase.expectLink
    && (!testCase.expectLink || result.linkText === `v${currentVersion} available — download`);
  const envOk = testCase.expectEnvHidden
    ? result.envHidden === true && result.envText === '' && result.envTitle === ''
      && result.envClass === 'env-badge'
    : result.envHidden === false && result.envText === testCase.expectEnvText
      && result.envClass === testCase.expectEnvClass;
  const envTitleOk = !testCase.expectEnvTitle || result.envTitle === testCase.expectEnvTitle;
  const connOk = !testCase.expectConnText || result.connText === testCase.expectConnText;
  const statsOk = result.statsPresent === false;
  const recOk = result.recPresent === false;
  const ok = rowOk && textOk && linkOk && envOk && envTitleOk && connOk && statsOk && recOk;
  if (!ok) {
    failed++;
    console.error(`FAIL ${testCase.name}: ${JSON.stringify(result)}; expected env=${JSON.stringify({ hidden: testCase.expectEnvHidden, text: testCase.expectEnvText, title: testCase.expectEnvTitle, className: testCase.expectEnvClass, connText: testCase.expectConnText })}`);
  } else {
    console.log(`ok ${testCase.name}: ${JSON.stringify(result)}`);
  }
}

const welcomeCases = [
  { name: 'welcome-production', mode: 'cloud', serverVersion: '1.3.2', token: 'test-token', expectHidden: true },
  { name: 'welcome-staging', mode: 'cloud', serverVersion: '1.3.5+abc', token: 'test-token',
    baseUrl: STAGE_URL, serverEnv: 'staging', expectHidden: false },
];
for (const testCase of welcomeCases) {
  const result = runWelcomeCase(testCase);
  const badgeOk = testCase.expectHidden
    ? result.envHidden === true && result.envText === '' && result.envTitle === '' && result.envClass === 'env-badge'
    : result.envHidden === false && result.envText === 'Staging'
      && result.envTitle === STAGING_HINT && result.envClass === 'env-badge env-badge--staging';
  // When hidden, the wrapper must collapse completely (no empty slot).
  const wrapperOk = testCase.expectHidden
    ? result.wrapperHidden === true && result.wrapperDisplay === 'none' && result.wrapperHeight === 0
    : result.wrapperHidden === false && result.wrapperDisplay !== 'none';
  if (!badgeOk || !wrapperOk) {
    failed++;
    console.error(`FAIL ${testCase.name}: ${JSON.stringify(result)}`);
  } else {
    console.log(`ok ${testCase.name}: ${JSON.stringify(result)}`);
  }
}

if (failed > 0) {
  process.exit(1);
}
console.log('popup version row checks passed');
