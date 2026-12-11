#!/usr/bin/env node
import { execFile } from 'node:child_process';
import { pathToFileURL } from 'node:url';
import { parseArgs, promisify } from 'node:util';

const execSsh = promisify(execFile);

// Recipients pull from the donor over their own connection. Only the small
// verified completion report travels back through the controller.
export function fleetOptions({ seed, file, sha256, jobs = '4', donorsPerTransfer = '1',
    timeout = '3600', atp = 'atp' }, recipients) {
  const seeds = Array.isArray(seed) ? seed : [seed];
  const host = /^(?:[A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9_][A-Za-z0-9_.-]*$/;
  if (![...seeds, ...recipients].every(h => typeof h === 'string' && host.test(h))) {
    throw new Error('use SSH host aliases or [user@]host names');
  }
  const names = [...seeds, ...recipients].map(h => {
    const at = h.lastIndexOf('@') + 1;
    return h.slice(at).toLowerCase();
  });
  if (!seeds.length || !recipients.length || new Set(names).size !== names.length) {
    throw new Error('specify at least one seed and one recipient, all on distinct hosts');
  }
  if (typeof file !== 'string' || !file.startsWith('/') || /[\x00-\x1f\x7f\\]/.test(file)
      || file.slice(1).split('/').some(part => !part || part === '.' || part === '..')) {
    throw new Error('--file must be an absolute POSIX path naming one regular file');
  }
  if (typeof sha256 !== 'string' || !/^[0-9a-fA-F]{64}$/.test(sha256)) {
    throw new Error('--sha256 requires the artifact’s 64 hexadecimal SHA-256 digits');
  }
  if (typeof atp !== 'string' || !atp || atp.startsWith('-') || /[\x00-\x1f\x7f]/.test(atp)) {
    throw new Error('--atp must name the ATP executable on the remote hosts');
  }
  function limit(input, max, label) {
    const n = Number(input);
    if (!/^[0-9]+$/.test(String(input)) || !Number.isSafeInteger(n) || n < 1 || n > max) {
      throw new Error(label + ' must be an integer between 1 and ' + max);
    }
    return n;
  }
  return { seed: seeds[0], seeds: [...seeds], file, directory: file.slice(0, file.lastIndexOf('/')) || '/',
    sha256: sha256.toLowerCase(), jobs: limit(jobs, 128, '--jobs'),
    donorsPerTransfer: limit(donorsPerTransfer, 1024, '--donors-per-transfer'),
    timeout: limit(timeout, 2147483, '--timeout'), atp, recipients };
}

export function pullCommand(config, donor) {
  const args = [config.atp, 'bond-pull', '--donors', Array.isArray(donor) ? donor.join(',') : donor,
    '--transport', 'ssh', '--listen', '127.0.0.1:0', '--remote-shell', 'posix',
    '--remote-atp', config.atp, '--expect-file-sha256', config.sha256,
    '--', config.file, config.directory];
  return args.map(word => "'" + word.replaceAll("'", "'\\''") + "'").join(' ');
}

function parseReport(output) {
  const report = JSON.parse(output);
  // JSON.parse keeps the last duplicate key. A contradictory receipt or a
  // forged pre-transfer rejection must not become successful by key order.
  const objects = [];
  let previous;
  for (const [token] of output.matchAll(/"(?:[^"\\]|\\.)*"|[{}\[\]:]/g)) {
    if (token === '{') objects.push(new Set());
    else if (token === '[') objects.push(null);
    else if (token === '}' || token === ']') objects.pop();
    else if (token === ':') {
      const key = JSON.parse(previous);
      const keys = objects.at(-1);
      if (keys.has(key)) throw new Error('duplicate JSON field in ATP report: ' + key);
      keys.add(key);
    }
    previous = token;
  }
  return report;
}

function consistentSuccess(report) {
  if (!report || typeof report !== 'object' || Array.isArray(report)) return false;
  return ['error', 'reason', 'receipt_error', 'cleanup_error', 'post_receive_error']
    .every(field => report[field] == null)
    && ['committed', 'sha_ok', 'merkle_ok']
      .every(field => !Object.hasOwn(report, field) || report[field] === true);
}

