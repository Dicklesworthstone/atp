#!/usr/bin/env node
import { execFile } from 'node:child_process';
import { pathToFileURL } from 'node:url';
import { parseArgs, promisify } from 'node:util';

const execSsh = promisify(execFile);

// Recipients pull from the donor over their own connection. Only the small
// verified completion report travels back through the controller.
export function fleetOptions({ seed, file, sha256, jobs = '4', timeout = '3600', atp = 'atp' }, recipients) {
  const host = /^(?:[A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9_][A-Za-z0-9_.-]*$/;
  if (![seed, ...recipients].every(h => typeof h === 'string' && host.test(h))) {
    throw new Error('use SSH host aliases or [user@]host names');
  }
  const names = [seed, ...recipients].map(h => {
    const at = h.lastIndexOf('@') + 1;
    return h.slice(at).toLowerCase();
  });
  if (!recipients.length || new Set(names).size !== names.length) {
    throw new Error('specify a seed and at least one distinct recipient');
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
  return { seed, file, directory: file.slice(0, file.lastIndexOf('/')) || '/',
    sha256: sha256.toLowerCase(), jobs: limit(jobs, 128, '--jobs'),
    timeout: limit(timeout, 2147483, '--timeout'), atp, recipients };
}

export function pullCommand(config, donor) {
  const args = [config.atp, 'bond-pull', '--donors', donor,
    '--transport', 'ssh', '--listen', '127.0.0.1:0', '--remote-shell', 'posix',
    '--remote-atp', config.atp, '--expect-file-sha256', config.sha256,
    '--', config.file, config.directory];
  return args.map(word => "'" + word.replaceAll("'", "'\\''") + "'").join(' ');
}

export function verifiedReceipt(output, donor, digest) {
  const report = JSON.parse(output);
  const receiver = report?.receiver;
  if (report?.event !== 'atp_bond_pull' || report.transport !== 'rq'
      || report.transport_preference !== 'ssh' || report.verified_file_sha256 !== digest
      || report.error != null || report.descriptor_host !== donor
      || !Array.isArray(report.donor_hosts) || report.donor_hosts.length !== 1
      || report.donor_hosts[0] !== donor || !Array.isArray(report.donors)
      || report.donors.length !== 1 || report.donors[0]?.host !== donor
      || report.donors[0].ssh_tunnel?.live_forward_wired !== true
      || report.donors[0].ssh_tunnel?.symbol_transport !== 'control-stream'
      || receiver?.event !== 'atp_bond_receive'
      || receiver.transport !== 'rq' || receiver.committed !== true || receiver.files !== 1
      || receiver.enrolled_donors !== 1 || typeof receiver.transfer_id !== 'string'
      || !/^[a-f0-9]{32}$/.test(receiver.transfer_id)
      || !Number.isSafeInteger(receiver.bytes_received) || receiver.bytes_received < 0) {
    throw new Error('receiver did not confirm a committed pull of the pinned artifact');
  }
  return { transfer_id: receiver.transfer_id, bytes_received: receiver.bytes_received };
}

// Each donor owns one upload slot. A host becomes available to donate only
// after its own process exits successfully and its receiver receipt validates.
export async function distribute(config, pull, emit, signal) {
  const available = [config.seed];
  const active = new Map();
  let next = 0, committed = 0, failed = 0;
  while (next < config.recipients.length || active.size) {
    while (!signal?.aborted && next < config.recipients.length
        && active.size < config.jobs && available.length) {
      const recipient = config.recipients[next++];
      const donor = available.shift();
      const job = Promise.resolve().then(() => pull(config, donor, recipient, signal))
        .then(output => verifiedReceipt(output, donor, config.sha256))
        .then(receipt => ({ donor, recipient, receipt }),
          error => ({ donor, recipient, error: String(error.message || error) }));
      active.set(recipient, job);
    }
    if (!active.size) break;
    const result = await Promise.race(active.values());
    active.delete(result.recipient);
    if (result.receipt) {
      available.push(result.recipient);
      committed++;
    } else {
      failed++;
    }
    available.push(result.donor);
    emit({ event: 'atp_fleet_recipient', ...result });
  }
  return { event: 'atp_fleet_complete', sha256: config.sha256, committed, failed,
    unstarted: config.recipients.slice(next) };
}

const help = 'Usage: fleet-seed.mjs --seed HOST --file /srv/artifact --sha256 HEX [--jobs N] [--timeout SECONDS] [--atp PATH] RECIPIENT...';

async function runPull(config, donor, recipient, signal) {
  try {
    const { stdout } = await execSsh('ssh', [
      '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
      '-o', 'ForwardAgent=no', '-o', 'ClearAllForwardings=yes', '-o', 'ControlMaster=no',
      '-o', 'ControlPath=none', '-o', 'ConnectTimeout=15', '--', recipient,
      pullCommand(config, donor),
    ], { signal, timeout: config.timeout * 1000, killSignal: 'SIGKILL', maxBuffer: 1 << 20 });
    return stdout;
  } catch (error) {
    // A late SSH exit may follow publication. Neither retry nor promote a
    // recipient without a successful command and a verified local outcome.
    const detail = String(error.stderr || '').trim().slice(-2048);
    throw new Error('SSH pull failed (' + (error.signal || error.code || error.name) + ')'
      + (detail ? ': ' + detail : ''));
  }
}

async function main() {
  const { values, positionals } = parseArgs({ allowPositionals: true, options: {
    seed: { type: 'string' }, file: { type: 'string' }, sha256: { type: 'string' },
    jobs: { type: 'string' }, timeout: { type: 'string' }, atp: { type: 'string' },
    help: { type: 'boolean', short: 'h' },
  } });
  if (values.help) { console.log(help); return; }
  const config = fleetOptions(values, positionals);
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
