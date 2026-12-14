#!/usr/bin/env node
import { spawn } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { isIPv4 } from 'node:net';
import { readFile, realpath, stat } from 'node:fs/promises';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';
import { bootstrapCommand, checksumPath, parseMaxBytes, parseReport, prepareSnapshot, readChecksums, removeSnapshot,
  verifiedBootstrapReceipt } from './fleet-bootstrap.mjs';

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

function execSsh(command, args, { signal, timeout, maxBuffer = 1 << 20, input = '', env }) {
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
        detached: true, stdio: ['pipe', 'pipe', 'pipe', 'ipc'], env,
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
    minDonors, bwlimit, maxBytes, timeout = '3600', atp = 'atp', resume = false, source, localAtp,
    inventory = false, discover = false, controllerOnly = false, sourceFallbackAfter, sourceBwlimit,
    uploadsPerDonor = '1', allowUdp = [] }, recipients) {
  if (typeof inventory !== 'boolean' || typeof discover !== 'boolean' || (inventory && discover)) {
    throw new Error('choose either --inventory or --discover');
  }
  if (typeof controllerOnly !== 'boolean' || (controllerOnly && (source === undefined
      || seed !== undefined || discover || inventory || resume || minDonors !== undefined
      || bwlimit !== undefined || Number(donorsPerTransfer) !== 1 || Number(uploadsPerDonor) !== 1
      || !Array.isArray(allowUdp) || allowUdp.length))) {
    throw new Error('--controller-only requires --source and a host list without discovery, seeds or peer options');
  }
  if (seed === undefined && source !== undefined && !inventory && !controllerOnly) discover = true;
  if (sourceFallbackAfter !== undefined && (!discover || !source || minDonors !== undefined)) {
    throw new Error('--source-fallback-after requires automatic --source without --seed, --min-donors or --controller-only');
  }
  const scan = inventory || discover || controllerOnly;
  if (scan && (seed !== undefined || (inventory && source !== undefined) || resume || !recipients.length)) {
    throw new Error('list distinct hosts without --seed or --resume. --inventory cannot use --source');
  }
  const seeds = scan ? [] : Array.isArray(seed) ? seed : [seed];
  const host = /^(?:[A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9_][A-Za-z0-9_.-]*$/;
  if (![...seeds, ...recipients].every(h => typeof h === 'string' && host.test(h))) {
    throw new Error('use SSH host aliases or [user@]host names');
  }
  const names = [...seeds, ...recipients].map(h => {
    const at = h.lastIndexOf('@') + 1;
    return h.slice(at).toLowerCase();
  });
  if ((!scan && !seeds.length) || (!recipients.length && source === undefined) || new Set(names).size !== names.length) {
    throw new Error('specify distinct seed and recipient hosts; recipients may be omitted only with --source');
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
  if (source !== undefined && (typeof source !== 'string' || !source || /[\x00-\x1f\x7f]/.test(source))) {
    throw new Error('--source must name a local regular file');
  }
  if (localAtp !== undefined && (source === undefined || typeof localAtp !== 'string' || !localAtp
      || localAtp.startsWith('-') || /[\x00-\x1f\x7f]/.test(localAtp))) {
    throw new Error('--local-atp requires --source and must name the local ATP executable');
  }
  if (sourceBwlimit !== undefined && source === undefined) {
    throw new Error('--source-bwlimit requires --source or --source-dir');
  }
  if (typeof resume !== 'boolean') throw new Error('--resume must be a boolean');
  // An SSH host alias is not a grant to bind a public or wildcard listener.
  // Only the exact recipient listed here may probe UDP on the named interface.
  const udpReceivers = new Map();
  for (const route of Array.isArray(allowUdp) ? allowUdp : [allowUdp]) {
    const [host, ip, extra] = typeof route === 'string' ? route.split('=') : [];
    if (inventory || extra !== undefined || !recipients.includes(host) || udpReceivers.has(host)
        || !ip || !isIPv4(ip) || !usableReceiver(ip)) {
      throw new Error('--allow-udp requires one RECIPIENT=IPv4 mapping per selected UDP receiver');
    }
    udpReceivers.set(host, ip);
  }
  function limit(input, max, label) {
    const n = Number(input);
    if (!/^[0-9]+$/.test(String(input)) || !Number.isSafeInteger(n) || n < 1 || n > max) {
      throw new Error(label + ' must be an integer between 1 and ' + max);
    }
    return n;
  }
  const width = limit(donorsPerTransfer, 1024, '--donors-per-transfer');
  const parallel = limit(uploadsPerDonor, 128, '--uploads-per-donor');
  const concurrency = limit(jobs, 128, '--jobs');
  const minimum = minDonors === undefined ? undefined : limit(minDonors, width, '--min-donors');
  const sourceCandidates = controllerOnly || sourceFallbackAfter !== undefined ? recipients.length
    : discover ? (minimum ?? 1) : seeds.length;
  const sourceUploadSlots = Math.max(1, Math.min(concurrency, sourceCandidates));
  const sourceCap = sourceBwlimit === undefined ? undefined
    : limit(sourceBwlimit, Number.MAX_SAFE_INTEGER, '--source-bwlimit');
  if (sourceCap !== undefined && sourceCap < sourceUploadSlots) {
    throw new Error('--source-bwlimit must allow at least one byte per second per source upload slot');
  }
  const cap = bwlimit === undefined ? undefined : limit(bwlimit, Number.MAX_SAFE_INTEGER, '--bwlimit');
  if (cap !== undefined && cap < parallel) {
    throw new Error('--bwlimit must allow at least one byte per second per donor upload slot');
  }
  return { seed: seeds[0], seeds: [...seeds], file, directory: file.slice(0, file.lastIndexOf('/')) || '/',
    sha256: sha256.toLowerCase(), jobs: concurrency,
    donorsPerTransfer: width, udpReceivers,
    minDonors: minimum, sourceBwlimit: sourceCap, sourceUploadSlots,
    bwlimit: cap, uploadsPerDonor: parallel,
    sourceFallbackAfter: sourceFallbackAfter === undefined ? undefined
      : limit(sourceFallbackAfter, 1024, '--source-fallback-after'),
    maxBytes: parseMaxBytes(maxBytes),
    timeout: limit(timeout, 2147483, '--timeout'), atp, resume, source, inventory, discover, controllerOnly,
    localAtp: localAtp ?? 'atp', recipients };
}

const shellQuote = word => "'" + word.replaceAll("'", "'\\''") + "'";

function usableReceiver(ip) {
  const first = Number(ip.split('.')[0]);
  return first > 0 && first !== 127 && first < 224;
}

// A bonded regular file has one unsplit descriptor entry. The pinned codec
// addresses 256 blocks per entry and up to 56,403 source symbols per block.
// Use the smallest viable block once the actual byte count is known. Before
// the first verified observation, cover the caller's budget up to that limit.
const maxBlock = 56_403 * 1400;
const maxBondedBytes = 256 * maxBlock;

export function pullCommand(config, donor, recipient) {
  const address = config.udpReceivers?.get(recipient);
  const budget = parseMaxBytes(config.maxBytes);
  const bytes = config.artifactBytes ?? Math.min(maxBondedBytes, budget);
  if (!Number.isSafeInteger(bytes) || bytes < 0 || bytes > budget || bytes > maxBondedBytes) {
    throw new Error('artifact exceeds the bonded file limit of ' + Math.min(maxBondedBytes, budget) + ' bytes');
  }
  const block = Math.max(512 * 1024, Math.ceil(bytes / 256));
  const args = [config.atp, 'bond-pull', '--donors', Array.isArray(donor) ? donor.join(',') : donor,
    '--transport', address ? 'auto' : 'ssh', '--listen', (address ?? '127.0.0.1') + ':0', '--remote-shell', 'posix',
    '--remote-atp', config.atp, '--expect-file-sha256', config.sha256,
    '--max-bytes', String(budget), '--symbol-size', '1400', '--max-block-size', String(block)];
  if (config.minDonors !== undefined) args.push('--min-donors', String(config.minDonors));
  // Reserve a fixed share per concurrent pull. This keeps the aggregate
  // encoded-byte rate bounded even when independent receivers start together.
  if (config.bwlimit !== undefined) {
    args.push('--bwlimit', String(Math.floor(config.bwlimit / (config.uploadsPerDonor ?? 1))));
  }
  args.push('--', config.file, config.directory);
  return args.map(shellQuote).join(' ');
}

// Shell tests cannot distinguish a missing path from an inspection failure.
// Resume requires Python on the recipient to preserve that distinction, then
// replaces the probe process with ATP to hash the current file read-only.
export function probeCommand(config) {
  const script = [
    'import errno, hashlib, json, os, stat, sys',
    'source, executable, digest, max_bytes = sys.argv[1:5]',
    'root = sys.argv[5] if len(sys.argv) > 5 else ""',
    'parent_fd = None',
    'try:',
    '    if root:',
    '        prefix = root.rstrip("/") + "/"',
    '        if not source.startswith(prefix):',
    '            raise ValueError("artifact must be inside the release directory")',
    '        parts = source[len(prefix):].split("/")',
    '        if any(part in ("", ".", "..") for part in parts):',
    '            raise ValueError("invalid release artifact path")',
    '        flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW',
    '        parent_fd = os.open(root, flags)',
    '        for part in parts[:-1]:',
    '            child_fd = os.open(part, flags, dir_fd=parent_fd)',
    '            os.close(parent_fd)',
    '            parent_fd = child_fd',
    '        entry = os.stat(parts[-1], dir_fd=parent_fd, follow_symlinks=False)',
    '    else:',
    '        entry = os.lstat(source)',
    'except OSError as error:',
    '    if error.errno != errno.ENOENT:',
    '        raise',
    '    key_id = "rq-auth-sha256:" + hashlib.sha256(bytes.fromhex(sys.stdin.readline())).hexdigest()[:16]',
    '    print(json.dumps({"event": "atp_fleet_missing", "source": source, "expected_file_sha256": digest, "missing": True, "auth_key_id": key_id}))',
    '    sys.exit(0)',
    'finally:',
    '    if parent_fd is not None:',
    '        os.close(parent_fd)',
    'if not stat.S_ISREG(entry.st_mode):',
    '    sys.exit("resume requires a regular file or a missing path; refusing " + source)',
    'os.execvp(executable, [executable, "__bond-descriptor", "--rq-auth-key-stdin", "--max-bytes", max_bytes, "--", source])',
  ].join('\n');
  return ['python3', '-c', script, config.file, config.atp, config.sha256,
    String(parseMaxBytes(config.maxBytes)), ...(config.releaseRoot ? [config.releaseRoot] : [])].map(shellQuote).join(' ');
}

function consistentSuccess(report) {
  if (!report || typeof report !== 'object' || Array.isArray(report)) return false;
  return ['error', 'reason', 'receipt_error', 'cleanup_error', 'post_receive_error']
    .every(field => report[field] == null)
    && ['committed', 'sha_ok', 'merkle_ok']
      .every(field => !Object.hasOwn(report, field) || report[field] === true);
}

export function inspectedArtifact(output, config) {
  const maxBytes = parseMaxBytes(config.maxBytes);
  const report = parseReport(output);
  if (!consistentSuccess(report)) throw new Error('recipient inspection contains conflicting evidence');
  if (report.event === 'atp_fleet_missing') {
    if (report.source !== config.file || report.expected_file_sha256 !== config.sha256
        || report.missing !== true || Object.keys(report).some(key =>
          !['event', 'source', 'expected_file_sha256', 'missing', 'auth_key_id'].includes(key))) {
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
      || !Number.isSafeInteger(report.total_bytes) || report.total_bytes < 0 || report.total_bytes > maxBytes
      || entry.size !== report.total_bytes || !consistentSuccess(entry)
      || !consistentSuccess(metadata) || metadata.version !== 1
      || !hex(metadata.commitment_hex, 64) || !Array.isArray(metadata.entries)
      || metadata.entries.length !== 0 || metadata.directories != null
      || !hex(report.transfer_id, 32) || !hex(report.merkle_root_hex, 64)
      || !Number.isSafeInteger(report.symbol_size) || report.symbol_size < 1 || report.symbol_size > 65535
      || !Number.isSafeInteger(report.max_block_size) || report.max_block_size < 1
      || typeof report.auth_key_id !== 'string' || !/^rq-auth-sha256:[0-9a-f]{16}$/.test(report.auth_key_id)) {
    throw new Error('recipient does not hold the pinned regular file with the requested name within --max-bytes ' + maxBytes);
  }
  return { state: 'already_present', verification: {
    file_sha256: entry.sha256_hex, bytes: entry.size, transfer_id: report.transfer_id,
  } };
}

async function reconcile(config, probe, emit, signal) {
  const active = new Map(), verified = new Set(), missing = new Set(), rejected = new Set();
  let bytes = config.artifactBytes;
  let next = 0;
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
    } else if (state === 'already_present' && (bytes === undefined || result.verification.bytes === bytes)) {
      bytes = result.verification.bytes;
      verified.add(result.recipient);
      emit({ event: 'atp_fleet_recipient', stage: 'inspect', status: state, ...result });
    } else {
      rejected.add(result.recipient);
      emit({ event: 'atp_fleet_recipient', stage: 'inspect', status: 'failed', recipient: result.recipient,
        error: result.error ?? 'descriptor size differs from the pinned artifact' });
    }
  }
  // Preserve the operator's order independently of probe latency. No saved
  // inventory or stale controller receipt is ever an input to admission.
  const ordered = hosts => config.recipients.filter(host => hosts.has(host));
  return { donors: ordered(verified), missing: ordered(missing), rejected: ordered(rejected), bytes,
    failed: rejected.size, unstarted: config.recipients.slice(next) };
}

// An explicit listener gives the pinned engine exactly one distinct UDP
// candidate. A tailnet address can be labelled direct when the donor has
// no Tailscale CLI. Bind every probe and any fallback to that same address.
function verifiedRoute(leg, ip, control) {
  const onInterface = endpoint => typeof endpoint === 'string' && endpoint.startsWith(ip + ':')
    && /^[1-9][0-9]{0,4}$/.test(endpoint.slice(ip.length + 1))
    && Number(endpoint.slice(ip.length + 1)) <= 65535;
  if (!onInterface(control) || typeof leg.exit_ok !== 'boolean'
      || !Array.isArray(leg.path_probes) || leg.path_probes.length !== 1) return false;
  const probe = leg.path_probes[0];
  if (!probe || !['direct', 'tailscale'].includes(probe.transport) || probe.control_addr !== control) return false;
  const result = probe.result;
  const endpoints = result?.receiver_endpoints;
  if (!Array.isArray(endpoints) || !endpoints.every(onInterface)
      || new Set(endpoints).size !== endpoints.length
      || !Number.isInteger(result.confirmed_endpoints) || result.confirmed_endpoints < 0
      || result.confirmed_endpoints > endpoints.length) return false;
  if (leg.transport === 'ssh') {
    const port = Number(control.slice(ip.length + 1));
    return result.udp_reachable === false && leg.dial === '127.0.0.1:' + port
      && leg.ssh_tunnel?.donor_dial === leg.dial && leg.ssh_tunnel.local_port === port
      && leg.ssh_tunnel.receiver_endpoint === control
      && leg.ssh_tunnel.live_forward_wired === true && leg.ssh_tunnel.symbol_transport === 'control-stream';
  }
  return leg.dial === control && leg.transport === probe.transport && !Object.hasOwn(leg, 'ssh_tunnel')
    && result.udp_reachable === true && result.reason == null
    && endpoints.length > 0 && result.confirmed_endpoints === endpoints.length;
}

export function verifiedReceipt(output, donor, digest, minimum, maxBytes, file, udpAddress) {
  maxBytes = parseMaxBytes(maxBytes);
  const report = parseReport(output);
  const receiver = report?.receiver;
  const expected = new Set(Array.isArray(donor) ? donor : [donor]);
  const required = minimum === undefined ? expected.size : minimum;
  const skipped = [];
  const routes = [];
  let launched = 0;
  function allExpected(hosts) {
    return Array.isArray(hosts) && hosts.length === expected.size
      && new Set(hosts).size === expected.size && hosts.every(host => expected.has(host));
  }
  function validLeg(leg) {
    if (leg && !Object.hasOwn(leg, 'stage') && leg.error == null) {
      if (udpAddress) {
        if (!verifiedRoute(leg, udpAddress, report.control_advertise)) return false;
        routes.push({ host: leg.host, transport: leg.transport });
      } else if (!(leg.transport === 'ssh' || (minimum === undefined && leg.transport === undefined))
          || (minimum !== undefined && typeof leg.exit_ok !== 'boolean')
          || leg.ssh_tunnel?.live_forward_wired !== true
          || leg.ssh_tunnel?.symbol_transport !== 'control-stream') return false;
      launched++;
      return true;
    }
    // A late exit from a wired leg is separate from the receiver's commit.
    const stages = udpAddress ? ['reference_preflight', 'path_probe', 'launch'] : ['reference_preflight', 'launch'];
    if (minimum === undefined || !leg || !stages.includes(leg.stage)
        || leg.exit_ok !== false || typeof leg.error !== 'string' || !leg.error.trim()
        || Object.keys(leg).some(key => !['host', 'stage', 'exit_ok', 'error'].includes(key))) return false;
    skipped.push({ host: leg.host, stage: leg.stage, error: leg.error });
    return true;
  }
  if (report?.event !== 'atp_bond_pull' || report.transport !== 'rq'
      || report.transport_preference !== (udpAddress ? 'auto' : 'ssh') || report.verified_file_sha256 !== digest
      || !consistentSuccess(report) || !consistentSuccess(receiver)
      || !Number.isSafeInteger(required) || required < 1 || required > expected.size
      || ((minimum !== undefined || Object.hasOwn(report, 'minimum_donors'))
        && report.minimum_donors !== required)
      || !expected.has(report.descriptor_host)
      || !allExpected(report.donor_hosts) || !Array.isArray(report.donors)
      || !allExpected(report.donors.map(leg => leg?.host))
      || !report.donors.every(validLeg)
      || receiver?.event !== 'atp_bond_receive'
      || receiver.transport !== 'rq' || receiver.committed !== true || receiver.files !== 1
      || (file !== undefined && (!Array.isArray(receiver.committed_paths)
        || receiver.committed_paths.length !== 1 || receiver.committed_paths[0] !== file))
      || !Number.isSafeInteger(receiver.enrolled_donors)
      || receiver.enrolled_donors < required || receiver.enrolled_donors > launched
      || typeof receiver.transfer_id !== 'string'
      || !/^[a-f0-9]{32}$/.test(receiver.transfer_id)
      || !Number.isSafeInteger(receiver.bytes_received) || receiver.bytes_received < 0
      || receiver.bytes_received > maxBytes || receiver.bytes_received > maxBondedBytes) {
    throw new Error('receiver did not confirm a committed pull of the pinned artifact within --max-bytes ' + maxBytes);
  }
  return { transfer_id: receiver.transfer_id, bytes_received: receiver.bytes_received,
    ...(udpAddress ? { routes } : {}),
    ...(minimum === undefined ? {} : { minimum_donors: required,
      enrolled_donors: receiver.enrolled_donors, skipped_donors: skipped }) };
}

// Each donor can serve several independent pulls, at most once per pull.
// Admit a host once its process exits successfully with a verified receipt,
// or a resume inspection verifies the pinned artifact already on that host.
export async function distribute(config, pull, emit, signal, probe = runProbe, bootstrap) {
  const available = [...(config.seeds ?? [config.seed])];
  const minimum = config.minDonors ?? 1;
  const parallel = config.uploadsPerDonor ?? 1;
  const busy = new Map();
  const free = host => parallel - (busy.get(host) ?? 0);
  const capacity = hosts => hosts.reduce((sum, host) => sum + free(host), 0);
  const active = new Map();
  const retries = [];
  let next = 0, committed = 0, failed = 0, alreadyPresent = 0, fromController = 0;
  let artifactBytes = config.artifactBytes;
  let recipients = config.recipients, uninspected = [];
  if (config.resume || config.inventory || config.discover) {
    const inspected = await reconcile(config, probe, emit, signal);
    if (config.inventory || config.discover) {
      const inventory = { event: 'atp_fleet_inventory', file: config.file, sha256: config.sha256, ...inspected };
      if (config.inventory) return inventory;
      emit(inventory);
    }
    available.push(...inspected.donors);
    artifactBytes = inspected.bytes;
    alreadyPresent = inspected.donors.length;
    failed = inspected.failed;
    recipients = inspected.missing;
    uninspected = inspected.unstarted;
  }

  // Only an explicitly supplied, verified snapshot can create new initial
  // holders. Inspect candidates again immediately before writing. A host
  // belongs to the recipient list even when the controller supplies its copy.
  function recordUpload(recipient, result, stage = 'bootstrap') {
    if (result.status === 'failed') failed++;
    else {
      if (result.status === 'committed') { committed++; fromController++; }
      else alreadyPresent++;
      if (!config.controllerOnly) available.push(recipient);
    }
    emit({ event: 'atp_fleet_recipient', stage, recipient, ...result });
  }
  if (bootstrap) {
    const deficit = config.controllerOnly ? recipients.length : Math.max(0, minimum - available.length);
    if (deficit && deficit <= recipients.length) {
      next = await bootstrap(recipients, deficit, recordUpload);
    }
  }

  function finish(result) {
    emit({ event: 'atp_fleet_recipient', donor: result.donors[0], ...result });
    if (result.receipt) committed++;
    else failed++;
  }

  const fallback = bootstrap && config.sourceFallbackAfter;
  const eligibleRetry = task => (!fallback || task.attempts < fallback)
    && available.filter(host => !task.excluded.has(host)).length >= minimum;
  while (next < recipients.length || retries.length || active.size) {
    while (!signal?.aborted && active.size < config.jobs && available.length >= minimum) {
      const waiting = recipients.length - next + retries.length;
      if (!waiting) break;
      const slots = Math.min(config.jobs - active.size, waiting, Math.floor(capacity(available) / minimum));
      // One recipient's failed route can still work from a different host.
      const index = retries.findIndex(eligibleRetry);
      let task;
      if (index >= 0) {
        [task] = retries.splice(index, 1);
      } else if (next < recipients.length) {
        task = { recipient: recipients[next++], excluded: new Set(), attempts: 0 };
      } else {
        break;
      }
      const eligible = available.filter(host => !task.excluded.has(host));
      // Prefer idle donors. Count distinct hosts for the enrollment minimum
      // and upload slots for fair sharing across the waiting recipients.
      if (parallel > 1) eligible.sort((a, b) => free(b) - free(a));
      const width = Math.min(config.donorsPerTransfer ?? 1, Math.max(minimum, Math.ceil(capacity(eligible) / slots)));
      const donors = eligible.slice(0, width);
      for (const host of donors) busy.set(host, (busy.get(host) ?? 0) + 1);
      for (let i = available.length - 1; i >= 0; i--) {
        if (!free(available[i])) available.splice(i, 1);
      }
      const donor = donors.length === 1 ? donors[0] : donors;
      const recipient = task.recipient;
      const job = Promise.resolve().then(() => pull({ ...config, artifactBytes }, donor, recipient, signal))
        .then(output => verifiedReceipt(output, donor, config.sha256, config.minDonors, config.maxBytes,
          config.file, config.udpReceivers?.get(recipient)))
        .then(receipt => {
          artifactBytes ??= receipt.bytes_received;
          if (receipt.bytes_received !== artifactBytes) {
            throw new Error('committed byte count differs from the pinned artifact');
          }
          return receipt;
        })
        .then(receipt => ({ task, donors, recipient, receipt }),
          error => ({ task, donors, recipient, error: String(error?.message || error),
            rejected: error instanceof PreflightFailure ? error.hosts : undefined }));
      active.set(recipient, job);
    }
    if (!active.size) {
      if (!fallback || !retries.length || signal?.aborted) break;
      // No live peer work can unlock another route. Only a proven
      // pre-receiver rejection can enter this queue. Start one new seed
      // for an isolated group, then try it before another local upload.
      // Recipients at the explicit attempt limit can go directly in parallel.
      const batch = retries.filter(task => task.attempts >= fallback).slice(0, config.jobs);
      if (!batch.length) batch.push(retries[0]);
      const attempted = await bootstrap(batch.map(task => task.recipient), batch.length,
        (host, result) => recordUpload(host, result, 'source_fallback'));
      for (const task of batch.slice(0, attempted)) retries.splice(retries.indexOf(task), 1);
      if (!attempted) break;
      continue;
    }
    const { task, rejected, ...result } = await Promise.race(active.values());
    active.delete(result.recipient);
    if (rejected) {
      for (const host of rejected) task.excluded.add(host);
      task.attempts++;
      task.lastFailure = result;
      retries.push(task);
      emit({ event: 'atp_fleet_preflight_failed', ...result, failed_donor_hosts: rejected });
    } else {
      if (result.receipt) available.push(result.recipient);
      finish(result);
    }
    for (const host of result.donors) {
      if (!free(host)) available.push(host);
      if (busy.get(host) === 1) busy.delete(host);
      else busy.set(host, busy.get(host) - 1);
    }
  }
  for (const task of retries) {
    const result = { ...task.lastFailure };
    if (config.minDonors !== undefined && !signal?.aborted) {
      result.error += '; fewer than ' + minimum + ' eligible donors remain for this recipient';
    }
    finish(result);
  }
  const unstarted = new Set([...recipients.slice(next), ...uninspected]);
  const summary = { event: 'atp_fleet_complete', sha256: config.sha256, committed, failed,
    already_present: alreadyPresent, unstarted: config.recipients.filter(host => unstarted.has(host)),
    ...(bootstrap ? { controller_committed: fromController } : {}) };
  if (!signal?.aborted && summary.unstarted.length && available.length < minimum) {
    summary.unstarted_reason = 'need at least ' + minimum + ' available verified donors; only '
      + available.length + ' remain';
  }
  return summary;
}

const help = `Usage: fleet-seed.mjs --seed HOST [--seed HOST ...] --file /srv/artifact --sha256 HEX [--source LOCALFILE] [--local-atp PATH] [--resume] [--jobs N] [--uploads-per-donor N] [--donors-per-transfer N] [--min-donors N] [--bwlimit BYTES_PER_SEC] [--max-bytes BYTES] [--timeout SECONDS] [--atp PATH] [RECIPIENT...]

--checksums SHA256SUMS --dest /srv/release [--source-dir DIR] HOST... distributes a release in list order. Supply a trusted sha256sum file of relative POSIX paths instead of --file, --sha256 and --source. The controller inspects each artifact independently and reuses verified copies. Add --inventory for a read-only scan without --source-dir.

--checksums-sha256 HEX verifies the checksum list itself against a trusted digest before contacting any hosts. Use --verify-only with --checksums for a read-only check that fails if any requested file is missing or rejected. The release summary identifies complete and incomplete hosts.

--file-mode OCTAL sets permissions for every listed file after all placements succeed. Repeat --path-mode OCTAL:RELATIVE_PATH for individual overrides; without a default, other files are unchanged. Modes must retain owner-read, exclude world-write and contain only ordinary permission bits. These options require --checksums and exclude --inventory. --verify-only and --activate-only check requested modes without changing them. Activation rechecks both bytes and modes.

--activate /srv/current switches each host's symlink to the verified release after every host passes a fresh whole-release check. Require either --expect-current TARGET (the exact existing symlink text, including relative targets) or --expect-absent. Add --activate-only to verify and switch an already distributed release without transferring files. These options require --checksums and exclude --inventory and --verify-only. Each switch is atomic on its host. Failed or uncertain activation stops new switches and never triggers automatic rollback.

--source LOCALFILE without --seed inspects the listed hosts and creates only enough verified seeds to start the cascade. With --seed it prepares the named seeds first. Matching seed files are reused and conflicts fail. Requires a local ATP source build and Python 3 on inspected hosts. --local-atp selects the local executable and --atp selects remote ATP. Recipients may be omitted only with explicit seeds and --source.

--controller-only with --source sends directly over SSH-stdio to every missing host, with no peer connections. Do not combine with --seed or peer transfer options.

--source-bwlimit BYTES_PER_SEC sets a shared ATP data-byte budget for initial controller uploads, isolated-host recovery and --controller-only delivery. Fixed shares cover every possible concurrent source upload. Requires --source or --source-dir. The donor --bwlimit is independent.

--source-fallback-after N with automatic --source permits a direct upload after N peer preflight rejections or exhaustion of eligible donors. Requires proof that no receiver started. Never retries an ambiguous result. Omit --min-donors.

--allow-udp RECIPIENT=IPv4 permits native per-donor UDP probes on a specific receiver interface with SSH fallback. Repeat for multiple recipients. Direct UDP is unencrypted. All other recipients use only SSH.

--uploads-per-donor N lets each donor serve up to N distinct recipients concurrently (default 1, maximum 128). The donor bandwidth cap is split evenly across these slots. --jobs still limits total concurrent recipients.

--min-donors permits a verified subset of the selected donors to complete a transfer; the default requires all selected donors. --bwlimit caps each donor’s encoded symbol bytes per second, including repairs (not the initial --source uploads).

--max-bytes bounds the artifact size during local preparation, remote inspection, and every transfer. Default: 4294967296 (4 GiB). Increase it explicitly for larger artifacts. Accepts exact integer byte counts from 0 (empty files only) through 9007199254740991. Local preparation needs temporary space for one copy up to this limit.

--resume inspects recipients using Python 3 and ATP before transferring. Matching regular files are reused; only missing paths are sent. Conflicts or failed inspections are left untouched. Requires exclusive access to artifact paths. The controller requires POSIX and Node.js 20+.`;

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
      || Object.keys(report).some(key => !['event', 'phase', 'receiver_started', 'source',
        'donor_hosts', 'failed_donor_hosts', 'expected_file_sha256'].includes(key))
      || report.receiver_started !== false || report.source !== config.file
      || report.expected_file_sha256 !== config.sha256 || !Array.isArray(report.donor_hosts)
      || report.donor_hosts.length !== hosts.length || !hosts.every((h, i) => report.donor_hosts[i] === h)
      || !Array.isArray(report.failed_donor_hosts) || !report.failed_donor_hosts.length
      // POSIX shell selection is explicit. The native CLI walks the requested
      // prefix until too few donors remain to reach the enrollment threshold.
      || report.failed_donor_hosts.length !== hosts.length - (config.minDonors ?? hosts.length) + 1
      || !report.failed_donor_hosts.every((h, i) => h === hosts[i])) return;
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
      pullCommand(config, donor, recipient),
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
  const key = randomBytes(32);
  try {
    const { stdout } = await execSsh('ssh', [
      '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
      '-o', 'ForwardAgent=no', '-o', 'ClearAllForwardings=yes', '-o', 'ControlMaster=no',
      '-o', 'ControlPath=none', '-o', 'ConnectTimeout=15', '--', recipient,
      probeCommand(config),
    ], { signal, timeout: config.timeout * 1000, maxBuffer: 1 << 20,
      input: key.toString('hex') + '\n' });
    // A cached descriptor cannot demonstrate that this inspection ran.
    const report = parseReport(stdout);
    const id = 'rq-auth-sha256:' + createHash('sha256').update(key).digest('hex').slice(0, 16);
    if (report?.auth_key_id !== id) {
      const kind = report?.event === 'atp_fleet_missing' ? 'missing-file report' : 'descriptor';
      throw new Error(kind + ' does not match this inspection');
    }
    return stdout;
  } catch (error) {
    const detail = String(error.stderr || '').trim().slice(-2048);
    throw new Error('SSH inspection failed (' + (error.signal || error.code || error.message) + ')'
      + (detail ? ': ' + detail : '') + '; file inspection requires Python 3 and a matching ATP source build on the host');
  }
}