export function verifiedReceipt(output, donor, digest) {
  const report = parseReport(output);
  const receiver = report?.receiver;
  const expected = new Set(Array.isArray(donor) ? donor : [donor]);
  function allExpected(hosts) {
    return Array.isArray(hosts) && hosts.length === expected.size
      && new Set(hosts).size === expected.size && hosts.every(host => expected.has(host));
  }
  if (report?.event !== 'atp_bond_pull' || report.transport !== 'rq'
      || report.transport_preference !== 'ssh' || report.verified_file_sha256 !== digest
      || !consistentSuccess(report) || !consistentSuccess(receiver)
      || !expected.has(report.descriptor_host)
      || !allExpected(report.donor_hosts) || !Array.isArray(report.donors)
      || !allExpected(report.donors.map(leg => leg?.host))
      || !report.donors.every(leg => leg.ssh_tunnel?.live_forward_wired === true
        && leg.ssh_tunnel?.symbol_transport === 'control-stream')
      || receiver?.event !== 'atp_bond_receive'
      || receiver.transport !== 'rq' || receiver.committed !== true || receiver.files !== 1
      || receiver.enrolled_donors !== expected.size || typeof receiver.transfer_id !== 'string'
      || !/^[a-f0-9]{32}$/.test(receiver.transfer_id)
      || !Number.isSafeInteger(receiver.bytes_received) || receiver.bytes_received < 0) {
    throw new Error('receiver did not confirm a committed pull of the pinned artifact');
  }
  return { transfer_id: receiver.transfer_id, bytes_received: receiver.bytes_received };
}

// Each donor owns one upload slot. A host becomes available to donate only
// after its own process exits successfully and its receiver receipt validates.
export async function distribute(config, pull, emit, signal) {
  const available = [...(config.seeds ?? [config.seed])];
  const active = new Map();
  const retries = [];
  let next = 0, committed = 0, failed = 0;

  function finish(result) {
    emit({ event: 'atp_fleet_recipient', donor: result.donors[0], ...result });
    if (result.receipt) committed++;
    else failed++;
  }

  while (next < config.recipients.length || retries.length || active.size) {
    while (!signal?.aborted && active.size < config.jobs && available.length) {
      const waiting = config.recipients.length - next + retries.length;
      if (!waiting) break;
      const slots = Math.min(config.jobs - active.size, waiting);
      // One recipient's failed route can still work from a different host.
      const index = retries.findIndex(task => available.some(host => !task.excluded.has(host)));
      let task;
      if (index >= 0) {
        [task] = retries.splice(index, 1);
      } else if (next < config.recipients.length) {
        task = { recipient: config.recipients[next++], excluded: new Set() };
      } else {
        break;
      }
      const eligible = available.filter(host => !task.excluded.has(host));
      const width = Math.min(config.donorsPerTransfer ?? 1, Math.ceil(eligible.length / slots));
      const donors = eligible.slice(0, width);
      const reserved = new Set(donors);
      for (let i = available.length - 1; i >= 0; i--) {
        if (reserved.has(available[i])) available.splice(i, 1);
      }
      const donor = donors.length === 1 ? donors[0] : donors;
      const recipient = task.recipient;
      const job = Promise.resolve().then(() => pull(config, donor, recipient, signal))
        .then(output => verifiedReceipt(output, donor, config.sha256))
        .then(receipt => ({ task, donors, recipient, receipt }),
          error => ({ task, donors, recipient, error: String(error?.message || error),
            rejected: error instanceof PreflightFailure ? error.hosts : undefined }));
      active.set(recipient, job);
    }
    if (!active.size) break;
    const { task, rejected, ...result } = await Promise.race(active.values());
    active.delete(result.recipient);
    if (rejected) {
      for (const host of rejected) task.excluded.add(host);
      task.lastFailure = result;
      retries.push(task);
      emit({ event: 'atp_fleet_preflight_failed', ...result, failed_donor_hosts: rejected });
    } else {
      if (result.receipt) available.push(result.recipient);
      finish(result);
    }
    available.push(...result.donors);
  }
  for (const task of retries) finish(task.lastFailure);
  return { event: 'atp_fleet_complete', sha256: config.sha256, committed, failed,
    unstarted: config.recipients.slice(next) };
}

