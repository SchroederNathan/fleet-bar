#!/usr/bin/env bun
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import { checkout, root } from './exact-checkout.mjs';

const pinned = readFileSync(resolve(root, 'EXACT2_COMMIT'), 'utf8').trim();
const head = spawnSync('git', ['-C', checkout, 'rev-parse', 'HEAD'], { encoding: 'utf8' });

if (head.status !== 0) {
  console.error(`check: no Exact git checkout at ${checkout}. Clone https://github.com/expo/exact there, or set EXACT.`);
  process.exit(1);
}
const actual = head.stdout.trim();
if (actual === pinned) {
  console.log(`check: Exact ${pinned.slice(0, 10)} matches EXACT2_COMMIT`);
  process.exit(0);
}
const message = [
  `check: Exact at ${checkout} is at ${actual.slice(0, 10)}, and EXACT2_COMMIT pins ${pinned.slice(0, 10)}.`,
  'To move the pin to your checkout, run bun run exact2:pin and commit the result.',
];
if (process.env.CI) {
  console.error(message.join('\n'));
  process.exit(1);
}
console.warn(`${message.join('\n')}\ncheck: continuing with your checkout. CI tests the pinned commit.`);