async function runBootstrap(config, snapshot, host, signal) {
  const { command, args } = bootstrapCommand(config, snapshot, host);
  try {
    const { stdout } = await execSsh(command, args, {
      signal, timeout: config.timeout * 1000, maxBuffer: 1 << 20,
      env: { ...process.env, PATH: snapshot.sshPath + ':' + (process.env.PATH ?? '') },
    });
    return stdout;
  } catch (error) {
    const detail = String(error.stderr || '').trim().slice(-2048);
    throw new Error('Seed upload failed: ' + error.message + (detail ? ': ' + detail : ''));
  }
}

// Seed creation has its own outcomes: an upload is not admitted to the donor
// pool until a subsequent read-only inspection proves the exact pinned file.
export async function seedFleet(config, pull, emit, signal, operations = {}) {
  const probe = operations.probe ?? runProbe;
  if (!config.source) return distribute(config, pull, emit, signal, probe);
  const seeds = config.seeds ?? [config.seed];
  const stats = { seed_committed: 0, seed_already_present: 0, seed_failed: 0, seed_unstarted: [] };
  let snapshot;
  try {
    const prepare = operations.prepare ?? prepareSnapshot;
    const directPlacements = config.discover ? (config.minDonors ?? 1) : 0;
    const usesBonding = !config.controllerOnly && config.recipients.length > directPlacements;
    snapshot = await prepare(config.source, config.file.slice(config.file.lastIndexOf('/') + 1),
      config.sha256, signal, config.maxBytes, usesBonding ? maxBondedBytes : undefined, config.sourceRoot);
  } catch (error) {
    const message = 'Local artifact preparation failed: ' + String(error?.message || error);
    emit({ event: 'atp_fleet_prepare_failed', error: message });
    return { event: 'atp_fleet_complete', sha256: config.sha256, committed: 0,
      already_present: 0, failed: 0, unstarted: [...config.recipients],
      ...stats, seed_unstarted: [...seeds], error: message,
      ...(error?.cleanup_error ? { cleanup_error: error.cleanup_error } : {}) };
  }

  const ready = [], active = new Map();
  const workers = new AbortController();
  const cancelWorkers = () => workers.abort();
  signal?.addEventListener('abort', cancelWorkers, { once: true });
  if (signal?.aborted) cancelWorkers();
  let cleanupError, coordinated = false, automatic;
  const checkAbort = () => {
    if (workers.signal.aborted) throw new Error('seed preparation cancelled');
  };
  const checkSize = verification => {
    if (verification.bytes !== snapshot.bytes) throw new Error('seed descriptor size differs from the verified local artifact');
  };
  async function prepareSeed(host) {
    checkAbort();
    const before = inspectedArtifact(await probe(config, host, workers.signal), config);
    if (before.state === 'already_present') {
      checkSize(before.verification);
      return { status: 'already_present', verification: before.verification };
    }
    checkAbort();
    const send = operations.send ?? runBootstrap;
    const receipt = verifiedBootstrapReceipt(await send(config, snapshot, host, workers.signal), snapshot.bytes, config.maxBytes);
    checkAbort();
    const after = inspectedArtifact(await probe(config, host, workers.signal), config);
    if (after.state !== 'already_present') throw new Error('uploaded seed did not confirm the pinned artifact');
    checkSize(after.verification);
    return { status: 'committed', receipt, verification: after.verification };
  }
  async function prepareHosts(candidates, goal, report) {
    let next = 0, verified = 0;
    while (active.size || (next < candidates.length && verified < goal)) {
      while (!workers.signal.aborted && next < candidates.length && active.size < config.jobs
          && verified + active.size < goal) {
        const host = candidates[next++];
        active.set(host, Promise.resolve().then(() => prepareSeed(host))
          .then(result => ({ seed: host, ...result }),
            error => ({ seed: host, status: 'failed', error: String(error?.message || error) })));
      }
      if (!active.size) break;
      const result = await Promise.race(active.values());
      active.delete(result.seed);
      if (result.status !== 'failed') verified++;
      const { seed, ...outcome } = result;
      report(seed, outcome);
    }
    return next;
  }
  try {
    if (config.discover || config.controllerOnly) {
      automatic = await distribute({ ...config, artifactBytes: snapshot.bytes }, pull, emit,
        workers.signal, probe, prepareHosts);
    } else {
      const next = await prepareHosts(seeds, seeds.length, (seed, result) => {
        if (result.status === 'failed') stats.seed_failed++;
        else {
          ready.push(seed);
          if (result.status === 'committed') stats.seed_committed++;
          else stats.seed_already_present++;
        }
        emit({ event: 'atp_fleet_seed', seed, ...result });
      });
      stats.seed_unstarted = seeds.slice(next);
    }
    coordinated = true;
  } finally {
    // Every worker resolves to an outcome, so ordinary failures and aborts
    // drain the active set. Also retain the snapshot if emitting a row throws
    // until the remaining uploads have retired.
    if (!coordinated) workers.abort();
    await Promise.allSettled(active.values());
    try { await (operations.cleanup ?? removeSnapshot)(snapshot); }
    catch (error) { cleanupError = String(error?.message || error); }
    signal?.removeEventListener('abort', cancelWorkers);
  }
  if (automatic) return cleanupError ? { ...automatic, cleanup_error: cleanupError } : automatic;
  // An empty verified seed set must stay empty; --resume may still discover
  // complete recipients that can donate without trusting any failed seed.
  const result = await distribute({ ...config, seeds: ready, artifactBytes: snapshot.bytes }, pull, emit, signal, probe);
  return { ...result, ...stats, ...(cleanupError ? { cleanup_error: cleanupError } : {}) };
}

