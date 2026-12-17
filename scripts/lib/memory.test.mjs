import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { DEFAULT_MEMORY_LIMIT_MB, groupRssBytes, logOutOfBand, resolveMemoryLimitBytes } from './memory.mjs';
import { runCommand, runError } from './run.mjs';

const MiB = 1024 * 1024;

// A /proc/<pid>/stat line: pid (comm) state ppid pgrp ... rss is field 24.
function statLine(pid, comm, pgrp, rssPages) {
  const fields = ['S', '1', String(pgrp), ...Array(18).fill('0'), String(rssPages)];
  return `${pid} (${comm}) ${fields.join(' ')}`;
}

function fakeProc(entries) {
  const root = mkdtempSync(path.join(os.tmpdir(), 'fake-proc-'));
  for (const [pid, text] of Object.entries(entries)) {
    mkdirSync(path.join(root, pid));
    writeFileSync(path.join(root, pid, 'stat'), text);
  }
  mkdirSync(path.join(root, 'self'));
  return root;
}

test('groupRssBytes sums the resident memory of every process in the group, and only that group', () => {
  const root = fakeProc({
    100: statLine(100, 'opencode', 100, 1000),
    101: statLine(101, 'a) b (c', 100, 24),
    200: statLine(200, 'node', 200, 999999),
    999: 'garbage',
  });
  assert.equal(groupRssBytes(100, { procRoot: root, pageSize: 4096 }), (1000 + 24) * 4096);
  assert.equal(groupRssBytes(300, { procRoot: root, pageSize: 4096 }), 0);
});

test('groupRssBytes returns null where there is no /proc, so the guard stays off', () => {
  assert.equal(groupRssBytes(1, { procRoot: path.join(os.tmpdir(), 'no-such-proc-dir') }), null);
});

test('resolveMemoryLimitBytes: 2048 MiB by default, a flag overrides it, 0 turns the guard off', () => {
  assert.equal(DEFAULT_MEMORY_LIMIT_MB, 2048);
  assert.equal(resolveMemoryLimitBytes(undefined), 2048 * MiB);
  assert.equal(resolveMemoryLimitBytes('3072'), 3072 * MiB);
  assert.equal(resolveMemoryLimitBytes('0'), null);
  assert.throws(() => resolveMemoryLimitBytes('lots'), /--memory-limit-mb/);
  assert.throws(() => resolveMemoryLimitBytes('-5'), /--memory-limit-mb/);
});

test('logOutOfBand appends one line to the target, and a target it cannot write is not an error', () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'oob-'));
  const target = path.join(dir, 'stdout');
  writeFileSync(target, '');
  logOutOfBand('first', { target, echo: () => {} });
  logOutOfBand('second', { target, echo: () => {} });
  assert.equal(readFileSync(target, 'utf8'), 'first\nsecond\n');
  assert.doesNotThrow(() => logOutOfBand('x', { target: path.join(dir, 'missing', 'fd'), echo: () => {} }));
});

test('runCommand keeps only the tail of a harness that writes more than maxOutputBytes', async () => {
  const script = 'process.stdout.write("x".repeat(3_000_000)); process.stdout.write("END"); process.stderr.write("e".repeat(500_000) + "TAIL")';
  const res = await runCommand(process.execPath, ['-e', script], { cwd: os.tmpdir(), timeoutMs: 20_000, maxOutputBytes: 1_000_000 });
  assert.equal(res.code, 0);
  assert.ok(res.stdout.length <= 1_000_000, `stdout kept ${res.stdout.length} bytes`);
  assert.ok(res.stdout.endsWith('END'));
  assert.ok(res.stderr.endsWith('TAIL'));
  assert.equal(res.outputTruncated, true);
});

test('runCommand kills a harness whose process group goes over the memory limit, and logs it out of band', async () => {
  const logs = [];
  let reads = 0;
  const started = Date.now();
  const res = await runCommand(process.execPath, ['-e', 'setTimeout(() => {}, 30_000)'], {
    cwd: os.tmpdir(), timeoutMs: 20_000, memoryLimitBytes: 2048 * MiB, sampleMs: 20, label: 'kei-proxy#3 with_skill run-1',
    readRss: () => (++reads < 3 ? 500 * MiB : 2600 * MiB), log: (line) => logs.push(line),
  });
  assert.ok(Date.now() - started < 10_000, 'killed promptly, not at the timeout');
  assert.equal(res.timedOut, false);
  assert.deepEqual(res.memoryExceeded, { rssBytes: 2600 * MiB, limitBytes: 2048 * MiB });
  assert.equal(logs.length, 1);
  assert.match(logs[0], /kei-proxy#3 with_skill run-1/);
  assert.match(logs[0], /2600 MiB/);
  assert.match(runError(res), /^memory: the harness used 2600 MiB, over the 2048 MiB limit$/);
});

test('runCommand does not sample memory without a limit', async () => {
  let reads = 0;
  const res = await runCommand(process.execPath, ['-e', 'setTimeout(() => {}, 100)'], {
    cwd: os.tmpdir(), timeoutMs: 60_000, sampleMs: 10, readRss: () => { reads++; return 1; } });
  assert.equal(res.code, 0);
  assert.equal(reads, 0);
  assert.equal(res.memoryExceeded, undefined);
});

test('on Linux, groupRssBytes reads a real process group from /proc, and the guard kills it', { skip: !process.platform.startsWith('linux') && 'no /proc here' }, async () => {
  const grow = 'const keep = []; setInterval(() => keep.push(Buffer.alloc(64 * 1024 * 1024, 1)), 50)';
  const logs = [];
  const res = await runCommand(process.execPath, ['-e', grow], {
    cwd: os.tmpdir(), timeoutMs: 30_000, memoryLimitBytes: 300 * MiB, sampleMs: 100, label: 'real', log: (l) => logs.push(l) });
  assert.ok(res.memoryExceeded, 'the real reader saw the group pass 300 MiB');
  assert.ok(res.memoryExceeded.rssBytes > 300 * MiB);
  assert.equal(res.timedOut, false);
  assert.equal(logs.length, 1);
});
