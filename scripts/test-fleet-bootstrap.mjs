import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { mkdirSync, renameSync, writeFileSync } from 'node:fs';
import { access, appendFile, chmod, mkdir, mkdtemp, open, readFile, readdir, readlink, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { basename, delimiter, dirname, join } from 'node:path';
import { setTimeout as pause } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { bootstrapCommand, parseReport, prepareSnapshot, removeSnapshot,
  verifiedBootstrapReceipt } from '../skills/atp/scripts/fleet-bootstrap.mjs';

const posix = { skip: process.platform === 'win32' };
const sha256 = data => createHash('sha256').update(data).digest('hex');

const fileStates = paths => Promise.all(paths.map(async path => {
  const info = await stat(path, { bigint: true });
  return { mode: Number(info.mode & 0o7777n), dev: info.dev, ino: info.ino, ctimeNs: info.ctimeNs };
}));

async function fixture(run, fakeSsh = true) {
  const directory = await mkdtemp(join(tmpdir(), 'atp-bootstrap-test-'));
  const originalPath = process.env.PATH, originalTemp = process.env.TMPDIR;
  const search = join(directory, "operator's ssh tools"), source = join(directory, "original's name.bin");
  const data = Buffer.from('a pinned release, before any host is contacted\n');
  await mkdir(search, { mode: 0o700 });
  await writeFile(join(search, 'ssh'), '#!/bin/sh\nprintf \'%s\\n\' "$@"\n', { mode: 0o700 });
  await writeFile(source, data, { mode: 0o600 });
  process.env.TMPDIR = directory;
  if (fakeSsh) process.env.PATH = search;
  try {
    await run({ directory, search, source, data, originalPath });
  } finally {
    if (originalPath === undefined) delete process.env.PATH;
    else process.env.PATH = originalPath;
    if (originalTemp === undefined) delete process.env.TMPDIR;
    else process.env.TMPDIR = originalTemp;
    await rm(directory, { recursive: true, force: true });
  }
}

test('bootstrap snapshots use the destination name and retain pinned bytes after source changes', posix, async () => {
  await fixture(async ({ directory, source, data }) => {
    const before = await readdir(directory);
    const snapshot = await prepareSnapshot(source, "release's pinned name.bin", sha256(data).toUpperCase());
    assert.ok(Object.isFrozen(snapshot));
    assert.equal(snapshot.bytes, data.length);
    assert.equal(basename(snapshot.file), "release's pinned name.bin");
    assert.equal((await stat(snapshot.directory)).mode & 0o777, 0o700);
    assert.equal((await stat(join(snapshot.directory, 'payload'))).mode & 0o777, 0o700);
    assert.equal((await stat(snapshot.sshPath)).mode & 0o777, 0o700);
    assert.equal((await stat(snapshot.file)).mode & 0o777, 0o400);
    assert.equal((await stat(join(snapshot.sshPath, 'ssh'))).mode & 0o777, 0o700);
    assert.notEqual((await stat(snapshot.file)).ino, (await stat(source)).ino);
    await writeFile(source, 'a different release after preparation');
    for (const host of ['first', 'second']) {
      const invocation = bootstrapCommand({ localAtp: '/local/atp', atp: '/remote/atp',
        directory: '/srv/releases' }, snapshot, host);
      assert.deepEqual(await readFile(invocation.args.at(-2)), data);
    }
    assert.notDeepEqual(await readFile(source), data);
    await assert.rejects(removeSnapshot({ directory }), /unowned/);
    await removeSnapshot(snapshot);
    await removeSnapshot(snapshot);
    await assert.rejects(access(snapshot.directory), { code: 'ENOENT' });
    assert.deepEqual(await readdir(directory), before);
    assert.equal(await readFile(source, 'utf8'), 'a different release after preparation');
  });
});

test('bad pins, symlinks and nonregular inputs never leave a usable snapshot', posix, async () => {
  await fixture(async ({ directory, source, data }) => {
    const link = join(directory, 'alias'), folder = join(directory, 'folder');
    await symlink(source, link);
    await mkdir(folder);
    const before = await readdir(directory);
    await assert.rejects(prepareSnapshot(source, 'release.bin', '0'.repeat(64)), /SHA-256/);
    await assert.rejects(prepareSnapshot(link, 'release.bin', sha256(data)), { code: 'ELOOP' });
    await assert.rejects(prepareSnapshot(folder, 'release.bin', sha256(data)), /regular file/);
    for (const name of ['', '.', '..', '../escape', '/escape', 'a/b', 'a\\b', 'a\nb']) {
      await assert.rejects(prepareSnapshot(source, name, sha256(data)), /basename/);
    }
    await assert.rejects(prepareSnapshot(source, 'release.bin', 'bad-pin'), /pinned SHA-256/);
    assert.deepEqual(await readdir(directory), before);
    assert.deepEqual(await readFile(source), data);
  });
});

test('release snapshots select nested and root files with repeated basenames independently', posix, async () => {
  await fixture(async ({ directory, data }) => {
    const root = join(directory, 'release');
    const entries = [
      ['app/config.json', data],
      ['worker/config.json', Buffer.from('a separate worker configuration\n')],
      ['README.txt', Buffer.from('release root file\n')],
    ];
    for (const [name, content] of entries) {
      const source = join(root, name);
      await mkdir(dirname(source), { recursive: true });
      await writeFile(source, content);
      const snapshot = await prepareSnapshot(source, basename(name), sha256(content),
        undefined, undefined, undefined, root);
      try {
        assert.equal(basename(snapshot.file), basename(name));
        assert.deepEqual(await readFile(snapshot.file), content);
      } finally { await removeSnapshot(snapshot); }
    }
    assert.ok(!(await readdir(directory)).some(name => name.startsWith('atp-fleet-bootstrap-')));
  });
});

test('release snapshots reject root and parent links, escapes, non-directories and missing files before copying', posix, async () => {
  await fixture(async ({ directory, data }) => {
    const root = join(directory, 'release'), outside = join(directory, 'release-outside');
    await mkdir(root);
    await mkdir(outside);
    await mkdir(join(root, 'nested'));
    await writeFile(join(outside, 'payload'), data);
    await writeFile(join(root, 'blocked'), data);
    await symlink(outside, join(root, 'redirect'));
    const rootAlias = join(directory, 'root-alias');
    await symlink(outside, rootAlias);
    await symlink(join(outside, 'payload'), join(root, 'leaf-link'));
    const before = await readdir(directory);
    const prepare = (source, sourceRoot = root) => prepareSnapshot(source, 'payload', sha256(data),
      undefined, undefined, undefined, sourceRoot);
    await assert.rejects(prepare(join(root, 'redirect', 'payload')), /parent must be a real directory/);
    await assert.rejects(prepare(join(rootAlias, 'payload'), rootAlias), /parent must be a real directory/);
    await assert.rejects(prepare(join(root, 'blocked', 'payload')), /parent must be a real directory/);
    await assert.rejects(prepare(join(outside, 'payload')), /must be below its source root/);
    await assert.rejects(prepare(root), /must be below its source root/);
    await assert.rejects(prepare(join(root, 'leaf-link')), { code: 'ELOOP' });
    await assert.rejects(prepare(join(root, 'nested', 'absent')), { code: 'ENOENT' });
    await assert.rejects(prepare(join(root, 'absent', 'payload')), { code: 'ENOENT' });
    assert.deepEqual(await readdir(directory), before, 'invalid release sources must not create snapshots');
    assert.deepEqual(await readFile(join(outside, 'payload')), data);
    // Standalone --source continues to permit a symlink in its parent path.
    const standalone = await prepareSnapshot(join(root, 'redirect', 'payload'), 'payload', sha256(data));
    try { assert.deepEqual(await readFile(standalone.file), data); }
    finally { await removeSnapshot(standalone); }
  });
});

for (const changed of ['root', 'parent']) {
  test('release snapshot rejects a replaced ' + changed + ' directory during its copy', posix, async t => {
    await fixture(async ({ directory }) => {
      const root = join(directory, 'release'), parent = join(root, 'nested');
      const source = join(parent, 'payload'), data = Buffer.alloc(128 * 1024, 7);
      await mkdir(parent, { recursive: true });
      await writeFile(source, data);
      const handle = await open(source, 'r'), prototype = Object.getPrototypeOf(handle);
      const originalStream = prototype.createReadStream;
      await handle.close();
      let replaced = false;
      t.mock.method(prototype, 'createReadStream', function (...args) {
        const stream = originalStream.apply(this, args);
        stream.once('data', () => {
          const path = changed === 'root' ? root : parent;
          renameSync(path, path + '-previous');
          mkdirSync(parent, { recursive: true });
          writeFileSync(source, data);
          replaced = true;
        });
        return stream;
      });
      await assert.rejects(prepareSnapshot(source, 'payload', sha256(data),
        undefined, undefined, undefined, root), /parent changed while preparing the snapshot/);
      assert.equal(replaced, true, 'replace the parent after the opened source starts streaming');
      assert.deepEqual(await readFile(source), data, 'matching content does not excuse a changed source tree');
      assert.ok(!(await readdir(directory)).some(name => name.startsWith('atp-fleet-bootstrap-')),
        'a rejected snapshot must be retired before it can be uploaded');
    });
  });
}

test('bootstrap rejects a split SSH wrapper path and checks bonded capacity before copying', posix, async () => {
  await fixture(async ({ directory, source, data }) => {
    const unsafe = join(directory, 'staging:other');
    await mkdir(unsafe);
    process.env.TMPDIR = unsafe;
    await assert.rejects(prepareSnapshot(source, 'artifact', sha256(data)), /TMPDIR/);
    assert.deepEqual(await readdir(unsafe), []);
    process.env.TMPDIR = directory;
    const large = join(directory, 'large.bin');
    const input = await open(large, 'wx');
    await input.truncate(20214835201);
    await input.close();
    const before = await readdir(directory);
    await assert.rejects(prepareSnapshot(large, 'artifact', sha256(data), undefined, 25000000000, 20214835200),
      /bonded file limit.*controller-only/);
    assert.deepEqual(await readdir(directory), before);
  });
});

test('snapshot byte limits reject oversized sources before staging and admit exact or empty files', posix, async () => {
  await fixture(async ({ directory, source, data }) => {
    const sparse = join(directory, 'over-4-GiB');
    const handle = await open(sparse, 'wx', 0o600);
    await handle.truncate(4294967297);
    await handle.close();
    const before = await readdir(directory);
    await assert.rejects(prepareSnapshot(sparse, 'release.bin', '0'.repeat(64)),
      /4294967297 bytes which exceeds --max-bytes 4294967296/);
    await assert.rejects(prepareSnapshot(source, 'release.bin', sha256(data), undefined, data.length - 1),
      /exceeds --max-bytes/);
    for (const value of [-1, 0.5, 2 ** 53, NaN, Infinity, '', null, true, '1e6']) {
      await assert.rejects(prepareSnapshot(source, 'release.bin', sha256(data), undefined, value), /--max-bytes/);
    }
    assert.deepEqual(await readdir(directory), before, 'oversized and invalid inputs must not create staging');
    const exact = await prepareSnapshot(source, 'release.bin', sha256(data), undefined, data.length);
    assert.deepEqual(await readFile(exact.file), data);
    assert.equal(exact.bytes, data.length);
    await removeSnapshot(exact);
    await writeFile(source, '');
    const empty = await prepareSnapshot(source, 'empty.bin', sha256(''), undefined, 0);
    assert.equal(empty.bytes, 0);
    assert.equal((await stat(empty.file)).size, 0);
    await removeSnapshot(empty);
    assert.deepEqual(await readdir(directory), before);
  });
});

test('a source that grows after fstat cannot write past the snapshot byte limit', posix, async t => {
  await fixture(async ({ directory, source, data }) => {
    const suffix = Buffer.from('appended after the source size was checked');
    const before = await readdir(directory);
    const handle = await open(source, 'r'), prototype = Object.getPrototypeOf(handle);
    const originalStat = prototype.stat;
    await handle.close();
    let grew = false;
    // Inject an actual append immediately after the real fstat. This avoids a
    // timing race while proving that a valid initial size cannot bypass the
    // streaming bound, even when the final bytes match the caller's digest.
    t.mock.method(prototype, 'stat', async function (...args) {
      const info = await originalStat.apply(this, args);
      if (!grew) {
        grew = true;
        await appendFile(source, suffix);
      }
      return info;
    });
    await assert.rejects(prepareSnapshot(source, 'release.bin', sha256(Buffer.concat([data, suffix])),
      undefined, data.length), /exceeds --max-bytes .* while preparing the snapshot/);
    assert.equal(grew, true);
    assert.deepEqual(await readdir(directory), before, 'failed growth must retire the partial snapshot');
    assert.deepEqual(await readFile(source), Buffer.concat([data, suffix]), 'source remains untouched by cleanup');
  });
});

test('preparation cancellation interrupts a streaming copy and removes its private partial snapshot',
  { ...posix, timeout: 15000 }, async () => {
    await fixture(async ({ directory, source, data }) => {
      const preAborted = new AbortController();
      preAborted.abort();
      await assert.rejects(prepareSnapshot(source, 'release.bin', sha256(data), preAborted.signal), { name: 'AbortError' });
      const large = join(directory, 'large-source'), size = 128 * 1024 * 1024;
      const handle = await open(large, 'wx', 0o600);
      await handle.truncate(size);
      await handle.close();
      const zero = Buffer.alloc(64 * 1024), hash = createHash('sha256');
      for (let copied = 0; copied < size; copied += zero.length) hash.update(zero);
      const controller = new AbortController(), before = await readdir(directory);
      const pending = prepareSnapshot(large, 'release.bin', hash.digest('hex'), controller.signal)
        .then(snapshot => ({ snapshot }), error => ({ error }));
      let copied = false;
      const deadline = Date.now() + 5000;
      while (!copied && Date.now() < deadline) {
        for (const name of await readdir(directory)) {
          if (!name.startsWith('atp-fleet-bootstrap-')) continue;
          try {
            const partial = await stat(join(directory, name, 'payload', 'release.bin'));
            if (partial.size > 0 && partial.size < size) copied = true;
          } catch (error) {
            if (error.code !== 'ENOENT') throw error;
          }
        }
        if (!copied) await pause(1);
      }
      controller.abort();
      const result = await pending;
      if (result.snapshot) await removeSnapshot(result.snapshot);
      assert.equal(copied, true, 'abort after some bytes are written, not just before preparation');
      assert.equal(result.error?.name, 'AbortError');
      assert.deepEqual(await readdir(directory), before);
      assert.equal((await stat(large)).size, size);
    });
  });

test('the private SSH shim fixes options before ATP arguments and quotes the original executable', posix, async () => {
  await fixture(async ({ source, data }) => {
    const snapshot = await prepareSnapshot(source, 'ssh', sha256(data));
    try {
      const trailing = ['-o', 'StrictHostKeyChecking=accept-new', '-o', 'ForwardAgent=yes',
        '--', 'operator@seed', "a remote command with 'quotes'"];
      const result = spawnSync(join(snapshot.sshPath, 'ssh'), trailing, {
        encoding: 'utf8', timeout: 2000, env: { ...process.env, PATH: snapshot.sshPath },
      });
      assert.equal(result.status, 0, result.stderr);
      const args = result.stdout.trimEnd().split('\n');
      assert.deepEqual(args.slice(-trailing.length), trailing);
      assert.ok(args.indexOf('StrictHostKeyChecking=yes') < args.indexOf('StrictHostKeyChecking=accept-new'));
      assert.ok(args.indexOf('ForwardAgent=no') < args.indexOf('ForwardAgent=yes'));
      for (const required of ['BatchMode=yes', 'ClearAllForwardings=yes', 'ControlPath=none',
        'ControlMaster=no', 'ControlPersist=no', 'PermitLocalCommand=no']) assert.ok(args.includes(required));
      assert.deepEqual(await readFile(snapshot.file), data, 'an artifact named ssh must not collide with the shim');
    } finally { await removeSnapshot(snapshot); }
  });
});

test('OpenSSH keeps strict fleet policy even when ATP appends accept-new', posix, async () => {
  await fixture(async ({ source, data, originalPath }) => {
    const snapshot = await prepareSnapshot(source, 'release.bin', sha256(data));
    try {
      // -G evaluates configuration only. /dev/null excludes user config and
      // bootstrap.invalid is never contacted by this regression test.
      const result = spawnSync(join(snapshot.sshPath, 'ssh'), ['-G', '-F', '/dev/null',
        '-o', 'StrictHostKeyChecking=accept-new', '-o', 'ForwardAgent=yes', 'bootstrap.invalid'], {
        encoding: 'utf8', timeout: 3000,
        env: { ...process.env, PATH: snapshot.sshPath + delimiter + (originalPath ?? '/usr/bin:/bin') },
      });
      assert.equal(result.status, 0, result.stderr);
      assert.match(result.stdout, /^stricthostkeychecking (?:true|yes)$/m);
      assert.match(result.stdout, /^forwardagent (?:false|no)$/m);
      assert.match(result.stdout, /^clearallforwardings (?:true|yes)$/m);
    } finally { await removeSnapshot(snapshot); }
  }, false);
});

test('bootstrap argv keeps local and remote executables distinct and transfers into the parent directory', () => {
  const snapshot = { file: "/private/payload/release's file.bin" };
  const config = { localAtp: "/local tools/atp's binary", atp: "/remote tools/atp's binary", directory: '/srv/releases' };
  assert.deepEqual(bootstrapCommand(config, snapshot, 'deploy@seed'), {
    command: config.localAtp, args: ['send', '--ssh-stdio', '--transport', 'tcp', '--no-delta',
      '--remote-shell', 'posix', '--remote-atp', config.atp, '--max-bytes', '4294967296',
      '--', snapshot.file, 'deploy@seed:/srv/releases'],
  });
  assert.equal(bootstrapCommand({ atp: 'remote-atp', directory: '/' }, snapshot, 'seed').command, 'atp');
  const large = bootstrapCommand({ ...config, maxBytes: 8 * 1024 ** 3 }, snapshot, 'seed');
  assert.equal(large.args[large.args.indexOf('--max-bytes') + 1], '8589934592');
});

test('bootstrap pacing shares the controller budget independently of donor limits', () => {
  const snapshot = { file: '/private/payload/release.bin' };
  const config = { atp: 'atp', directory: '/srv/releases', sourceBwlimit: 1001, sourceUploadSlots: 3,
    bwlimit: 9000000, uploadsPerDonor: 2 };
  const commands = ['first', 'second', 'third'].map(host => bootstrapCommand(config, snapshot, host));
  const rates = commands.map(({ args }) => {
    assert.equal(args.filter(arg => arg === '--bwlimit').length, 1);
    assert.ok(args.indexOf('--bwlimit') < args.indexOf('--'));
    return Number(args[args.indexOf('--bwlimit') + 1]);
  });
  assert.deepEqual(rates, [333, 333, 333]);
  assert.ok(rates.reduce((sum, rate) => sum + rate, 0) <= config.sourceBwlimit);
  const one = bootstrapCommand({ ...config, sourceUploadSlots: 1 }, snapshot, 'only');
  assert.equal(one.args[one.args.indexOf('--bwlimit') + 1], '1001');
  const unlimited = bootstrapCommand({ ...config, sourceBwlimit: undefined }, snapshot, 'only');
  assert.ok(!unlimited.args.includes('--bwlimit'), 'donor pacing alone cannot cap an initial source upload');
  for (const invalid of [{ sourceBwlimit: 0 }, { sourceBwlimit: 2 }, { sourceBwlimit: 1.5 },
    { sourceBwlimit: 2 ** 53 }, { sourceBwlimit: '1001' }, { sourceUploadSlots: undefined },
    { sourceUploadSlots: 0 }, { sourceUploadSlots: 1.5 }]) {
    assert.throws(() => bootstrapCommand({ ...config, ...invalid }, snapshot, 'first'), /source bandwidth/);
  }
});

function receipt(bytes = 17) {
  return { event: 'atp_send', transport: 'tcp', path: 'ssh-stdio', committed: true,
    sha_ok: true, merkle_ok: true, files: 1, bytes_sent: bytes, symbols_sent: 0,
    feedback_rounds: 0, transfer_id: '12'.repeat(16), merkle_root: '34'.repeat(32), peer: '127.0.0.1:0' };
}

test('bootstrap receipt validation requires a complete matching full-file SSH-stdio transfer', () => {
  assert.deepEqual(verifiedBootstrapReceipt(JSON.stringify(receipt()), 17), {
    transfer_id: '12'.repeat(16), bytes_sent: 17, merkle_root: '34'.repeat(32),
  });
  assert.equal(verifiedBootstrapReceipt(JSON.stringify(receipt(0)), 0).bytes_sent, 0);
  assert.equal(verifiedBootstrapReceipt(JSON.stringify(receipt(0)), 0, 0).bytes_sent, 0);
  assert.equal(verifiedBootstrapReceipt(JSON.stringify(receipt(17)), 17, 17).bytes_sent, 17);
  assert.throws(() => verifiedBootstrapReceipt(JSON.stringify(receipt(17)), 17, 16));
  assert.throws(() => verifiedBootstrapReceipt(JSON.stringify(receipt(4294967297)), 4294967297));
  assert.equal(verifiedBootstrapReceipt(JSON.stringify(receipt(4294967297)), 4294967297, 8589934592).bytes_sent, 4294967297);
  const edits = [r => { r.event = 'atp_receive'; }, r => { r.transport = 'rq'; },
    r => { r.path = 'ssh'; }, r => { r.files = 2; }, r => { r.bytes_sent = 16; },
    r => { r.symbols_sent = 1; }, r => { r.feedback_rounds = 1; },
    r => { r.transfer_id = 'not-a-transfer'; }, r => { r.merkle_root = ''; },
    r => { r.peer = 'remote:8472'; }, r => { r.receipt = { committed: true }; },
    r => { r.receiver = { committed: true }; }, r => { r.missing = true; }];
  for (const field of ['committed', 'sha_ok', 'merkle_ok']) {
    for (const value of [false, null, 1]) edits.push(r => { r[field] = value; });
    edits.push(r => { delete r[field]; });
  }
  for (const field of ['error', 'reason', 'receipt_error', 'cleanup_error', 'post_receive_error',
    'ssh_receiver_error', 'ssh_tunnel_error']) {
    for (const value of ['failed after commit', false, '']) edits.push(r => { r[field] = value; });
  }
  for (const edit of edits) {
    const report = receipt(); edit(report);
    assert.throws(() => verifiedBootstrapReceipt(JSON.stringify(report), 17));
  }
  for (const bytes of [-1, 2 ** 53, NaN, '17', true]) {
    assert.throws(() => verifiedBootstrapReceipt(JSON.stringify(receipt()), bytes));
  }
  for (const output of ['null', '[]', '{}', JSON.stringify(receipt()) + '\n{}']) {
    assert.throws(() => verifiedBootstrapReceipt(output, 17));
  }
});

test('the shared JSON parser rejects contradictory duplicate fields, including escaped and nested keys', () => {
  const valid = JSON.stringify(receipt());
  for (const output of [
    valid.replace('"committed":true', '"committed":false,"committed":true'),
    valid.replace('"committed":true', '"\\u0063ommitted":false,"committed":true'),
    valid.replace('"files":1', '"files":0,"\\u0066iles":1'),
    valid.slice(0, -1) + ',"metrics":{"bytes":1,"bytes":2}}',
  ]) assert.throws(() => verifiedBootstrapReceipt(output, 17), /duplicate JSON field/);
  const value = { first: { same: 1 }, second: [{ same: 2 }], text: 'quoted "key":{} [] \\value' };
  assert.deepEqual(parseReport(JSON.stringify(value)), value);
});

async function sourceCliFixture(check) {
  await fixture(async ({ directory, search, source, data, originalPath }) => {
    const localAtp = join(directory, "local ATP's sender"), remoteAtp = join(directory, "remote ATP's receiver");
    const remote = join(directory, 'remote release directory'), staging = join(directory, 'private snapshots');
    const calls = join(directory, 'events.ndjson');
    const script = fileURLToPath(new URL('../skills/atp/scripts/fleet-seed.mjs', import.meta.url));
    await mkdir(remote);
    await mkdir(staging, { mode: 0o700 });
    const executable = async (path, code) => writeFile(path, '#!' + process.execPath + '\n' + code, { mode: 0o700 });
    await executable(join(search, 'ssh'), String.raw`
const fs = require('node:fs'), path = require('node:path'), cp = require('node:child_process'), assert = require('node:assert/strict');
const args = process.argv.slice(2), end = args.indexOf('--'), options = [];
assert.ok(end >= 0);
for (let i = 0; i < end; i++) {
  if (args[i] === '-o') options.push(args[++i]);
  else if (args[i].startsWith('-o')) options.push(args[i].slice(2));
}
const first = options.find(option => option.startsWith('StrictHostKeyChecking='));
assert.equal(first, 'StrictHostKeyChecking=yes', 'ATP accept-new must not override fleet host-key policy');
const host = args[end + 1], command = args[end + 2];
if (process.env.TEST_MODE === 'stale-missing') {
  console.log(JSON.stringify({event:'atp_fleet_missing', source:process.env.TEST_TARGET, missing:true,
    expected_file_sha256:process.env.TEST_PIN, auth_key_id:'rq-auth-sha256:0000000000000000'}));
  process.exit(0);
}
fs.appendFileSync(path.join(process.env.TEST_ROOT, 'events.ndjson'), JSON.stringify({type:'ssh', host,
  phase:command.includes('__receive')?'upload':'probe', first}) + '\n');
const result = cp.spawnSync('/bin/sh', ['-c', command], {stdio:'inherit', env:process.env});
if (result.error) throw result.error;
process.exit(result.status ?? 91);
`);
    await executable(localAtp, String.raw`
const fs = require('node:fs'), path = require('node:path'), cp = require('node:child_process'), assert = require('node:assert/strict');
const args = process.argv.slice(2), arg = name => args[args.indexOf(name) + 1];
assert.equal(args[0], 'send');
assert.ok(args.includes('--ssh-stdio') && args.includes('--no-delta'));
assert.equal(arg('--transport'), 'tcp');
assert.equal(arg('--remote-shell'), 'posix');
assert.equal(arg('--max-bytes'), process.env.TEST_MAX_BYTES);
const sourceRate = args.includes('--bwlimit') ? arg('--bwlimit') : undefined;
assert.equal(sourceRate, process.env.TEST_SOURCE_RATE);
const snapshot = args.at(-2), target = args.at(-1), split = target.indexOf(':');
const host = target.slice(0, split), destination = path.join(target.slice(split + 1), path.basename(snapshot));
assert.equal(fs.statSync(snapshot).mode & 0o777, 0o400);
const bytes = fs.readFileSync(snapshot);
fs.appendFileSync(path.join(process.env.TEST_ROOT, 'events.ndjson'), JSON.stringify({type:'send', snapshot, destination, bytes:bytes.length, sourceRate}) + '\n');
const quote = word => "'" + word.replaceAll("'", "'\\''") + "'";
const command = [arg('--remote-atp'), '__receive', destination].map(quote).join(' ');
const sent = cp.spawnSync('ssh', ['-o', 'StrictHostKeyChecking=accept-new', '--', host, command], {input:bytes, encoding:'utf8'});
if (sent.stderr) process.stderr.write(sent.stderr);
if (sent.error) throw sent.error;
if (sent.status !== 0) process.exit(sent.status ?? 92);
console.log(JSON.stringify({event:'atp_send', transport:'tcp', path:'ssh-stdio', committed:true, sha_ok:true, merkle_ok:true,
  files:1, bytes_sent:bytes.length, symbols_sent:0, feedback_rounds:0, transfer_id:'12'.repeat(16), merkle_root:'34'.repeat(32), peer:'127.0.0.1:0'}));
if (process.env.TEST_MODE === 'late-failure') {
  console.error('injected sender failure after publication');
  process.exit(23);
}
`);
    await executable(remoteAtp, String.raw`
const fs = require('node:fs'), path = require('node:path'), crypto = require('node:crypto'), assert = require('node:assert/strict');
const args = process.argv.slice(2), log = row => fs.appendFileSync(path.join(process.env.TEST_ROOT, 'events.ndjson'), JSON.stringify(row) + '\n');
if (args[0] === '__receive') {
  const bytes = fs.readFileSync(0);
  fs.mkdirSync(path.dirname(args[1]), {recursive:true});
  // Model native staged publication and immutable source permissions. The
  // fixture's host aliases share one filesystem, including parallel seeds.
  const staged = path.join(path.dirname(args[1]), '.fixture-receive-' + process.pid);
  fs.writeFileSync(staged, bytes, {flag:'wx', mode:0o400});
  fs.chmodSync(staged, 0o400);
  fs.renameSync(staged, args[1]);
  log({type:'receive', file:args[1], bytes:bytes.length, mode:fs.statSync(args[1]).mode & 0o7777});
} else if (args[0] === '__bond-descriptor') {
  assert.deepEqual(args.slice(1, 5), ['--rq-auth-key-stdin', '--max-bytes', process.env.TEST_MAX_BYTES, '--']);
  const key = fs.readFileSync(0, 'utf8');
  assert.match(key, /^[a-f0-9]{64}\n$/);
  const file = args.at(-1), content = fs.readFileSync(file), name = path.basename(file);
  log({type:'descriptor', file});
  console.log(JSON.stringify({transfer_id:'ab'.repeat(16), root_name:name, is_directory:false, total_bytes:content.length,
    merkle_root_hex:'cd'.repeat(32), metadata:{version:1, commitment_hex:'ef'.repeat(32), entries:[]},
    entries:[{index:0, rel_path:name, size:content.length, sha256_hex:crypto.createHash('sha256').update(content).digest('hex')}],
    symbol_size:1400, max_block_size:524288,
    auth_key_id:'rq-auth-sha256:' + crypto.createHash('sha256').update(Buffer.from(key.trim(), 'hex')).digest('hex').slice(0, 16)}));
} else {
  log({type:'unexpected', command:args[0]});
  process.exit(94);
}
`);
    const events = async () => {
      try { return (await readFile(calls, 'utf8')).trim().split('\n').filter(Boolean).map(JSON.parse); }
      catch (error) { if (error.code === 'ENOENT') return []; throw error; }
    };
    const invoke = async (args, { mode = 'success', file, digest, maxBytes, sourceRate, timeout = 10000 } = {}) => {
      const before = (await events()).length;
      const localSender = args.includes('--source') || args.includes('--source-dir') ? ['--local-atp', localAtp] : [];
      const result = spawnSync(process.execPath, [script, ...localSender, '--atp', remoteAtp,
        '--timeout', '5', ...(maxBytes === undefined ? [] : ['--max-bytes', String(maxBytes)]), ...args], {
        encoding: 'utf8', timeout,
        env: { ...process.env, PATH: search + delimiter + (originalPath ?? '/usr/bin:/bin'),
          TMPDIR: staging, TEST_ROOT: directory, TEST_MODE: mode, TEST_TARGET: file, TEST_PIN: digest,
          TEST_MAX_BYTES: String(maxBytes ?? 4294967296), TEST_SOURCE_RATE: sourceRate },
      });
      assert.equal(result.error, undefined);
      assert.equal(result.signal, null, result.stderr);
      const rows = result.stdout.trim().split('\n').filter(Boolean).map(JSON.parse);
      assert.deepEqual(await readdir(staging), [], 'every attempt must clean its private snapshot');
      return { ...result, rows, summary: rows.at(-1), events: (await events()).slice(before) };
    };
    await check({ directory, remote, source, data, events, invoke });
  });
}

test('source pacing reaches explicit, automatic and controller-only uploads',
  { ...posix, timeout: 60000 }, async () => {
    await sourceCliFixture(async ({ remote, source, data, invoke }) => {
      const cases = [
        { name: 'explicit', options: ['--seed', 'seed'], hosts: [], jobs: '4', rate: '1001' },
        { name: 'automatic', options: [], hosts: ['edge'], jobs: '4', rate: '1001' },
        { name: 'direct', options: ['--controller-only'], hosts: ['edge'], jobs: '4', rate: '1001' },
        { name: 'parallel-seeds', options: ['--seed', 'first', '--seed', 'second', '--seed', 'third'],
          hosts: [], jobs: '2', rate: '500' },
      ];
      for (const item of cases) {
        const file = join(remote, item.name + '.bin');
        const result = await invoke(['--source', source, '--file', file, '--sha256', sha256(data),
          '--source-bwlimit', '1001', '--jobs', item.jobs, ...item.options, ...item.hosts],
        { sourceRate: item.rate, timeout: 15000 });
        assert.equal(result.status, 0, result.stderr + result.stdout);
        const sends = result.events.filter(row => row.type === 'send');
        assert.ok(sends.length > 0, item.name + ' must exercise the local ATP sender');
        assert.ok(sends.every(row => row.sourceRate === item.rate), item.name);
        assert.deepEqual(await readFile(file), data);
      }
    });
  });

test('the source CLI bootstraps and reconciles real files without overwriting conflicts or trusting a failed sender',
  { ...posix, timeout: 30000 }, async () => {
    await sourceCliFixture(async ({ remote, source, data, events, invoke }) => {
      const run = (file, { digest = sha256(data), mode, recipients = [], maxBytes,
        seedArgs = ['--seed', 'seed'] } = {}) => invoke(
        ['--source', source, ...seedArgs, '--file', file, '--sha256', digest, ...recipients],
        { mode, file, digest, maxBytes });
      const target = join(remote, "deployed release's file.bin");
      const initial = await run(target, { maxBytes: 8589934592 });
      assert.equal(initial.status, 0, initial.stderr + initial.stdout);
      assert.deepEqual([initial.summary.seed_committed, initial.summary.seed_already_present, initial.summary.seed_failed], [1, 0, 0]);
      assert.deepEqual(await readFile(target), data);
      assert.notEqual(basename(target), basename(source));
      assert.equal(initial.events.filter(row => row.type === 'send').length, 1);
      assert.deepEqual(initial.events.filter(row => row.type === 'ssh').map(row => row.phase), ['probe', 'upload', 'probe']);
      const uploaded = initial.events.find(row => row.type === 'send');
      assert.equal(basename(uploaded.snapshot), basename(target));
      assert.notEqual(uploaded.snapshot, source);
      await assert.rejects(access(uploaded.snapshot), { code: 'ENOENT' });

      const reused = await run(target);
      assert.equal(reused.status, 0, reused.stderr + reused.stdout);
      assert.deepEqual([reused.summary.seed_committed, reused.summary.seed_already_present], [0, 1]);
      assert.equal(reused.events.filter(row => row.type === 'descriptor').length, 1);
      assert.ok(!reused.events.some(row => ['send', 'receive'].includes(row.type)));

      const automatic = join(remote, 'automatic.bin');
      const placed = await run(automatic, { seedArgs: [], recipients: ['edge'] });
      assert.equal(placed.status, 0, placed.stderr + placed.stdout);
      assert.equal(placed.rows[0].event, 'atp_fleet_inventory');
      assert.deepEqual(placed.rows[0].missing, ['edge']);
      assert.equal(placed.summary.controller_committed, 1);
      assert.equal(placed.summary.committed, 1);
      assert.deepEqual(await readFile(automatic), data);
      const checked = await run(automatic, { seedArgs: ['--controller-only'], recipients: ['edge'] });
      assert.equal(checked.status, 0, checked.stderr + checked.stdout);
      assert.equal(checked.summary.already_present, 1);
      assert.ok(!checked.events.some(row => row.type === 'send'));
      const stale = await run(automatic, { seedArgs: [], recipients: ['edge'], mode: 'stale-missing' });
      assert.equal(stale.status, 1);
      assert.match(stale.stdout, /missing-file report does not match this inspection/);
      assert.equal(stale.summary.controller_committed, 0);
      assert.ok(!stale.events.some(row => row.type === 'send'));

      const exact = await run(join(remote, 'exact-limit.bin'), { maxBytes: data.length });
      assert.equal(exact.status, 0, exact.stderr + exact.stdout);
      assert.equal(exact.summary.seed_committed, 1);
      const tooSmall = await run(join(remote, 'too-small.bin'), { maxBytes: data.length - 1 });
      assert.equal(tooSmall.status, 1, tooSmall.stderr + tooSmall.stdout);
      assert.equal(tooSmall.rows[0].event, 'atp_fleet_prepare_failed');
      assert.match(tooSmall.summary.error, /exceeds --max-bytes/);
      assert.deepEqual(tooSmall.events, [], 'source size must be enforced before SSH or ATP starts');

      const conflicting = join(remote, 'conflicting.bin');
      await writeFile(conflicting, 'existing unrelated artifact');
      const conflict = await run(conflicting);
      assert.equal(conflict.status, 1, conflict.stderr + conflict.stdout);
      assert.equal(conflict.summary.seed_failed, 1);
      assert.equal(await readFile(conflicting, 'utf8'), 'existing unrelated artifact');
      assert.ok(!conflict.events.some(row => ['send', 'receive'].includes(row.type)));

      const wrong = join(remote, 'wrong-local-pin.bin');
      const wrongPin = await run(wrong, { digest: '0'.repeat(64) });
      assert.equal(wrongPin.status, 1, wrongPin.stderr + wrongPin.stdout);
      assert.equal(wrongPin.rows[0].event, 'atp_fleet_prepare_failed');
      assert.deepEqual(wrongPin.events, [], 'a mismatched local digest must not start SSH or ATP');
      await assert.rejects(access(wrong), { code: 'ENOENT' });

      const ambiguous = join(remote, 'published-before-error.bin');
      const failed = await run(ambiguous, { mode: 'late-failure', recipients: ['edge'] });
      assert.equal(failed.status, 1, failed.stderr + failed.stdout);
      assert.deepEqual([failed.summary.seed_committed, failed.summary.seed_failed, failed.summary.committed], [0, 1, 0]);
      assert.deepEqual(failed.summary.unstarted, ['edge']);
      assert.deepEqual(await readFile(ambiguous), data, 'publication can survive a failed sender process');
      assert.equal(failed.events.filter(row => row.type === 'send').length, 1);
      assert.ok(!failed.events.some(row => row.type === 'descriptor' || row.type === 'unexpected'));
      assert.match(failed.rows.find(row => row.event === 'atp_fleet_seed').error, /status 23/);

      const recovered = await run(ambiguous);
      assert.equal(recovered.status, 0, recovered.stderr + recovered.stdout);
      assert.deepEqual([recovered.summary.seed_committed, recovered.summary.seed_already_present, recovered.summary.seed_failed], [0, 1, 0]);
      assert.equal(recovered.events.filter(row => row.type === 'descriptor').length, 1);
      assert.ok(!recovered.events.some(row => ['send', 'receive'].includes(row.type)));
      assert.ok((await events()).filter(row => row.type === 'ssh').every(row => row.first === 'StrictHostKeyChecking=yes'));
      assert.deepEqual(await readFile(source), data);
    });
  });

test('the checksums CLI distributes nested files with repeated basenames, reuses verified files and isolates conflicts',
  { ...posix, timeout: 30000 }, async () => {
    await sourceCliFixture(async ({ directory, remote, data, invoke }) => {
      const sourceDir = join(directory, "publisher's release");
      const checksums = join(sourceDir, 'SHA256SUMS');
      const names = ["docs/operator's guide.txt", "assets/operator's guide.txt", 'build image.bin'];
      const payloads = [data, Buffer.from([0, 255, 42, 0, 128]), Buffer.from('release root artifact\n')];
      const destinations = names.map(name => join(remote, name));
      await mkdir(sourceDir);
      for (const [i, name] of names.entries()) {
        const source = join(sourceDir, name);
        await mkdir(dirname(source), { recursive: true });
        await writeFile(source, payloads[i]);
      }
      const textLine = sha256(payloads[0]) + '  ' + names[0] + '\n';
      const binaryLine = sha256(payloads[1]) + ' *' + names[1] + '\n';
      const rootLine = sha256(payloads[2]) + '  ' + names[2] + '\n';
      const rollout = async (manifest, status, counts, failedFiles = []) => {
        await writeFile(checksums, manifest);
        const result = await invoke(['--checksums', checksums, '--dest', remote,
          '--source-dir', sourceDir, '--controller-only', 'edge'], { timeout: 15000 });
        assert.equal(result.status, status, result.stderr + result.stdout);
        const { events: activity, summary, rows } = result;
        if (status === 2) {
          assert.deepEqual(activity, [], 'reject the entire manifest before contacting any host');
          return;
        }
        assert.equal(summary.event, 'atp_fleet_release_complete');
        assert.deepEqual(summary.complete_hosts, failedFiles.length ? [] : ['edge']);
        assert.deepEqual(summary.incomplete_hosts, failedFiles.length ? ['edge'] : []);
        assert.deepEqual([summary.files, summary.committed, summary.already_present,
          summary.failed, summary.unstarted], [names.length, ...counts]);
        assert.deepEqual(summary.failed_files, failedFiles);
        assert.deepEqual(new Set(rows.slice(0, -1).map(row => row.file)), new Set(destinations));
        assert.deepEqual(activity.filter(row => row.type === 'descriptor').map(row => row.file).sort(),
          [...destinations].sort(), 'each file must be verified even after an earlier conflict');
        assert.ok(activity.filter(row => row.type === 'ssh').every(row => row.host === 'edge'));
        return activity.filter(row => row.type === 'send').map(row => row.destination);
      };
      await rollout(textLine + sha256(payloads[1]) + ' *../escape.bin\n', 2);
      await rollout(textLine + textLine, 2);
      await assert.rejects(access(destinations[0]), { code: 'ENOENT' });
      const manifest = textLine + binaryLine + rootLine;
      const sent = await rollout(manifest, 0, [3, 0, 0, 0]);
      assert.deepEqual(sent.sort(), [...destinations].sort());
      assert.deepEqual(await Promise.all(destinations.map(file => readFile(file))), payloads);
      assert.deepEqual((await fileStates(destinations)).map(row => row.mode), [0o400, 0o400, 0o400],
        'without a mode policy, native snapshot permissions remain unchanged');
      assert.deepEqual(await rollout(manifest, 0, [0, 3, 0, 0]), []);
      await chmod(destinations[0], 0o600);
      await writeFile(destinations[0], 'local change');
      assert.deepEqual(await rollout(manifest, 1, [0, 2, 1, 0], [destinations[0]]), []);
      assert.equal(await readFile(destinations[0], 'utf8'), 'local change');
      assert.deepEqual(await readFile(destinations[1]), payloads[1]);
      assert.deepEqual(await readFile(destinations[2]), payloads[2]);
    });
  });

test('the checksums CLI rejects redirected, non-directory and missing source parents before SSH',
  { ...posix, timeout: 30000 }, async () => {
    await sourceCliFixture(async ({ directory, remote, data, invoke }) => {
      const sourceDir = join(directory, 'release'), outside = join(directory, 'outside');
      const checksums = join(directory, 'SHA256SUMS');
      await mkdir(join(sourceDir, 'nested'), { recursive: true });
      await mkdir(outside);
      await writeFile(join(outside, 'payload'), data);
      await symlink(outside, join(sourceDir, 'linked'));
      await writeFile(join(sourceDir, 'blocked'), data);
      for (const [name, error] of [
        ['linked/payload', /parent must be a real directory/],
        ['blocked/payload', /parent must be a real directory/],
        ['nested/absent', /ENOENT/],
        ['absent/payload', /ENOENT/],
      ]) {
        await writeFile(checksums, sha256(data) + '  ' + name + '\n');
        const result = await invoke(['--checksums', checksums, '--dest', remote,
          '--source-dir', sourceDir, '--controller-only', 'edge']);
        assert.equal(result.status, 1, result.stderr + result.stdout);
        assert.equal(result.rows[0].event, 'atp_fleet_prepare_failed');
        assert.match(result.rows[0].error, error);
        assert.deepEqual(result.events, [], 'invalid source must be rejected before any SSH inspection or upload');
        assert.deepEqual(result.summary.failed_files, [join(remote, name)]);
        await assert.rejects(access(join(remote, name)), { code: 'ENOENT' });
      }
      assert.deepEqual(await readFile(join(outside, 'payload')), data);
    });
  });

test('the checksums CLI prepares nested file modes, activates an executable release and checks modes read-only',
  { ...posix, timeout: 60000 }, async () => {
    await sourceCliFixture(async ({ directory, remote, invoke }) => {
      const sourceDir = join(directory, 'published release'), checksums = join(directory, 'SHA256SUMS');
      const names = ['README.txt', 'bin/application', 'private/application', 'share/application'];
      const payloads = [Buffer.from('release instructions\n'),
        Buffer.from("#!/bin/sh\nprintf 'application-ready\\n'\n"),
        Buffer.from('private application settings\n'), Buffer.from('shared application data\n')];
      const destinations = names.map(name => join(remote, name));
      for (const [index, name] of names.entries()) {
        const file = join(sourceDir, name);
        await mkdir(dirname(file), { recursive: true });
        await writeFile(file, payloads[index], { mode: 0o600 });
      }
      await writeFile(checksums, names.map((name, index) => sha256(payloads[index]) + '  ' + name + '\n').join(''));
      const release = ['--checksums', checksums, '--dest', remote];
      const policy = ['--file-mode', '0644', '--path-mode', '0755:bin/application',
        '--path-mode', '0600:private/application'];
      const expectedModes = [0o644, 0o755, 0o600, 0o644], current = join(directory, 'current release');
      const uploaded = await invoke([...release, '--source-dir', sourceDir, '--controller-only', ...policy,
        '--activate', current, '--expect-absent', 'edge'], { timeout: 25000 });
      assert.equal(uploaded.status, 0, uploaded.stderr + uploaded.stdout);
      assert.deepEqual(uploaded.summary.permissions.prepared_hosts, ['edge']);
      assert.equal(uploaded.summary.permissions.status, 'complete');
      assert.deepEqual(uploaded.summary.activation.activated_hosts, ['edge']);
      assert.equal(uploaded.summary.activation.status, 'complete');
      assert.equal(await readlink(current), remote);
      assert.deepEqual((await fileStates(destinations)).map(row => row.mode), expectedModes);
      assert.deepEqual(await Promise.all(destinations.map(file => readFile(file))), payloads);
      assert.deepEqual(uploaded.events.filter(row => row.type === 'receive').map(row => row.mode),
        [0o400, 0o400, 0o400, 0o400], 'all uploads retain the immutable snapshot mode until preparation');
      const executed = spawnSync(destinations[1], [], { encoding: 'utf8', timeout: 2000 });
      assert.equal(executed.status, 0, executed.stderr);
      assert.equal(executed.stdout, 'application-ready\n');

      const beforeCheck = await fileStates(destinations);
      const verified = await invoke([...release, ...policy, '--verify-only', 'edge']);
      assert.equal(verified.status, 0, verified.stderr + verified.stdout);
      assert.deepEqual(verified.summary.complete_hosts, ['edge']);
      const receipt = verified.rows.find(row => row.stage === 'verify').receipt;
      assert.deepEqual(receipt.results.map(row => row.mode), expectedModes);
      assert.deepEqual(await fileStates(destinations), beforeCheck, 'verification must not chmod matching files');
      assert.ok(!verified.events.some(row => ['send', 'receive'].includes(row.type)));

      await chmod(destinations[1], 0o644);
      const mismatched = await fileStates(destinations), next = join(directory, 'another current release');
      const refused = await invoke([...release, ...policy, '--verify-only', 'edge']);
      assert.equal(refused.status, 1, refused.stderr + refused.stdout);
      assert.deepEqual(refused.summary.failed_files, [destinations[1]]);
      assert.deepEqual(await fileStates(destinations), mismatched, 'verify-only must report a mode mismatch without repairing it');
      const blocked = await invoke([...release, ...policy, '--activate-only', '--activate', next, '--expect-absent', 'edge']);
      assert.equal(blocked.status, 1, blocked.stderr + blocked.stdout);
      assert.equal(blocked.summary.activation.status, 'blocked');
      assert.deepEqual(await fileStates(destinations), mismatched, 'activate-only must not repair mismatched modes');
      await assert.rejects(access(next), { code: 'ENOENT' });
      assert.equal(await readlink(current), remote);

      await chmod(destinations[1], 0o755);
      const ready = await fileStates(destinations);
      const activated = await invoke([...release, ...policy, '--activate-only', '--activate', next, '--expect-absent', 'edge']);
      assert.equal(activated.status, 0, activated.stderr + activated.stdout);
      assert.equal(activated.summary.activation.status, 'complete');
      assert.equal(await readlink(next), remote);
      assert.deepEqual(await fileStates(destinations), ready, 'activation checks permissions without changing artifact metadata');
      assert.ok(!activated.events.some(row => ['send', 'receive'].includes(row.type)));
    });
  });

test('the checksums CLI changes only selected path modes and preserves permissions without a policy',
  { ...posix, timeout: 30000 }, async () => {
    await sourceCliFixture(async ({ directory, remote, invoke }) => {
      const sourceDir = join(directory, 'source'), checksums = join(directory, 'SHA256SUMS');
      const names = ['bin/application', 'private/application', 'share/application'];
      const destinations = names.map(name => join(remote, name)), initialModes = [0o400, 0o600, 0o640];
      const payloads = names.map(name => Buffer.from('contents for ' + name + '\n'));
      for (const [index, name] of names.entries()) {
        for (const root of [sourceDir, remote]) {
          const file = join(root, name);
          await mkdir(dirname(file), { recursive: true });
          await writeFile(file, payloads[index]);
        }
        await chmod(destinations[index], initialModes[index]);
      }
      await writeFile(checksums, names.map((name, index) => sha256(payloads[index]) + '  ' + name + '\n').join(''));
      const release = ['--checksums', checksums, '--dest', remote, '--source-dir', sourceDir, '--controller-only'];
      const before = await fileStates(destinations);
      const prepared = await invoke([...release, '--path-mode', '0755:bin/application', 'edge'], { timeout: 15000 });
      assert.equal(prepared.status, 0, prepared.stderr + prepared.stdout);
      const after = await fileStates(destinations);
      assert.deepEqual(after.map(row => row.mode), [0o755, 0o600, 0o640]);
      assert.deepEqual(after.slice(1), before.slice(1), 'same basenames in other directories must remain untouched');
      assert.ok(!prepared.events.some(row => ['send', 'receive'].includes(row.type)), 'verified bytes need no upload to apply a mode');

      await chmod(destinations[0], 0o700);
      const unconfigured = await fileStates(destinations);
      const reused = await invoke([...release, 'edge'], { timeout: 15000 });
      assert.equal(reused.status, 0, reused.stderr + reused.stdout);
      assert.deepEqual(await fileStates(destinations), unconfigured, 'omitting mode flags must preserve existing permissions');
      assert.ok(!reused.events.some(row => ['send', 'receive'].includes(row.type)));
    });
  });

test('the checksums CLI never changes modes or activates a release with corrupted content',
  { ...posix, timeout: 30000 }, async () => {
    await sourceCliFixture(async ({ directory, remote, invoke }) => {
      const sourceDir = join(directory, 'source'), checksums = join(directory, 'SHA256SUMS');
      const names = ['bin/application', 'private/application'], payloads = [Buffer.from('application\n'), Buffer.from('settings\n')];
      const destinations = names.map(name => join(remote, name)), corrupted = Buffer.from('corrupted deployed settings\n');
      for (const [index, name] of names.entries()) {
        for (const root of [sourceDir, remote]) {
          const file = join(root, name);
          await mkdir(dirname(file), { recursive: true });
          await writeFile(file, root === remote && index === 1 ? corrupted : payloads[index]);
        }
        await chmod(destinations[index], 0o400);
      }
      await writeFile(checksums, names.map((name, index) => sha256(payloads[index]) + '  ' + name + '\n').join(''));
      const before = await fileStates(destinations), current = join(directory, 'current');
      const failed = await invoke(['--checksums', checksums, '--dest', remote, '--source-dir', sourceDir,
        '--controller-only', '--file-mode', '0644', '--path-mode', '0755:bin/application',
        '--activate', current, '--expect-absent', 'edge'], { timeout: 15000 });
      assert.equal(failed.status, 1, failed.stderr + failed.stdout);
      assert.equal(failed.summary.permissions.status, 'blocked');
      assert.equal(failed.summary.activation.status, 'blocked');
      assert.deepEqual(failed.summary.failed_files, [destinations[1]]);
      assert.deepEqual(await fileStates(destinations), before, 'even a valid earlier file must not receive its requested mode');
      assert.deepEqual(await readFile(destinations[0]), payloads[0]);
      assert.deepEqual(await readFile(destinations[1]), corrupted, 'conflicting content must not be overwritten');
      assert.ok(!failed.events.some(row => ['send', 'receive'].includes(row.type)));
      await assert.rejects(access(current), { code: 'ENOENT' });
    });
  });
