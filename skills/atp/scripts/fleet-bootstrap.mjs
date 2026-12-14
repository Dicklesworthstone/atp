import { createHash } from 'node:crypto';
import { constants, createWriteStream } from 'node:fs';
import { access, chmod, lstat, mkdir, mkdtemp, open, realpath, rm, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { delimiter, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { Transform } from 'node:stream';
import { pipeline } from 'node:stream/promises';

// Only a state returned by this module can authorize removal of a snapshot.
// Keeping the owned path separately also prevents callers from redirecting
// cleanup by modifying the returned fields.
const snapshots = new WeakMap();
const shellQuote = word => "'" + word.replaceAll("'", "'\\''") + "'";

// Match the native CLI's default. JSON receipts and Node file sizes must remain
// exact, so the fleet controller accepts only safe integer byte counts.
export const DEFAULT_MAX_BYTES = 4 * 1024 ** 3;

export function parseMaxBytes(input = DEFAULT_MAX_BYTES) {
  const limit = Number(input);
  if (!/^[0-9]+$/.test(String(input)) || !Number.isSafeInteger(limit) || limit < 0) {
    throw new Error('--max-bytes must be an integer between 0 and ' + Number.MAX_SAFE_INTEGER);
  }
  return limit;
}

// Mirror the pinned ATP portable component and collision rules. These
// names would otherwise fail after earlier artifacts were already sent.
function portableNameKey(name) {
  const key = name.normalize('NFC').toUpperCase().normalize('NFC');
  const stem = key.split('.', 1)[0].replace(/ +$/, '');
  if (/[<>:"|?*]|[ .]$/.test(name)
      || /^(?:CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9¹²³])$/.test(stem)
      || key === '.ASUPERSYNC-ATP-DELTA-V1' || key.startsWith('.ASUPERSYNC-ATP-DELTA-PACKAGE-')
      || /^\.ATP-(?:RQ-|QUIC-)?STAGING-/.test(key)) return null;
  return key;
}

export function checksumPath(name) {
  if (typeof name !== 'string') throw new Error('checksum path must be text');
  if (name.startsWith('./')) name = name.slice(2);
  if (!name || Buffer.byteLength(name) > 4095 || /[\\\x00-\x1f\x7f]/.test(name)) {
    throw new Error('invalid checksum path');
  }
  for (const part of name.split('/')) {
    if (!part || part === '.' || part === '..' || Buffer.byteLength(part) > 255 || !portableNameKey(part)) {
      throw new Error('reserved or unsafe checksum path component');
    }
  }
  return name;
}

function addChecksumPath(root, name) {
  let current = root;
  const parts = name.split('/');
  for (const [index, part] of parts.entries()) {
    const key = portableNameKey(part), last = index === parts.length - 1;
    let found = current.get(key);
    if (found && (found.spelling !== part || !found.children || last)) {
      throw new Error('duplicate checksum destination or conflicting file/directory path');
    }
    if (!found) {
      found = { spelling: part, children: last ? null : new Map() };
      current.set(key, found);
    }
    current = found.children;
  }
}

// Unescaped GNU sha256sum text and binary rows only. A list can select
// regular files under the chosen directories, never another path or host.
export async function readChecksums(path) {
  if (!path || !Number.isInteger(constants.O_NOFOLLOW)) {
    throw new Error('--checksums requires a regular checksum file on a POSIX controller');
  }
  const input = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  let bytes;
  try {
    const info = await input.stat();
    if (!info.isFile() || info.size > 8 * 1024 * 1024) {
      throw new Error('--checksums requires a regular file of at most 8 MiB');
    }
    // Bound the read even if the file grows after fstat. A truncated list
    // would silently shrink the set of artifacts the operator asked for.
    const buffer = Buffer.alloc(info.size + 1);
    let offset = 0;
    while (offset < buffer.length) {
      const { bytesRead } = await input.read(buffer, offset, buffer.length - offset);
      if (!bytesRead) break;
      offset += bytesRead;
    }
    const after = await input.stat();
    if (offset !== info.size || after.size !== info.size || after.ctimeMs !== info.ctimeMs) {
      throw new Error('--checksums changed during inspection');
    }
    bytes = buffer.subarray(0, offset);
  } finally {
    await input.close();
  }
  const text = new TextDecoder('utf-8', { fatal: true }).decode(bytes);
  const names = new Map(), entries = [];
  let number = 0;
  for (const line of text.split(/\r?\n/)) {
    number++;
    if (!line) continue;
    const match = /^([a-fA-F0-9]{64}) [ *]([^\x00-\x1f\x7f]+)$/u.exec(line);
    if (!match) {
      throw new Error('invalid checksum at line ' + number);
    }
    const name = checksumPath(match[2]);
    // A file cannot also name a directory. Shared directory components must
    // have one exact spelling on case-insensitive and normalizing volumes.
    addChecksumPath(names, name);
    entries.push({ name, sha256: match[1].toLowerCase() });
  }
  if (!entries.length) throw new Error('--checksums contains no files');
  return { entries, digest: createHash('sha256').update(bytes).digest('hex'), bytes };
}

async function findSsh(signal) {
  for (const directory of (process.env.PATH ?? '/usr/bin:/bin').split(delimiter)) {
    signal?.throwIfAborted();
    const candidate = resolve(directory || '.', 'ssh');
    try {
      if (!(await stat(candidate)).isFile()) continue;
      await access(candidate, constants.X_OK);
      return await realpath(candidate);
    } catch (error) {
      if (!['ENOENT', 'ENOTDIR', 'EACCES'].includes(error.code)) throw error;
    }
  }
  throw new Error('cannot find an executable ssh on the controller PATH');
}

export async function removeSnapshot(state) {
  if (state == null) return;
  if (!snapshots.has(state)) throw new Error('refusing to remove an unowned bootstrap snapshot');
  const directory = snapshots.get(state);
  if (directory == null) return;
  await rm(directory, { recursive: true, force: true });
  snapshots.set(state, null);
}

async function inspectSourceParents(source, sourceRoot, signal) {
  if (typeof sourceRoot !== 'string' || !isAbsolute(sourceRoot) || sourceRoot.includes('\0')) {
    throw new Error('local release source root must be an absolute directory');
  }
  const root = resolve(sourceRoot), selected = relative(root, source);
  if (!selected || selected === '..' || selected.startsWith('..' + sep) || isAbsolute(selected)) {
    throw new Error('local release source must be below its source root');
  }
  const parents = [], components = selected.split(sep);
  components.pop();
  let path = root;
  for (let index = 0; index <= components.length; index++) {
    signal?.throwIfAborted();
    const info = await lstat(path, { bigint: true });
    if (!info.isDirectory()) throw new Error('local release source parent must be a real directory: ' + path);
    parents.push({ path, dev: info.dev, ino: info.ino });
    path = join(path, components[index] ?? '');
  }
  return parents;
}

async function recheckSourceParents(parents, signal) {
  for (const before of parents) {
    signal?.throwIfAborted();
    let after;
    try { after = await lstat(before.path, { bigint: true }); }
    catch (cause) {
      throw new Error('local release source parent changed while preparing the snapshot: ' + before.path, { cause });
    }
    if (!after.isDirectory() || after.dev !== before.dev || after.ino !== before.ino) {
      throw new Error('local release source parent changed while preparing the snapshot: ' + before.path);
    }
  }
}

export async function prepareSnapshot(source, targetBasename, expectedSha, signal, maxBytes, bondedLimit, sourceRoot) {
  signal?.throwIfAborted();
  maxBytes = parseMaxBytes(maxBytes);
  if (process.platform === 'win32' || !Number.isInteger(constants.O_NOFOLLOW)) {
    throw new Error('local fleet bootstrap requires a POSIX controller with no-follow file opens');
  }
  if (typeof source !== 'string' || !source || source.includes('\0')) {
    throw new Error('--source must name a local regular file');
  }
  if (typeof targetBasename !== 'string' || !targetBasename || ['.', '..'].includes(targetBasename)
      || /[/\\\x00-\x1f\x7f]/.test(targetBasename)) {
    throw new Error('bootstrap target must have one regular-file basename');
  }
  if (typeof expectedSha !== 'string' || !/^[0-9a-f]{64}$/i.test(expectedSha)) {
    throw new Error('bootstrap requires a pinned SHA-256');
  }
  // PATH lookup skips non-executable candidates. A split or unusable shim
  // directory would let ATP reach a different ssh with weaker options.
  const staging = resolve(tmpdir());
  if (staging.includes(delimiter)) {
    throw new Error('choose an executable TMPDIR without the PATH delimiter ' + delimiter);
  }
  const ssh = await findSsh(signal);
  const checkGeometry = bytes => {
    if (bondedLimit !== undefined && bytes > bondedLimit) {
      throw new Error('source exceeds the bonded file limit of ' + bondedLimit
        + ' bytes. Use --controller-only with a recipient list for direct uploads');
    }
  };
  let input, state;
  try {
    signal?.throwIfAborted();
    // A release selects files beneath its canonical source root. Reject
    // redirected parents before opening, and compare their identities after
    // copying. Node has no portable openat: the source tree still requires
    // exclusive operator control, and every snapshot still needs a digest pin.
    let parents;
    if (sourceRoot !== undefined) {
      source = resolve(source);
      parents = await inspectSourceParents(source, sourceRoot, signal);
    }
    // O_NONBLOCK lets fstat reject a FIFO or device without waiting for a
    // writer. O_NOFOLLOW rejects a symlink at the opened source itself.
    input = await open(source, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const info = await input.stat({ bigint: true });
    if (!info.isFile()) throw new Error('--source must be a regular file, not a directory or special file');
    if (info.size > BigInt(maxBytes)) {
      throw new Error('local --source is ' + info.size + ' bytes which exceeds --max-bytes ' + maxBytes);
    }
    signal?.throwIfAborted();
    checkGeometry(info.size);
    const directory = await mkdtemp(join(staging, 'atp-fleet-bootstrap-'));
    state = { directory, file: join(directory, 'payload', targetBasename), bytes: 0,
      sshPath: join(directory, 'bin') };
    snapshots.set(state, directory);
    await chmod(directory, 0o700);
    await mkdir(join(directory, 'payload'), { mode: 0o700 });
    await mkdir(state.sshPath, { mode: 0o700 });
    // ATP supplies accept-new before its raw SSH options. OpenSSH keeps the
    // first value, so enforce fleet policy before ATP's arguments.
    const strict = ['-T', '-x', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
      '-o', 'ForwardAgent=no', '-o', 'ClearAllForwardings=yes', '-o', 'ControlMaster=no',
      '-o', 'ControlPath=none', '-o', 'ControlPersist=no', '-o', 'ConnectTimeout=15',
      '-o', 'ForwardX11=no', '-o', 'PermitLocalCommand=no', '-o', 'RequestTTY=no',
      '-o', 'RemoteCommand=none'];
    const wrapper = join(state.sshPath, 'ssh');
    await writeFile(wrapper, '#!/bin/sh\nexec '
      + [ssh, ...strict].map(shellQuote).join(' ') + ' "$@"\n', { flag: 'wx', mode: 0o700 });
    try {
      await access(wrapper, constants.X_OK);
    } catch (cause) {
      throw new Error('fleet SSH wrapper cannot run. Choose a private executable TMPDIR', { cause });
    }
    signal?.throwIfAborted();
    const hash = createHash('sha256');
    const digest = new Transform({
      transform(chunk, encoding, callback) {
        const bytes = state.bytes + chunk.length;
        // A regular file can grow after fstat. Stop before writing any bytes
        // beyond the configured limit, even if the final digest would match.
        if (!Number.isSafeInteger(bytes) || bytes > maxBytes) {
          callback(new Error('local --source exceeds --max-bytes ' + maxBytes + ' while preparing the snapshot'));
          return;
        }
        try { checkGeometry(bytes); } catch (error) { callback(error); return; }
        state.bytes = bytes;
        hash.update(chunk);
        callback(null, chunk);
      },
    });
    await pipeline(input.createReadStream(), digest,
      createWriteStream(state.file, { flags: 'wx', mode: 0o600 }), { signal });
    await input.close();
    input = undefined;
    if (hash.digest('hex') !== expectedSha.toLowerCase()) {
      throw new Error('local --source SHA-256 does not match the pinned artifact');
    }
    if (parents) await recheckSourceParents(parents, signal);
    await chmod(state.file, 0o400);
    signal?.throwIfAborted();
    return Object.freeze(state);
  } catch (error) {
    const cleanup = [];
    if (input) {
      try { await input.close(); } catch (failure) { cleanup.push(failure); }
    }
    try { await removeSnapshot(state); } catch (failure) { cleanup.push(failure); }
    if (cleanup.length) {
      const details = cleanup.map(failure => failure.message).join('; ');
      throw Object.assign(new AggregateError([error, ...cleanup], error.message
        + '; local snapshot cleanup failed: ' + details), { cleanup_error: details });
    }
    throw error;
  }
}

export function bootstrapCommand(config, snapshot, host) {
  const args = ['send', '--ssh-stdio', '--transport', 'tcp',
    '--no-delta', '--remote-shell', 'posix', '--remote-atp', config.atp,
    '--max-bytes', String(parseMaxBytes(config.maxBytes))];
  if (config.sourceBwlimit !== undefined) {
    const slots = config.sourceUploadSlots;
    if (!Number.isSafeInteger(slots) || slots < 1 || !Number.isSafeInteger(config.sourceBwlimit)
        || config.sourceBwlimit < slots) {
      throw new Error('source bandwidth must allow at least one byte per second per source upload slot');
    }
    // Every local sender uses a fixed share of the same controller budget.
    // A retired upload cannot leave another sender above the aggregate cap.
    args.push('--bwlimit', String(Math.floor(config.sourceBwlimit / slots)));
  }
  args.push('--', snapshot.file, host + ':' + config.directory);
  return { command: config.localAtp ?? 'atp', args };
}

export function parseReport(output) {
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

export function verifiedBootstrapReceipt(output, bytes, maxBytes) {
  maxBytes = parseMaxBytes(maxBytes);
  const report = parseReport(output);
  const hex = (value, length) => typeof value === 'string'
    && value.length === length && /^[0-9a-f]+$/.test(value);
  if (!report || typeof report !== 'object' || Array.isArray(report)
      || report.event !== 'atp_send' || report.transport !== 'tcp' || report.path !== 'ssh-stdio'
      || !['committed', 'sha_ok', 'merkle_ok'].every(field => report[field] === true)
      || !['error', 'reason', 'receipt_error', 'cleanup_error', 'post_receive_error',
        'ssh_receiver_error', 'ssh_tunnel_error'].every(field => report[field] == null)
      || ['receiver', 'receipt', 'missing'].some(field => Object.hasOwn(report, field))
      || !Number.isSafeInteger(bytes) || bytes < 0 || bytes > maxBytes || report.bytes_sent !== bytes
      || report.files !== 1 || report.symbols_sent !== 0 || report.feedback_rounds !== 0
      || !hex(report.transfer_id, 32) || !hex(report.merkle_root, 64)
      || report.peer !== '127.0.0.1:0') {
    throw new Error('sender did not confirm a complete verified SSH-stdio bootstrap');
  }
  return { transfer_id: report.transfer_id, bytes_sent: report.bytes_sent, merkle_root: report.merkle_root };
}