function unsuccessful(result) {
  return Boolean(result.failed || result.unstarted.length || result.seed_failed || result.seed_unstarted?.length
    || result.error || result.cleanup_error);
}

function parseFileMode(value) {
  if (typeof value !== 'string' || !/^0?[0-7]{3}$/.test(value)) {
    throw new Error('file modes require three octal digits, optionally prefixed by 0');
  }
  const mode = Number.parseInt(value, 8);
  if (!(mode & 0o400) || (mode & 0o002)) {
    throw new Error('file modes must retain owner-read permission and exclude world-write');
  }
  return mode;
}

function releaseModes(options, entries) {
  if (options.fileMode === undefined && options.pathMode === undefined) return {};
  if (options.inventory) throw new Error('file mode policies exclude --inventory; use --verify-only to check modes');
  const defaultMode = options.fileMode === undefined ? null : parseFileMode(options.fileMode);
  const fileModes = entries.map(() => defaultMode);
  const positions = new Map(entries.map((entry, index) => [entry.name, index]));
  const seen = new Set();
  const overrides = options.pathMode === undefined ? []
    : typeof options.pathMode === 'string' ? [options.pathMode] : options.pathMode;
  if (!Array.isArray(overrides)) throw new Error('--path-mode requires OCTAL:RELATIVE_PATH');
  for (const value of overrides) {
    if (typeof value !== 'string' || value.indexOf(':') === -1) {
      throw new Error('--path-mode requires OCTAL:RELATIVE_PATH');
    }
    const split = value.indexOf(':'), mode = parseFileMode(value.slice(0, split));
    const name = checksumPath(value.slice(split + 1));
    if (!positions.has(name) || seen.has(name)) {
      throw new Error('--path-mode must name each selected checksum path exactly once');
    }
    seen.add(name);
    fileModes[positions.get(name)] = mode;
  }
  if (fileModes.every(mode => mode === null)) throw new Error('file mode policy must select at least one listed file');
  return { fileModes, fileModesDigest: createHash('sha256').update(JSON.stringify(fileModes)).digest('hex') };
}

