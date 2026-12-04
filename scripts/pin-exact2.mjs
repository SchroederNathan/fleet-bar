#!/usr/bin/env bun
import { readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import { checkout, root } from './exact-checkout.mjs';

function run(command, args, options = {}) {
  const result = spawnSync(command, args, { cwd: root, stdio: 'inherit', ...options });
  if (result.error) throw result.error;
  if (result.status !== 0) process.exit(result.status ?? 1);
}

const head = spawnSync('git', ['-C', checkout, 'rev-parse', 'HEAD'], { encoding: 'utf8' });
if (head.status !== 0) {
  console.error(`pin: no Exact git checkout at ${checkout}. Set EXACT.`);
  process.exit(1);
}
const dirty = spawnSync('git', ['-C', checkout, 'status', '--porcelain', '--untracked-files=no'], { encoding: 'utf8' });
if (dirty.stdout.trim()) {
  console.error(`pin: ${checkout} has uncommitted changes.`);
  process.exit(1);
}
const commit = head.stdout.trim();
writeFileSync(resolve(root, 'EXACT2_COMMIT'), `${commit}\n`);
console.log(`pin: EXACT2_COMMIT is now ${commit}`);

run(process.execPath, ['exact.mjs', 'update']);
run(process.execPath, ['exact.mjs', 'lock']);
run(process.execPath, ['run', 'check']);
run('git', ['status', '--short']);
