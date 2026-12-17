// Memory guard for harness runs. In CI one eval job runs in one runner
// container; a harness run (opencode and its subprocesses) that keeps growing
// takes the container, and on a shared node the node, down with it: GitHub
// then reports only "the runner lost communication" and every other case of
// the shard is lost. The guard ends just that run, as a harness error, and
// says why where the log survives the container: its PID 1's stdout.
import fs from 'node:fs';
import path from 'node:path';

export const DEFAULT_MEMORY_LIMIT_MB = 2048;
const MiB = 1024 * 1024;

// --memory-limit-mb: MiB of resident memory one harness run's process group
// may use. 0 turns the guard off.
export function resolveMemoryLimitBytes(flag) {
  if (flag === undefined || flag === null) return DEFAULT_MEMORY_LIMIT_MB * MiB;
  const mb = Number(flag);
  if (!Number.isInteger(mb) || mb < 0) throw new Error(`--memory-limit-mb must be a whole number of MiB (0 = off), got ${flag}`);
  return mb === 0 ? null : mb * MiB;
}

// The resident memory of every process in process group pgid, from
// /proc/<pid>/stat (field 5 is the group, field 24 the RSS in pages). null
// where there is no /proc (macOS), so the guard is off there.
export function groupRssBytes(pgid, { procRoot = '/proc', pageSize = 4096 } = {}) {
  let names;
  try {
    names = fs.readdirSync(procRoot);
  } catch {
    return null;
  }
  let pages = 0;
  for (const name of names) {
    if (!/^\d+$/.test(name)) continue;
    let stat;
    try {
      stat = fs.readFileSync(path.join(procRoot, name, 'stat'), 'utf8');
    } catch {
      continue; // exited while we read
    }
    // comm is in parentheses and may contain anything: split after the last ')'.
    const rest = stat.slice(stat.lastIndexOf(')') + 2).split(' ');
    if (rest.length < 22) continue;
    // rest[0] is field 3 (state), so field n is rest[n - 3].
    if (Number(rest[2]) !== pgid) continue;
    pages += Number(rest[21]) || 0;
  }
  return pages * pageSize;
}

// One line to the container's main stdout, which the cluster's log shipper
// keeps even when the runner is killed and the job log is lost. Also echoed
// to this process's stderr for the job log. Never throws.
export function logOutOfBand(line, { target = '/proc/1/fd/1', echo = (l) => console.error(l) } = {}) {
  echo(line);
  try {
    fs.appendFileSync(target, `${line}\n`);
  } catch {
    // not in a container, or PID 1's stdout is not ours to write
  }
}