// All rows share one host policy. Validate it once, before touching a
// remote. Do not expand a potentially large files × hosts matrix in memory.
export async function releasePlan(options, recipients) {
  const { checksums, dest, sourceDir } = options;
  if (options.file !== undefined || options.sha256 !== undefined || options.source !== undefined
      || typeof dest !== 'string' || !dest.startsWith('/') || (dest !== '/' && dest.endsWith('/'))) {
    throw new Error('--checksums requires --dest /absolute/directory and excludes --file, --sha256 and --source');
  }
  if ((options.verifyOnly || options.activateOnly) && (options.inventory || options.discover || options.controllerOnly
      || options.seed !== undefined || options.resume || sourceDir !== undefined)) {
    throw new Error('--verify-only and --activate-only require a checksum list and a host list without transfer or inventory modes');
  }
  let activation;
  if (options.activate !== undefined) {
    if (!absolutePath(options.activate) || options.activate === '/' || dest === '/'
        || containsPath(dest, options.activate) || containsPath(options.activate, dest)) {
      throw new Error('--activate must name an absolute symlink path outside the release directory');
    }
    if (options.verifyOnly || options.inventory
        || (options.expectCurrent !== undefined) === Boolean(options.expectAbsent)) {
      throw new Error('--activate requires exactly one of --expect-current TARGET or --expect-absent and excludes read-only modes');
    }
    if (options.expectCurrent !== undefined && !linkTarget(options.expectCurrent)) {
      throw new Error('--expect-current must be the exact nonempty symlink target without control characters');
    }
    activation = { link: options.activate, expected_current: options.expectAbsent ? null : options.expectCurrent };
  } else if (options.activateOnly || options.expectCurrent !== undefined || options.expectAbsent) {
    throw new Error('--activate-only, --expect-current and --expect-absent require --activate');
  }
  const { entries, digest, bytes } = await readChecksums(checksums);
  const modes = releaseModes(options, entries);
  if (options.checksumsSha256 !== undefined && (!/^[a-f0-9]{64}$/i.test(options.checksumsSha256)
      || options.checksumsSha256.toLowerCase() !== digest)) {
    throw new Error('checksum list does not match --checksums-sha256');
  }
  let root;
  if (sourceDir !== undefined) {
    if (!sourceDir || options.inventory) throw new Error('--source-dir requires a local directory and excludes --inventory');
    root = await realpath(sourceDir);
    if (!(await stat(root)).isDirectory()) throw new Error('--source-dir must name a directory');
  }
  const prefix = dest === '/' ? '/' : dest + '/';
  const first = entries[0];
  const inventory = options.inventory || options.verifyOnly || options.activateOnly || false;
  const config = fleetOptions({ ...options, file: prefix + first.name, sha256: first.sha256,
    source: root && join(root, first.name), inventory,
    discover: options.discover || (!inventory && !options.controllerOnly && options.seed === undefined),
    resume: options.resume || options.seed !== undefined }, recipients);
  config.releaseRoot = dest;
  config.sourceRoot = root;
  return { config, entries, digest, prefix, root, checksumsBase64: bytes.toString('base64'),
    verifyOnly: options.verifyOnly ?? false, activateOnly: options.activateOnly ?? false, activation, ...modes };
}

