#!/usr/bin/env node
import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';

// A detached supervisor remains the process-group leader until it has stopped
// SSH and its ProxyCommand descendants. Node reaps children before emitting
// their exit event: signaling -ssh.pid there could target a recycled group.
// Only this still-running owner signals its own group, including on success.
function superviseSsh() {
  const { spawn } = require('node:child_process');
  const { command, args, timeout } = JSON.parse(process.argv[1]);
  let stopping = false;
  let timer;
  const report = result => {
    if (process.connected) {
      try { process.send(result, () => {}); } catch { /* The controller stopped. */ }
    }
  };
  const stop = () => {
    if (stopping) return;
    stopping = true;
    clearTimeout(timer);
    // Keep the group identity reserved throughout the grace period. The final
    // signal retires this owner as well as descendants that ignored SIGTERM.
    setTimeout(() => process.kill(-process.pid, 'SIGKILL'), 250);
    process.kill(-process.pid, 'SIGTERM');
  };
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    process.on(signal, () => {
      if (!stopping) report({ type: 'signal', signal });
      stop();
    });
  }
  process.on('disconnect', stop);
  process.on('message', message => { if (message === 'stop') stop(); });
  timer = setTimeout(() => { report({ type: 'timeout' }); stop(); }, timeout);
  try {
    const child = spawn(command, args, { stdio: ['inherit', 'inherit', 'inherit'] });
    child.on('error', error => {
      report({ type: 'error', code: error.code, message: error.message });
      stop();
    });
    child.on('exit', (code, signal) => { report({ type: 'exit', code, signal }); stop(); });
  } catch (error) {
    report({ type: 'error', code: error.code, message: error.message });
    stop();
  }
}