const help = 'Usage: fleet-seed.mjs --seed HOST [--seed HOST ...] --file /srv/artifact --sha256 HEX [--jobs N] [--donors-per-transfer N] [--timeout SECONDS] [--atp PATH] RECIPIENT...';

class PreflightFailure extends Error {
  constructor(message, hosts) {
    super(message);
    this.hosts = hosts;
  }
}

function rejectedPreflightDonors(error, config, donor, signal) {
  // A disconnect or timeout can follow publication. Only the engine's
  // complete exit-1 record identifies an attempt that never opened a receiver.
  if (error.code !== 1 || error.signal || error.killed || signal?.aborted) return;
  let report;
  try { report = parseReport(error.stdout); } catch { return; }
  const hosts = Array.isArray(donor) ? donor : [donor];
  if (report?.event !== 'atp_bond_pull_preflight_failed' || report.phase !== 'reference_preflight'
      || report.receiver_started !== false || report.source !== config.file
      || report.expected_file_sha256 !== config.sha256 || !Array.isArray(report.donor_hosts)
      || report.donor_hosts.length !== hosts.length || !hosts.every((h, i) => report.donor_hosts[i] === h)
      || !Array.isArray(report.failed_donor_hosts) || !report.failed_donor_hosts.length
      || !report.failed_donor_hosts.every(h => hosts.includes(h))
      || new Set(report.failed_donor_hosts).size !== report.failed_donor_hosts.length) return;
  return report.failed_donor_hosts;
}

async function runPull(config, donor, recipient, signal) {
  // Each donor contributes a route report, SSH diagnostics and receiver ingress stats.
  const maxBuffer = (1 << 20) + 16384 * (Array.isArray(donor) ? donor.length : 1);
  try {
    const { stdout } = await execSsh('ssh', [
      '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
      '-o', 'ForwardAgent=no', '-o', 'ClearAllForwardings=yes', '-o', 'ControlMaster=no',
      '-o', 'ControlPath=none', '-o', 'ConnectTimeout=15', '--', recipient,
      pullCommand(config, donor),
    ], { signal, timeout: config.timeout * 1000, killSignal: 'SIGKILL', maxBuffer });
    return stdout;
  } catch (error) {
    const detail = String(error.stderr || '').trim().slice(-2048);
    const message = 'SSH pull failed (' + (error.signal || error.code || error.name) + ')'
      + (detail ? ': ' + detail : '');
    const rejected = rejectedPreflightDonors(error, config, donor, signal);
    if (rejected) throw new PreflightFailure(message, rejected);
    throw new Error(message);
  }
}

async function main() {
  const { values, positionals } = parseArgs({ allowPositionals: true, options: {
    seed: { type: 'string', multiple: true }, file: { type: 'string' }, sha256: { type: 'string' },
    'donors-per-transfer': { type: 'string' },
    jobs: { type: 'string' }, timeout: { type: 'string' }, atp: { type: 'string' },
    help: { type: 'boolean', short: 'h' },
  } });
  if (values.help) { console.log(help); return; }
  const config = fleetOptions({ ...values, donorsPerTransfer: values['donors-per-transfer'] }, positionals);
  const controller = new AbortController();
  const interrupt = () => controller.abort();
  process.once('SIGINT', interrupt);
  process.once('SIGTERM', interrupt);
  try {
    const print = row => console.log(JSON.stringify(row));
    const result = await distribute(config, runPull, print, controller.signal);
    print(result);
    if (result.failed || result.unstarted.length || controller.signal.aborted) process.exitCode = 1;
  } finally {
    process.off('SIGINT', interrupt);
    process.off('SIGTERM', interrupt);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(error => { console.error(error.message); process.exitCode = 2; });
}