function absolutePath(path) {
  return typeof path === 'string' && path.startsWith('/') && !/[\\\x00-\x1f\x7f]/.test(path)
    && (path === '/' || path.slice(1).split('/').every(part => part && part !== '.' && part !== '..'));
}

function linkTarget(target) {
  return typeof target === 'string' && target.length > 0 && !/[\x00-\x1f\x7f]/.test(target);
}

function containsPath(parent, child) {
  return child === parent || child.startsWith(parent + '/');
}

function releaseTargets(plan) {
  return plan.root ? [...plan.config.seeds, ...plan.config.recipients] : plan.config.recipients;
}

function releaseRequest(plan, operation = 'verify', verified) {
  return { version: 1, operation, directory: plan.prefix === '/' ? '/' : plan.prefix.slice(0, -1),
    checksums_base64: plan.checksumsBase64, checksums_sha256: plan.digest,
    max_bytes: plan.config.maxBytes, nonce: randomBytes(32).toString('hex'),
    ...(plan.fileModes ? { file_modes: plan.fileModes } : {}),
    ...(operation === 'activate' ? { ...plan.activation,
      expected_target: verified.directory, expected_bytes: verified.bytes } : {}) };
}

async function runRelease(plan, recipient, request, signal) {
  const helper = await readFile(new URL('./fleet-release.py', import.meta.url), 'utf8');
  try {
    const { stdout } = await execSsh('ssh', [
      '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
      '-o', 'ForwardAgent=no', '-o', 'ClearAllForwardings=yes', '-o', 'ControlMaster=no',
      '-o', 'ControlPath=none', '-o', 'ConnectTimeout=15', '--', recipient,
      ['python3', '-c', helper].map(shellQuote).join(' '),
    ], { signal, timeout: plan.config.timeout * 1000,
      maxBuffer: 1024 + plan.entries.reduce((total, entry) => total + 1536 + 6 * Buffer.byteLength(entry.name), 0),
      input: JSON.stringify(request) + '\n' });
    return stdout;
  } catch (error) {
    const detail = String(error.stderr || '').trim().slice(-2048);
    throw new Error('SSH release ' + request.operation + ' failed ('
      + (error.signal || error.code || error.message) + ')' + (detail ? ': ' + detail : ''));
  }
}