function execSsh(command, args, { signal, timeout, maxBuffer = 1 << 20, input = '' }) {
  if (process.platform === 'win32') {
    return Promise.reject(new Error('fleet-seed requires a POSIX controller for SSH process-group cleanup'));
  }
  return new Promise((resolve, reject) => {
    let outcome, failure, timer, drainTimer, supervisor;
    let finished = false;
    let stopSent = false;
    const output = { stdout: [], stderr: [] };
    const size = { stdout: 0, stderr: 0 };
    const error = (message, code, killed = false, childSignal = null) =>
      Object.assign(new Error(message), { code, killed, signal: childSignal });
    const stop = reason => {
      failure ??= reason;
      if (!stopSent && supervisor?.connected) {
        stopSent = true;
        try { supervisor.send('stop', () => {}); } catch { /* Already retiring. */ }
      }
    };
    const abort = () => stop(error('SSH command cancelled', 'ABORT_ERR', true));
    const finish = (code, childSignal) => {
      if (finished) return;
      finished = true;
      clearTimeout(timer);
      clearTimeout(drainTimer);
      signal?.removeEventListener('abort', abort);
      const stdout = Buffer.concat(output.stdout, size.stdout).toString('utf8');
      const stderr = Buffer.concat(output.stderr, size.stderr).toString('utf8');
      if (!failure && (!outcome || childSignal !== 'SIGKILL')) {
        failure = error('SSH supervisor exited before completing process-group cleanup', code, true, childSignal);
      }
      if (!failure && (outcome.code !== 0 || outcome.signal)) {
        failure = error(outcome.signal ? 'SSH command stopped by ' + outcome.signal
          : 'SSH command exited with status ' + outcome.code, outcome.code, false, outcome.signal);
      }
      if (failure) reject(Object.assign(failure, { stdout, stderr }));
      else resolve({ stdout, stderr });
    };
    if (signal?.aborted) {
      abort();
      finish();
      return;
    }
    try {
      supervisor = spawn(process.execPath, ['--input-type=commonjs', '-e',
        '(' + superviseSsh.toString() + ')()', JSON.stringify({ command, args, timeout })], {
        detached: true, stdio: ['pipe', 'pipe', 'pipe', 'ipc'],
      });
    } catch (cause) {
      failure = cause;
      finish();
      return;
    }
    for (const stream of ['stdout', 'stderr']) {
      supervisor[stream].on('data', chunk => {
        const remaining = maxBuffer - size[stream];
        if (remaining > 0) {
          const kept = chunk.subarray(0, remaining);
          output[stream].push(kept);
          size[stream] += kept.length;
        }
        if (chunk.length > remaining) {
          stop(error('SSH ' + stream + ' exceeded ' + maxBuffer + ' bytes', 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER', true));
        }
      });
    }
    supervisor.on('message', message => {
      if (message?.type === 'exit') {
        outcome ??= message;
        clearTimeout(timer);
      }
      else if (message?.type === 'timeout') {
        stop(error('SSH command timed out after ' + timeout / 1000 + ' seconds', 'ETIMEDOUT', true));
      } else if (message?.type === 'error') {
        stop(error('Cannot start SSH: ' + message.message, message.code));
      } else if (message?.type === 'signal') {
        stop(error('SSH supervisor interrupted by ' + message.signal, null, true, message.signal));
      }
    });
    supervisor.on('error', cause => { failure ??= cause; finish(); });
    supervisor.on('exit', (code, childSignal) => {
      // A process that deliberately escaped the group must not keep our output
      // pipes (and the fleet controller) open indefinitely after owner exit.
      drainTimer = setTimeout(() => {
        failure ??= error('SSH output did not close after process-group cleanup', null, true);
        supervisor.stdout.destroy();
        supervisor.stderr.destroy();
        finish(code, childSignal);
      }, 1000);
    });
    supervisor.on('close', finish);
    signal?.addEventListener('abort', abort, { once: true });
    // Probe authentication is passed on stdin, never in argv or environment.
    // A peer can reject/exit before reading it; EPIPE is not a transfer result.
    supervisor.stdin.on('error', cause => {
      if (!['EPIPE', 'ERR_STREAM_DESTROYED'].includes(cause.code)) {
        stop(error('Cannot write SSH input: ' + cause.message, cause.code, true));
      }
    });
    supervisor.stdin.end(input);
    timer = setTimeout(() => {
      stop(error('SSH command timed out after ' + timeout / 1000 + ' seconds', 'ETIMEDOUT', true));
    }, timeout);
  });
}

// Recipients pull from the donor over their own connection. Only the small
// verified completion report travels back through the controller.
export function fleetOptions({ seed, file, sha256, jobs = '4', donorsPerTransfer = '1',
    timeout = '3600', atp = 'atp', resume = false }, recipients) {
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
  if (typeof resume !== 'boolean') throw new Error('--resume must be a boolean');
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
    timeout: limit(timeout, 2147483, '--timeout'), atp, resume, recipients };
}

const shellQuote = word => "'" + word.replaceAll("'", "'\\''") + "'";

export function pullCommand(config, donor) {
  const args = [config.atp, 'bond-pull', '--donors', Array.isArray(donor) ? donor.join(',') : donor,
    '--transport', 'ssh', '--listen', '127.0.0.1:0', '--remote-shell', 'posix',
    '--remote-atp', config.atp, '--expect-file-sha256', config.sha256,
    '--', config.file, config.directory];
  return args.map(shellQuote).join(' ');
}

// Shell tests cannot distinguish a missing path from an inspection failure.
// Resume requires Python on the recipient to preserve that distinction, then
// replaces the probe process with ATP to hash the current file read-only.
export function probeCommand(config) {
  const script = [
    'import errno, json, os, stat, sys',
    'source, executable, digest = sys.argv[1:]',
    'try:',
    '    entry = os.lstat(source)',
    'except OSError as error:',
    '    if error.errno != errno.ENOENT:',
    '        raise',
    '    print(json.dumps({"event": "atp_fleet_missing", "source": source, "expected_file_sha256": digest, "missing": True}))',
    '    sys.exit(0)',
    'if not stat.S_ISREG(entry.st_mode):',
    '    sys.exit("resume requires a regular file or a missing path; refusing " + source)',
    'os.execvp(executable, [executable, "__bond-descriptor", "--rq-auth-key-stdin", "--", source])',
  ].join('\n');
  return ['python3', '-c', script, config.file, config.atp, config.sha256].map(shellQuote).join(' ');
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

export function inspectedArtifact(output, config) {
  const report = parseReport(output);
  if (!consistentSuccess(report)) throw new Error('recipient inspection contains conflicting evidence');
  if (report.event === 'atp_fleet_missing') {
    if (report.source !== config.file || report.expected_file_sha256 !== config.sha256
        || report.missing !== true || Object.keys(report).some(key =>
          !['event', 'source', 'expected_file_sha256', 'missing'].includes(key))) {
      throw new Error('recipient did not confirm the exact artifact path is absent');
    }
    return { state: 'absent' };
  }
  const entry = report.entries?.[0], metadata = report.metadata;
  const name = config.file.slice(config.file.lastIndexOf('/') + 1);
  const hex = (value, length) => typeof value === 'string'
    && value.length === length && /^[0-9a-f]+$/.test(value);
  if (['event', 'missing', 'receiver', 'receipt', 'committed'].some(field => Object.hasOwn(report, field))
      || report.is_directory !== false || report.root_name !== name
      || !Array.isArray(report.entries) || report.entries.length !== 1
      || !entry || typeof entry !== 'object' || Array.isArray(entry)
      || entry.index !== 0 || entry.rel_path !== name || entry.sha256_hex !== config.sha256
      || !Number.isSafeInteger(report.total_bytes) || report.total_bytes < 0
      || entry.size !== report.total_bytes || !consistentSuccess(entry)
      || !consistentSuccess(metadata) || metadata.version !== 1
      || !hex(metadata.commitment_hex, 64) || !Array.isArray(metadata.entries)
      || metadata.entries.length !== 0 || metadata.directories != null
      || !hex(report.transfer_id, 32) || !hex(report.merkle_root_hex, 64)
      || !Number.isSafeInteger(report.symbol_size) || report.symbol_size < 1 || report.symbol_size > 65535
      || !Number.isSafeInteger(report.max_block_size) || report.max_block_size < 1
      || typeof report.auth_key_id !== 'string' || !/^rq-auth-sha256:[0-9a-f]{16}$/.test(report.auth_key_id)) {
    throw new Error('recipient does not hold the pinned regular file with the requested name');
  }
  return { state: 'already_present', verification: {
    file_sha256: entry.sha256_hex, bytes: entry.size, transfer_id: report.transfer_id,
  } };
}

async function reconcile(config, probe, emit, signal) {
  const active = new Map(), verified = [], missing = new Set();
  let next = 0, failed = 0;
  while (next < config.recipients.length || active.size) {
    while (!signal?.aborted && next < config.recipients.length && active.size < config.jobs) {
      const recipient = config.recipients[next++];
      active.set(recipient, Promise.resolve().then(() => probe(config, recipient, signal))
        .then(output => inspectedArtifact(output, config))
        .then(result => ({ recipient, ...result }),
          error => ({ recipient, error: String(error?.message || error) })));
    }
    if (!active.size) break;
    const { state, ...result } = await Promise.race(active.values());
    active.delete(result.recipient);
    if (state === 'absent') {
      missing.add(result.recipient);
    } else {
      if (state === 'already_present') verified.push(result.recipient);
      else failed++;
      emit({ event: 'atp_fleet_recipient', stage: 'inspect', status: state ?? 'failed', ...result });
    }
  }
  return { verified, failed, pending: config.recipients.filter(host => missing.has(host)),
    uninspected: config.recipients.slice(next) };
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
// after its own process exits successfully and its receiver receipt validates,
// or a resume inspection verifies the pinned artifact already on that host.
export async function distribute(config, pull, emit, signal, probe = runProbe) {
  const available = [...(config.seeds ?? [config.seed])];
  const active = new Map();
  const retries = [];
  let next = 0, committed = 0, failed = 0, alreadyPresent = 0;
  let recipients = config.recipients, uninspected = [];
  if (config.resume) {
    const inspected = await reconcile(config, probe, emit, signal);
    available.push(...inspected.verified);
    alreadyPresent = inspected.verified.length;
    failed = inspected.failed;
    recipients = inspected.pending;
    uninspected = inspected.uninspected;
  }

  function finish(result) {
    emit({ event: 'atp_fleet_recipient', donor: result.donors[0], ...result });
    if (result.receipt) committed++;
    else failed++;
  }

  while (next < recipients.length || retries.length || active.size) {
    while (!signal?.aborted && active.size < config.jobs && available.length) {
      const waiting = recipients.length - next + retries.length;
      if (!waiting) break;
      const slots = Math.min(config.jobs - active.size, waiting);
      // One recipient's failed route can still work from a different host.
      const index = retries.findIndex(task => available.some(host => !task.excluded.has(host)));
      let task;
      if (index >= 0) {
        [task] = retries.splice(index, 1);
      } else if (next < recipients.length) {
        task = { recipient: recipients[next++], excluded: new Set() };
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
  const unstarted = new Set([...recipients.slice(next), ...uninspected]);
  return { event: 'atp_fleet_complete', sha256: config.sha256, committed, failed,
    already_present: alreadyPresent, unstarted: config.recipients.filter(host => unstarted.has(host)) };
}

const help = 'Usage: fleet-seed.mjs --seed HOST [--seed HOST ...] --file /srv/artifact --sha256 HEX [--resume] [--jobs N] [--donors-per-transfer N] [--timeout SECONDS] [--atp PATH] RECIPIENT...\n\n--resume inspects recipients using Python 3 and ATP before transferring. Matching regular files are reused; only missing paths are sent. Conflicts or failed inspections are left untouched. Requires exclusive access to artifact paths. The controller requires POSIX and Node.js 20+.';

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
      || report.receiver != null || report.receipt != null
      || (Object.hasOwn(report, 'committed') && report.committed !== false)
      || ['sha_ok', 'merkle_ok', 'verified_file_sha256'].some(field => Object.hasOwn(report, field))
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
    ], { signal, timeout: config.timeout * 1000, maxBuffer });
    return stdout;
  } catch (error) {
    const detail = String(error.stderr || '').trim().slice(-2048);
    const message = 'SSH pull failed: ' + error.message
      + (detail ? ': ' + detail : '');
    const rejected = rejectedPreflightDonors(error, config, donor, signal);
    if (rejected) throw new PreflightFailure(message, rejected);
    throw new Error(message);
  }
}

async function runProbe(config, recipient, signal) {
  try {
    const { stdout } = await execSsh('ssh', [
      '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
      '-o', 'ForwardAgent=no', '-o', 'ClearAllForwardings=yes', '-o', 'ControlMaster=no',
      '-o', 'ControlPath=none', '-o', 'ConnectTimeout=15', '--', recipient,
      probeCommand(config),
    ], { signal, timeout: config.timeout * 1000, maxBuffer: 1 << 20,
      input: randomBytes(32).toString('hex') + '\n' });
    return stdout;
  } catch (error) {
    const detail = String(error.stderr || '').trim().slice(-2048);
    throw new Error('SSH inspection failed (' + (error.signal || error.code || error.name) + ')'
      + (detail ? ': ' + detail : '') + '; --resume requires Python 3 and a matching ATP source build on each recipient');
  }
}

async function main() {
  const { values, positionals } = parseArgs({ allowPositionals: true, options: {
    seed: { type: 'string', multiple: true }, file: { type: 'string' }, sha256: { type: 'string' },
    'donors-per-transfer': { type: 'string' },
    resume: { type: 'boolean' },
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
