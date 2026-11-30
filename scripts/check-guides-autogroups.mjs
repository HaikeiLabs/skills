/**
 * Fail if a guide in docs/guides treats `admins` or `members` as built-in
 * groups.
 *
 * Kei seeds no groups: the only built-in groups are the autogroups
 * `autogroup:member` (everyone with workspace access) and `autogroup:admin`
 * (org owners and admins, and workspace admins), computed from roles. A guide
 * that uses `group:admins` / `group:members`, or says a subject is "in
 * `admins`", teaches a group that no longer exists in a new workspace.
 *
 * Node builtins only, in the style of scripts/check-stale-console-docs.mjs.
 */

import { readFileSync, readdirSync } from 'node:fs';
import { join, relative, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import process from 'node:process';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const GUIDES = join(ROOT, 'docs', 'guides');

const SEEDED = [
  /\bgroup:(admins|members)\b/g,
  /\bin `(admins|members)`/g,
  /`(admins|members)` group\b/g,
];

const matches = [];
for (const name of readdirSync(GUIDES)) {
  if (!name.endsWith('.md')) continue;
  const file = join(GUIDES, name);
  readFileSync(file, 'utf8').split('\n').forEach((line, i) => {
    for (const re of SEEDED) {
      for (const m of line.matchAll(re)) {
        matches.push(`${relative(ROOT, file)}:${i + 1}: ${m[0]}`);
      }
    }
  });
}

if (matches.length) {
  for (const m of matches) {
    process.stderr.write(`check-guides-autogroups: seeded group name ${m} (use autogroup:admin / autogroup:member)\n`);
  }
  process.exit(1);
}
process.stdout.write('no seeded group names in docs/guides\n');