function matchesModePolicy(report, plan, operation) {
  return plan.fileModes ? report.file_modes_sha256 === plan.fileModesDigest && report.operation === operation
    : report.file_modes_sha256 === undefined && report.operation === undefined;
}

export function verifiedReleaseReceipt(output, plan, nonce, operation = 'verify') {
  const report = parseReport(output);
  const directory = plan.prefix === '/' ? '/' : plan.prefix.slice(0, -1);
  if (!consistentSuccess(report) || report.event !== 'atp_fleet_release_verified'
      || report.version !== 1 || report.nonce !== nonce || report.directory !== directory
      || !absolutePath(report.canonical_directory)
      || !matchesModePolicy(report, plan, operation)
      || report.checksums_sha256 !== plan.digest || report.files !== plan.entries.length
      || !Array.isArray(report.results) || report.results.length !== plan.entries.length) {
    throw new Error('release verification does not match the requested manifest, directory and inspection');
  }
  let verified = 0, missing = 0, failed = 0, bytes = 0;
  for (const [index, row] of report.results.entries()) {
    const entry = plan.entries[index];
    if (!row || row.name !== entry.name || row.sha256 !== entry.sha256) {
      throw new Error('release verification did not account for each artifact in manifest order');
    }
    if (row.status === 'verified' && consistentSuccess(row)
        && Number.isSafeInteger(row.bytes) && row.bytes >= 0 && row.bytes <= plan.config.maxBytes) {
      if (plan.fileModes && (!Number.isInteger(row.mode) || row.mode < 0 || row.mode > 0o7777
          || (plan.fileModes[index] !== null && row.mode !== plan.fileModes[index]))) {
        throw new Error('release verification does not prove the requested file permissions');
      }
      verified++;
      bytes += row.bytes;
    } else if (row.status === 'missing' && !Object.hasOwn(row, 'bytes') && !row.error) missing++;
    else if (row.status === 'failed' && !Object.hasOwn(row, 'bytes')
        && typeof row.error === 'string' && row.error.length > 0 && row.error.length <= 2048) failed++;
    else throw new Error('release verification contains invalid or contradictory artifact evidence');
  }
  if (!Number.isSafeInteger(bytes) || report.bytes !== bytes || report.verified_files !== verified
      || report.missing !== missing || report.failed !== failed
      || report.status !== (verified === plan.entries.length ? 'verified' : 'incomplete')) {
    throw new Error('release verification totals disagree with the individual artifacts');
  }
  return report;
}

export async function verifyRelease(plan, emit, signal, operations = {}, operation = 'verify') {
  const { config, entries, prefix, digest } = plan;
  const controller = new AbortController();
  const workersSignal = signal ? AbortSignal.any([signal, controller.signal]) : controller.signal;
  const hosts = config.recipients, complete = new Set(), failedFiles = new Set(), active = new Map();
  const verifiedReleases = new Map();
  const summary = { event: 'atp_fleet_release_complete', checksums_sha256: digest, files: entries.length,
    mode: operation, files_started: 0, failed_files: [], committed: 0, already_present: 0,
    controller_committed: 0, failed: 0, missing: 0, unstarted: 0,
    ...(plan.fileModes ? { file_modes_sha256: plan.fileModesDigest } : {}) };
  let next = 0;
  try {
    while (next < hosts.length || active.size) {
      while (!workersSignal.aborted && next < hosts.length && active.size < config.jobs) {
        const recipient = hosts[next++], request = releaseRequest(plan, operation);
        active.set(recipient, Promise.resolve().then(() =>
          (operations.release ?? runRelease)(plan, recipient, request, workersSignal))
          .then(output => ({ recipient, receipt: verifiedReleaseReceipt(output, plan, request.nonce, operation) }),
            error => ({ recipient, error: String(error?.message || error) }))
          .catch(error => ({ recipient, error: String(error?.message || error) })));
      }
      if (!active.size) break;
      const result = await Promise.race(active.values());
      active.delete(result.recipient);
      const receipt = result.receipt;
      if (receipt) {
        summary.already_present += receipt.verified_files;
        summary.missing += receipt.missing;
        summary.failed += receipt.failed;
        if (receipt.status === 'verified') {
          complete.add(result.recipient);
          verifiedReleases.set(result.recipient, { recipient: result.recipient,
            directory: receipt.canonical_directory, bytes: receipt.bytes });
        }
        for (const row of receipt.results) {
          if (row.status !== 'verified') failedFiles.add(prefix + row.name);
        }
      } else {
        summary.failed += entries.length;
        for (const entry of entries) failedFiles.add(prefix + entry.name);
      }
      emit({ event: 'atp_fleet_release_recipient', stage: operation, recipient: result.recipient,
        status: receipt?.status ?? 'failed', ...(receipt ? { receipt } : { error: result.error }) });
    }
  } finally {
    // Reporting failure must not abandon an SSH worker or leave its promises
    // unobserved. Cancellation drains the owned local process groups.
    controller.abort();
    await Promise.allSettled(active.values());
  }
  summary.files_started = next ? entries.length : 0;
  summary.files_unstarted = entries.length - summary.files_started;
  summary.unstarted_hosts = hosts.slice(next);
  summary.unstarted = summary.unstarted_hosts.length * entries.length;
  summary.failed_files = entries.map(entry => prefix + entry.name).filter(file => failedFiles.has(file));
  summary.complete_hosts = hosts.filter(host => complete.has(host));
  summary.verified_releases = summary.complete_hosts.map(host => verifiedReleases.get(host));
  summary.incomplete_hosts = hosts.filter(host => !complete.has(host));
  return summary;
}

