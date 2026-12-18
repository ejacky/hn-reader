#!/usr/bin/env node
// Static contract between the staging workflow, the local pre-push watcher and
// the host deploy script (issue #54). Run: node scripts/check-staging-contract.mjs
import fs from 'node:fs';

const read = (p) => fs.readFileSync(p, 'utf8');
const fail = [];
const check = (ok, msg) => { if (!ok) fail.push(msg); };

const wf = read('.github/workflows/deploy-staging.yml');
const hook = read('.githooks/pre-push');
const watcher = read('scripts/staging-fallback.ps1');
const deploy = read('deploy/h43-test/deploy.sh');
const stagingCompose = read('deploy/h43-test/docker-compose.yml');

const wfLines = wf.split(/\r?\n/);
const onIdx = wfLines.findIndex((l) => /^on:/.test(l));
const pushIdx = wfLines.findIndex((l, i) => i > onIdx && /^  push:/.test(l));
const pathsIdx = wfLines.findIndex((l, i) => i > pushIdx && /^    paths:/.test(l));
if (onIdx < 0 || pushIdx < 0 || pathsIdx < 0) {
  fail.push('deploy-staging.yml: cannot find on.push.paths');
} else {
  const paths = [];
  for (let i = pathsIdx + 1; i < wfLines.length && /^\s+- /.test(wfLines[i]); i++) {
    const m = wfLines[i].match(/^\s+- '([^']+)'/);
    if (m) paths.push(m[1]);
  }
  const expected = ['server/**', 'deploy/h43-test/**', 'deploy/h43/Dockerfile', '.github/workflows/deploy-staging.yml'];
  check(paths.length === expected.length, `on.push.paths changed (${paths.join(', ')}); update .githooks/pre-push + this check`);
  for (const p of expected.slice(0, 3)) check(paths.includes(p), `deploy-staging.yml paths missing ${p}`);
  check(paths.some((p) => p.includes('deploy-staging.yml')), 'deploy-staging.yml paths missing the workflow file');
  const globs = paths.map((p) => p.replace(/\*\*$/, '*'));
  for (const g of globs) {
    if (g.includes('/') && !g.includes('deploy-staging.yml')) check(hook.includes(g), `pre-push is_deploy_path missing ${g}`);
  }
}
check(hook.includes("refs/tags/v*"), 'pre-push must match tags v* (same as the workflow)');
check(hook.includes('-RefName "$ref_name"') && hook.includes('-RefKind "$ref_kind"'), 'pre-push must pass -RefName/-RefKind');
check(hook.includes('diff-tree -r --no-renames'), 'pre-push must use plumbing diff-tree with --no-renames');
check(hook.includes('(delete)'), 'pre-push must skip deleted refs');

check(watcher.includes("$_.event -eq 'push'") && watcher.includes('$_.headBranch -eq $RefName'), 'watcher must match event/headBranch/headSha');
check(watcher.includes('--incoming-dir'), 'watcher must pass --incoming-dir');
check(watcher.includes('Enter-LocalLock'), 'watcher must use the local file lock');
check(watcher.includes("--ref-kind '$RefKind' --generation '$generation'"), 'watcher must pass --ref-kind/--generation');

check(wf.includes('.incoming/run-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}'), 'workflow must upload to a unique incoming dir');
check(wf.includes('--incoming-dir'), 'workflow must pass --incoming-dir');
check(wf.includes('--generation'), 'workflow must pass --generation');
check(deploy.includes('flock -w 900 9'), 'deploy.sh must take the host flock');
check(deploy.includes('.deploy.lock'), 'deploy.sh must use .deploy.lock');
check(deploy.includes('--ref-kind') && deploy.includes('--generation') && deploy.includes('.last-deploy-generation'), 'deploy.sh must implement ref-kind/generation staleness');
check(deploy.includes('--force'), 'deploy.sh must support --force');
check(deploy.includes('EXPECTED_ENV=staging'), 'deploy.sh must require env=staging for staging deployments');
check(deploy.includes('wait_healthy "$SHA" "$EXP_VERSION" "$EXPECTED_ENV"'), 'deploy.sh must gate on commit + expected version + env');
check(deploy.includes('cur_env" = "$EXPECTED_ENV"'), 'deploy.sh idempotent skip must require the expected env');
check(stagingCompose.includes('APP_ENV: staging'), 'staging compose must set APP_ENV=staging');
const promote = fs.readFileSync('deploy/h43/promote.sh', 'utf8');
check(promote.includes('stage_env" = "staging"') && promote.includes('wait_prod "$VERSION" "$COMMIT" "production"'), 'promote.sh must require staging env and production env');

if (fail.length) {
  console.error('FAIL');
  for (const f of fail) console.error(' - ' + f);
  process.exit(1);
}
console.log('staging contract OK: workflow paths, hook filter, run matching, incoming dirs, host lock, generation/version gate');