export function verifiedActivationReceipt(output, plan, request) {
  const report = parseReport(output);
  if (!report || typeof report !== 'object' || report.event !== 'atp_fleet_activation'
      || report.version !== 1 || report.nonce !== request.nonce || report.directory !== request.directory
      || !matchesModePolicy(report, plan, 'activate')
      || report.checksums_sha256 !== plan.digest || report.files !== plan.entries.length
      || report.link !== plan.activation.link || !absolutePath(report.target) || report.target === '/'
      || report.target !== request.expected_target || report.bytes !== request.expected_bytes
      || containsPath(report.target, plan.activation.link) || containsPath(plan.activation.link, report.target)
      || !Number.isSafeInteger(report.bytes) || report.bytes < 0
      || report.bytes > plan.config.maxBytes * plan.entries.length || report.published !== true) {
    throw new Error('activation receipt does not match the requested release, symlink and invocation');
  }
  if (report.status === 'already_active') {
    if (report.previous_target !== report.target) throw new Error('already-active receipt has a different previous target');
  } else if (report.status === 'activated' || report.status === 'uncertain') {
    if (report.previous_target !== plan.activation.expected_current
        && !(report.status === 'uncertain' && report.previous_target === report.target)) {
      throw new Error('activation receipt does not match the expected previous target');
    }
  } else throw new Error('activation receipt has no recognized publication outcome');
  if (report.status === 'uncertain') {
    if (report.durable !== false || typeof report.error !== 'string' || !report.error || report.error.length > 2048) {
      throw new Error('uncertain activation receipt has invalid durability evidence');
    }
  } else if (report.durable !== true || !consistentSuccess(report)) {
    throw new Error('activation receipt contains conflicting completion evidence');
  }
  return report;
}

export async function activateRelease(plan, summary, emit, signal, operations = {}, verified = false) {
  const hosts = releaseTargets(plan), active = new Map();
  const controller = new AbortController();
  const workersSignal = signal ? AbortSignal.any([signal, controller.signal]) : controller.signal;
  const activation = { ...plan.activation, status: 'blocked', verified_hosts: [],
    activated_hosts: [], already_active_hosts: [], failed_hosts: [], uncertain_hosts: [], unstarted_hosts: [...hosts] };
  summary.activation = activation;
  if (summary.failed_files.length || summary.failed || summary.unstarted || summary.files_unstarted
      || summary.incomplete_hosts.length || workersSignal.aborted) {
    activation.reason = 'every requested host must finish the release successfully before activation';
    if (workersSignal.aborted) activation.status = 'cancelled';
    return summary;
  }
  // Recheck the complete release everywhere before the first pointer changes.
  // A per-file success accumulated during distribution cannot authorize it.
  const barrierPlan = { ...plan, config: { ...plan.config, recipients: hosts } };
  const barrier = verified ? summary : await verifyRelease(barrierPlan, emit, workersSignal, operations);
  summary.complete_hosts = [...barrier.complete_hosts];
  summary.incomplete_hosts = [...barrier.incomplete_hosts];
  summary.failed_files = [...new Set([...summary.failed_files, ...barrier.failed_files])];
  activation.verified_hosts = [...barrier.complete_hosts];
  emit({ event: 'atp_fleet_activation_barrier', checksums_sha256: plan.digest,
    complete_hosts: barrier.complete_hosts, incomplete_hosts: barrier.incomplete_hosts });
  if (barrier.incomplete_hosts.length || workersSignal.aborted) {
    activation.reason = 'fresh whole-release verification must succeed on every host';
    if (workersSignal.aborted) activation.status = 'cancelled';
    return summary;
  }
  const observed = new Map((barrier.verified_releases ?? []).map(row => [row.recipient, row]));
  if (observed.size !== hosts.length || hosts.some(host => {
    const row = observed.get(host);
    return !row || !absolutePath(row.directory) || !Number.isSafeInteger(row.bytes) || row.bytes < 0;
  })) {
    activation.reason = 'fresh verification must bind each host to one directory and byte count';
    return summary;
  }
  let next = 0, stopped = false;
  try {
    while (next < hosts.length || active.size) {
      while (!stopped && !workersSignal.aborted && next < hosts.length && active.size < plan.config.jobs) {
        const recipient = hosts[next++], request = releaseRequest(plan, 'activate', observed.get(recipient));
        active.set(recipient, Promise.resolve().then(async () => {
          try {
            const output = await (operations.release ?? runRelease)(plan, recipient, request, workersSignal);
            const receipt = verifiedActivationReceipt(output, plan, request);
            // A settled failure stops scheduling immediately, even if another
            // already-finished success is consumed by Promise.race first.
            if (receipt.status === 'uncertain') stopped = true;
            return { recipient, receipt };
          } catch (error) {
            stopped = true;
            return { recipient, error: String(error?.message || error) };
          }
        }));
      }
      if (!active.size) break;
      const result = await Promise.race(active.values());
      active.delete(result.recipient);
      if (result.receipt?.status === 'activated') activation.activated_hosts.push(result.recipient);
      else if (result.receipt?.status === 'already_active') activation.already_active_hosts.push(result.recipient);
      else {
        stopped = true;
        activation.failed_hosts.push(result.recipient);
        // Even a disconnected command may have replaced the symlink. A
        // failed receipt never authorizes a repeat write or a rollback.
        activation.uncertain_hosts.push(result.recipient);
      }
      emit({ event: 'atp_fleet_release_recipient', stage: 'activate', recipient: result.recipient,
        status: result.receipt?.status ?? 'failed',
        ...(result.receipt ? { receipt: result.receipt } : { error: result.error }) });
    }
  } finally {
    controller.abort();
    await Promise.allSettled(active.values());
  }
  activation.unstarted_hosts = hosts.slice(next);
  for (const key of ['activated_hosts', 'already_active_hosts', 'failed_hosts', 'uncertain_hosts']) {
    const observed = new Set(activation[key]);
    activation[key] = hosts.filter(host => observed.has(host));
  }
  activation.status = workersSignal.aborted && signal?.aborted ? 'cancelled'
    : activation.failed_hosts.length || activation.unstarted_hosts.length ? 'partial' : 'complete';
  return summary;
}

async function prepareReleaseModes(plan, summary, emit, signal, operations) {
  const hosts = releaseTargets(plan);
  summary.file_modes_sha256 = plan.fileModesDigest;
  const permissions = { status: 'blocked', prepared_hosts: [], failed_hosts: [], unstarted_hosts: [...hosts] };
  summary.permissions = permissions;
  if (summary.failed_files.length || summary.failed || summary.unstarted || summary.files_unstarted
      || summary.incomplete_hosts.length || signal?.aborted) {
    permissions.reason = 'every file placement must succeed before preparing file permissions';
    if (signal?.aborted) permissions.status = 'cancelled';
    summary.complete_hosts = [];
    summary.incomplete_hosts = [...hosts];
    return;
  }
  const prepared = await verifyRelease({ ...plan, config: { ...plan.config, recipients: hosts } },
    emit, signal, operations, 'prepare');
  permissions.prepared_hosts = prepared.complete_hosts;
  permissions.unstarted_hosts = prepared.unstarted_hosts;
  const unstarted = new Set(prepared.unstarted_hosts);
  permissions.failed_hosts = prepared.incomplete_hosts.filter(host => !unstarted.has(host));
  permissions.status = signal?.aborted ? 'cancelled' : prepared.incomplete_hosts.length ? 'partial' : 'complete';
  summary.complete_hosts = prepared.complete_hosts;
  summary.incomplete_hosts = prepared.incomplete_hosts;
  summary.failed_files = [...new Set([...summary.failed_files, ...prepared.failed_files])];
}

export async function distributeRelease(plan, pull, emit, signal, operations) {
  if (plan.verifyOnly) return verifyRelease(plan, emit, signal, operations);
  if (plan.activateOnly) {
    const summary = await verifyRelease(plan, emit, signal, operations);
    summary.mode = 'activate';
    return activateRelease(plan, summary, emit, signal, operations, true);
  }
  const { config, entries, digest, prefix, root, verifyOnly } = plan;
  // Existing seed aliases without a controller source are inputs, not
  // destinations. A host must have positive evidence for every artifact.
  const targets = releaseTargets(plan);
  const complete = new Set(targets);
  const summary = { event: 'atp_fleet_release_complete', checksums_sha256: digest, files: entries.length,
    mode: verifyOnly ? 'verify' : config.inventory ? 'inventory' : 'distribute',
    files_started: 0, failed_files: [], committed: 0, already_present: 0, controller_committed: 0,
    failed: 0, unstarted: 0, ...(config.inventory ? { missing: 0 } : {}) };
  // Finish one artifact before starting another. This preserves the global
  // job and per-donor limits and needs space for just one local snapshot.
  for (const { name, sha256 } of entries) {
    if (signal?.aborted) break;
    summary.files_started++;
    const file = prefix + name;
    const verified = new Set();
    const report = row => {
      if (row.event === 'atp_fleet_recipient' && (row.receipt || row.status === 'already_present')) {
        verified.add(row.recipient);
      } else if (row.event === 'atp_fleet_seed' && (row.status === 'committed' || row.status === 'already_present')) {
        verified.add(row.seed);
      }
      emit({ ...row, file, sha256 });
    };
    const result = await seedFleet({ ...config, sha256, file,
      directory: file.slice(0, file.lastIndexOf('/')) || '/', source: root && join(root, name) },
      pull, report, signal, operations);
    report(result);
    for (const host of complete) {
      if (!verified.has(host)) complete.delete(host);
    }
    if (unsuccessful(result) || (verifyOnly && result.missing.length)) summary.failed_files.push(file);
    summary.failed += result.failed + (result.seed_failed ?? 0);
    summary.unstarted += result.unstarted.length + (result.seed_unstarted?.length ?? 0);
    if (config.inventory) {
      summary.already_present += result.donors.length;
      summary.missing += result.missing.length;
    } else {
      summary.committed += result.committed + (result.seed_committed ?? 0);
      summary.already_present += result.already_present + (result.seed_already_present ?? 0);
      summary.controller_committed += (result.controller_committed ?? 0) + (result.seed_committed ?? 0);
    }
    // A failed cleanup may leave a full snapshot behind. Do not accumulate
    // more private copies when the controller cannot retire the first one.
    if (result.cleanup_error) break;
  }
  summary.files_unstarted = entries.length - summary.files_started;
  summary.unstarted += summary.files_unstarted * targets.length;
  if (summary.files_unstarted) complete.clear();
  summary.complete_hosts = [...complete];
  summary.incomplete_hosts = targets.filter(host => !complete.has(host));
  if (plan.fileModes) await prepareReleaseModes(plan, summary, emit, signal, operations);
  return plan.activation ? activateRelease(plan, summary, emit, signal, operations) : summary;
}

async function main() {
  const { values, positionals } = parseArgs({ allowPositionals: true, options: {
    seed: { type: 'string', multiple: true }, file: { type: 'string' }, sha256: { type: 'string' },
    checksums: { type: 'string' }, dest: { type: 'string' }, 'source-dir': { type: 'string' },
    'checksums-sha256': { type: 'string' }, 'verify-only': { type: 'boolean' },
    'file-mode': { type: 'string' }, 'path-mode': { type: 'string', multiple: true },
    activate: { type: 'string' }, 'activate-only': { type: 'boolean' },
    'expect-current': { type: 'string' }, 'expect-absent': { type: 'boolean' },
    'donors-per-transfer': { type: 'string' }, 'min-donors': { type: 'string' }, bwlimit: { type: 'string' },
    'max-bytes': { type: 'string' },
    'uploads-per-donor': { type: 'string' },
    'allow-udp': { type: 'string', multiple: true },
    'controller-only': { type: 'boolean' },
    'source-fallback-after': { type: 'string' },
    'source-bwlimit': { type: 'string' },
    resume: { type: 'boolean' }, inventory: { type: 'boolean' }, discover: { type: 'boolean' },
    source: { type: 'string' }, 'local-atp': { type: 'string' },
    jobs: { type: 'string' }, timeout: { type: 'string' }, atp: { type: 'string' },
    help: { type: 'boolean', short: 'h' },
  } });
  if (values.help) {
    console.log(help + '\n\nAlternatively: fleet-seed.mjs (--inventory | --discover) --file /srv/artifact --sha256 HEX HOST...\n'
      + '--inventory reports verified donors, missing files and rejected hosts without transferring. '
      + '--discover repeats this inspection and distributes from verified donors to missing hosts. '
      + 'Both require Python 3 and ATP on the hosts. Omit --seed and --resume. Inventory also excludes --source.');
    return;
  }
  const options = { ...values, sourceDir: values['source-dir'], donorsPerTransfer: values['donors-per-transfer'],
    checksumsSha256: values['checksums-sha256'], verifyOnly: values['verify-only'],
    fileMode: values['file-mode'], pathMode: values['path-mode'],
    activateOnly: values['activate-only'], expectCurrent: values['expect-current'], expectAbsent: values['expect-absent'],
    uploadsPerDonor: values['uploads-per-donor'],
    allowUdp: values['allow-udp'], controllerOnly: values['controller-only'],
    sourceFallbackAfter: values['source-fallback-after'],
    sourceBwlimit: values['source-bwlimit'],
    minDonors: values['min-donors'], localAtp: values['local-atp'], maxBytes: values['max-bytes'] };
  if (options.checksums === undefined && (options.sourceDir !== undefined || options.dest !== undefined
      || options.verifyOnly || options.checksumsSha256 !== undefined || options.activate !== undefined
      || options.fileMode !== undefined || options.pathMode !== undefined
      || options.activateOnly || options.expectCurrent !== undefined || options.expectAbsent)) {
    throw new Error('release directory, verification and activation options require --checksums');
  }
  const controller = new AbortController();
  const interrupt = () => controller.abort();
  process.once('SIGINT', interrupt);
  process.once('SIGTERM', interrupt);
  try {
    const print = row => console.log(JSON.stringify(row));
    if (options.checksums !== undefined) {
      const plan = await releasePlan(options, positionals);
      const result = await distributeRelease(plan, runPull, print, controller.signal);
      print(result);
      if (result.failed_files.length || result.files_unstarted || controller.signal.aborted
          || (plan.verifyOnly && result.incomplete_hosts.length)
          || (result.permissions && result.permissions.status !== 'complete')
          || (result.activation && result.activation.status !== 'complete')) process.exitCode = 1;
    } else {
      const config = fleetOptions(options, positionals);
      const result = await seedFleet(config, runPull, print, controller.signal);
      print(result);
      if (unsuccessful(result) || controller.signal.aborted) process.exitCode = 1;
    }
  } finally {
    process.off('SIGINT', interrupt);
    process.off('SIGTERM', interrupt);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(error => { console.error(error.message); process.exitCode = 2; });
}
