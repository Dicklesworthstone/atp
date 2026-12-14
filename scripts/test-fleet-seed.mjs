import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, readFileSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { distribute, distributeRelease, fleetOptions, inspectedArtifact, pullCommand, releasePlan,
  seedFleet, verifiedReceipt, verifiedReleaseReceipt, verifyRelease, verifiedActivationReceipt,
  activateRelease, probeCommand } from '../skills/atp/scripts/fleet-seed.mjs';

const digest = 'a'.repeat(64);
const options = { seed: 'seed', file: '/srv/releases/archive', sha256: digest };
function descriptor(config = options, size = 80) {
  const name = config.file.slice(config.file.lastIndexOf('/') + 1);
  return JSON.stringify({ transfer_id: 'a1'.repeat(16), root_name: name, is_directory: false,
    total_bytes: size, merkle_root_hex: '12'.repeat(32),
    metadata: { version: 1, commitment_hex: '34'.repeat(32), entries: [] },
    entries: [{ index: 0, rel_path: name, size, sha256_hex: config.sha256 }],
    symbol_size: 1400, max_block_size: 524288, auth_key_id: 'rq-auth-sha256:0123456789abcdef' });
}
const missing = (config = options) => JSON.stringify({ event: 'atp_fleet_missing',
  source: config.file, expected_file_sha256: config.sha256, missing: true });
function receipt(donor) {
  const hosts = Array.isArray(donor) ? donor : [donor];
  return JSON.stringify({
  event: 'atp_bond_pull', transport: 'rq', transport_preference: 'ssh', descriptor_host: hosts.at(-1),
  donors: hosts.map(host => ({ host, ssh_tunnel: { live_forward_wired: true, symbol_transport: 'control-stream' } })),
  donor_hosts: hosts, verified_file_sha256: digest, receiver: { event: 'atp_bond_receive',
    transport: 'rq', committed: true, enrolled_donors: hosts.length, files: 1,
    bytes_received: 80, transfer_id: '1f'.repeat(16), committed_paths: [options.file] },
  });
}

test('an unchecked or failed host cannot seed another recipient', async () => {
  const users = ['healthy', 'wrong-pin', 'late', 'c', 'd', 'e', 'f'];
  const config = fleetOptions({ ...options, jobs: '3' }, users);
  const promoted = new Set(['seed']), uploading = new Set(), receipts = [];
  let peak = 0;
  async function pull(_, donor, host) {
    assert.ok(promoted.has(donor));
    assert.ok(!uploading.has(donor));
    uploading.add(donor);
    peak = Math.max(peak, uploading.size);
    await new Promise(resolve => setTimeout(resolve, 3));
    uploading.delete(donor);
    if (host === 'late') throw new Error('SSH exited 29');
    const value = JSON.parse(receipt(donor));
    if (host === 'wrong-pin') value.verified_file_sha256 = '0'.repeat(64);
    return JSON.stringify(value);
  }
  const result = await distribute(config, pull, row => {
    receipts.push(row);
    if (row.receipt) promoted.add(row.recipient);
  });
  assert.equal(result.failed, 2);
  assert.equal(result.committed, 5);
  assert.deepEqual(result.unstarted, []);
  assert.equal(new Set(receipts.map(r => r.recipient)).size, users.length);
  assert.ok(!receipts.some(r => ['wrong-pin', 'late'].includes(r.donor)));
  assert.ok(peak > 1 && peak <= 3);
  assert.ok(receipts.some(r => r.donor === 'healthy'));
});

test('reject unsafe paths, duplicate machines, ambiguous reports and missing commit evidence', () => {
  for (const file of ['/a/../b', '/a/./b', '/bad\nname', '/srv/', 'relative']) {
    assert.throws(() => fleetOptions({ ...options, file }, ['r']));
  }
  for (const hosts of [['user@SEED'], ['a', 'A'], ['-oProxyCommand=anything']]) {
    assert.throws(() => fleetOptions(options, hosts));
  }
  assert.throws(() => verifiedReceipt(receipt('seed') + '\n' + receipt('seed'), 'seed', digest));
  for (const edit of [r => { delete r.verified_file_sha256; }, r => { r.receiver.committed = false; },
      r => { r.descriptor_host = 'other'; }, r => { r.receiver.files = 2; },
      r => { r.donors[0].ssh_tunnel.symbol_transport = 'udp'; }, r => { r.receiver.transfer_id = 'a'; }]) {
    const r = JSON.parse(receipt('seed')); edit(r);
    assert.throws(() => verifiedReceipt(JSON.stringify(r), 'seed', digest));
  }
});

test('artifact byte limits preserve the default and bind commands, inspections, and commit receipts', async () => {
  assert.equal(fleetOptions(options, ['r']).maxBytes, 4294967296);
  for (const maxBytes of ['-1', '1.5', '9007199254740992', '1e6', '', ' 4', '4 ', null, false]) {
    assert.throws(() => fleetOptions({ ...options, maxBytes }, ['r']), /--max-bytes/);
  }
  const large = fleetOptions({ ...options, maxBytes: '8589934592' }, ['r']);
  assert.equal(large.maxBytes, 8589934592);
  assert.match(pullCommand(large, 'seed'), /'--max-bytes' '8589934592'/);
  assert.equal(fleetOptions({ ...options, maxBytes: '9007199254740991' }, ['r']).maxBytes,
    Number.MAX_SAFE_INTEGER);
  const empty = fleetOptions({ ...options, maxBytes: '0' }, ['r']);
  assert.equal(inspectedArtifact(descriptor(empty, 0), empty).verification.bytes, 0);
  assert.throws(() => inspectedArtifact(descriptor(empty, 1), empty), /--max-bytes 0/);
  const report = JSON.parse(receipt('seed'));
  report.receiver.bytes_received = 0;
  assert.equal(verifiedReceipt(JSON.stringify(report), 'seed', digest, undefined, 0).bytes_received, 0);
  report.receiver.bytes_received = 4294967297;
  assert.throws(() => verifiedReceipt(JSON.stringify(report), 'seed', digest), /--max-bytes 4294967296/);
  assert.equal(verifiedReceipt(JSON.stringify(report), 'seed', digest, undefined, large.maxBytes).bytes_received,
    report.receiver.bytes_received);
  assert.throws(() => inspectedArtifact(descriptor(options, 4294967297), options), /--max-bytes 4294967296/);
  assert.equal(inspectedArtifact(descriptor(large, 4294967297), large).verification.bytes, 4294967297);

  const bounded = fleetOptions({ ...options, maxBytes: '79' }, ['oversized', 'small']);
  const donors = [], rows = [];
  const summary = await distribute(bounded, (_, donor, recipient) => {
    donors.push(donor);
    const report = JSON.parse(receipt(donor));
    if (recipient === 'small') report.receiver.bytes_received = 79;
    return JSON.stringify(report);
  }, row => rows.push(row));
  assert.deepEqual([summary.committed, summary.failed], [1, 1]);
  assert.deepEqual(donors, ['seed', 'seed'], 'oversized receipts cannot authorize another donor');
  assert.match(rows[0].error, /--max-bytes 79/);
});

test('source bandwidth reserves a fixed share for every permitted concurrent controller upload', async () => {
  const local = { ...options, source: '/tmp/release', sourceBwlimit: '1001', jobs: '4' };
  const config = (extra, hosts = ['a', 'b', 'c']) => fleetOptions({ ...local, ...extra }, hosts);
  assert.deepEqual([config({}).sourceBwlimit, config({}).sourceUploadSlots], [1001, 1]);
  assert.equal(config({ seed: ['x', 'y'] }).sourceUploadSlots, 2);
  assert.equal(config({ seed: ['x', 'y', 'z'], jobs: '2' }).sourceUploadSlots, 2);
  assert.equal(config({ seed: undefined }).sourceUploadSlots, 1);
  assert.equal(config({ seed: undefined, donorsPerTransfer: '3', minDonors: '2' }).sourceUploadSlots, 2);
  assert.equal(config({ seed: undefined, sourceFallbackAfter: '2' }).sourceUploadSlots, 3);
  assert.equal(config({ seed: undefined, controllerOnly: true }).sourceUploadSlots, 3);
  assert.equal(config({ seed: undefined, controllerOnly: true, jobs: '2' }).sourceUploadSlots, 2);
  assert.equal(config({ bwlimit: '37' }).bwlimit, 37);
  for (const sourceBwlimit of ['0', '-1', '0.5', '9007199254740992', '1e3', ' ', false, null]) {
    assert.throws(() => config({ sourceBwlimit }), /--source-bwlimit/);
  }
  assert.throws(() => config({ source: undefined }), /--source-bwlimit/);
  assert.throws(() => config({ seed: ['x', 'y'], sourceBwlimit: '1' }), /source upload slot/);
  const dir = mkdtempSync(join(tmpdir(), 'atp-release-cap-'));
  const checksums = join(dir, 'SHA256SUMS');
  writeFileSync(checksums, digest + '  artifact\n');
  const plan = await releasePlan({ checksums, dest: '/srv/release', sourceDir: dir,
    sourceBwlimit: '501', controllerOnly: true, jobs: '2' }, ['a', 'b', 'c']);
  assert.equal(plan.config.sourceUploadSlots, 2);
  assert.equal(plan.config.sourceBwlimit, 501);
});

test('bonded blocks fit the pinned codec across size boundaries and shrink after verification', async () => {
  const ceiling = 256 * 56_403 * 1400;
  const config = fleetOptions({ ...options, maxBytes: Number.MAX_SAFE_INTEGER }, ['first', 'second']);
  const block = cfg => Number(pullCommand(cfg, 'seed').match(/'--max-block-size' '(\d+)'/)[1]);
  for (const artifactBytes of [0, 1, 128 * 1024 ** 2, 128 * 1024 ** 2 + 1, 2 ** 32, 2 ** 33, ceiling]) {
    const size = block({ ...config, artifactBytes });
    assert.equal(size, Math.max(524288, Math.ceil(artifactBytes / 256)));
    assert.ok(Math.ceil(artifactBytes / size) <= 256);
    assert.ok(Math.ceil(size / 1400) <= 56_403);
  }
  assert.equal(block(config), ceiling / 256);
  assert.throws(() => block({ ...config, artifactBytes: ceiling + 1 }), /bonded file limit/);
  const blocks = [];
  const summary = await distribute(fleetOptions(options, ['one', 'two']), (cfg, donor) => {
    blocks.push(block(cfg));
    return receipt(donor);
  }, () => {});
  assert.deepEqual(blocks, [16777216, 524288]);
  assert.equal(summary.committed, 2);
});

test('promotion binds the committed path and byte count to verified inventory', async () => {
  const config = fleetOptions({ ...options, resume: true, jobs: 1 }, ['holder', 'bad-size', 'bad-path', 'ok']);
  const rows = [];
  const summary = await distribute(config, (cfg, donor, host) => {
    assert.equal(cfg.artifactBytes, 80);
    assert.ok(['holder', 'seed'].includes(donor));
    const report = JSON.parse(receipt(donor));
    if (host === 'bad-size') report.receiver.bytes_received++;
    if (host === 'bad-path') report.receiver.committed_paths = [options.file + '.old'];
    return JSON.stringify(report);
  }, row => rows.push(row), undefined, (_, host) => host === 'holder' ? descriptor() : missing());
  assert.deepEqual([summary.committed, summary.failed], [1, 2]);
  assert.match(rows.find(r => r.recipient === 'bad-size').error, /byte count/);
  assert.match(rows.find(r => r.recipient === 'bad-path').error, /committed pull/);
  for (const paths of [undefined, [], options.file, [options.file, options.file]]) {
    const report = JSON.parse(receipt('seed'));
    report.receiver.committed_paths = paths;
    assert.throws(() => verifiedReceipt(JSON.stringify(report), 'seed', digest, undefined, 80, options.file));
  }
});

test('abort stops scheduling recipients even when the active pull completes', async () => {
  const controller = new AbortController(), rows = [];
  const result = await distribute(fleetOptions(options, ['r1','r2','r3']), (_, donor) => {
    controller.abort(); return receipt(donor);
  }, r => rows.push(r), controller.signal);
  assert.equal(rows.length, 1);
  assert.deepEqual(result.unstarted, ['r2','r3']);
});

test('contradictory success evidence never promotes a recipient into the donor pool', async () => {
  for (const scope of ['aggregate', 'receiver']) {
    for (const field of ['error', 'reason', 'receipt_error', 'cleanup_error', 'post_receive_error']) {
      for (const value of ['verification failed', '', false, 0, {}]) {
        const report = JSON.parse(receipt('seed'));
        (scope === 'receiver' ? report.receiver : report)[field] = value;
        assert.throws(() => verifiedReceipt(JSON.stringify(report), 'seed', digest), /committed pull/);
      }
    }
    for (const field of ['committed', 'sha_ok', 'merkle_ok']) {
      for (const value of [false, null, 1, 'true']) {
        const report = JSON.parse(receipt('seed'));
        (scope === 'receiver' ? report.receiver : report)[field] = value;
        assert.throws(() => verifiedReceipt(JSON.stringify(report), 'seed', digest), /committed pull/);
      }
    }
  }
  const rows = [], donors = [];
  const result = await distribute(fleetOptions(options, ['bad', 'good']), (_, donor, host) => {
    donors.push(donor);
    const report = JSON.parse(receipt(donor));
    if (host === 'bad') report.receiver.sha_ok = false;
    else report.donors[0].exit_ok = false; // A donor's late exit cannot undo the receiver's commit.
    return JSON.stringify(report);
  }, row => rows.push(row));
  assert.deepEqual(donors, ['seed', 'seed']);
  assert.deepEqual([result.committed, result.failed], [1, 1]);
  assert.ok(rows[0].error);
  assert.ok(rows[1].receipt);
});

test('ambiguous JSON fails closed, including escaped duplicate fields in nested receipts', () => {
  const good = receipt('seed');
  for (const output of [
    good.replace('"committed":true', '"committed":false,"committed":true'),
    good.replace('"committed":true', '"comm\\u0069tted":false,"committed":true'),
    good.replace('"transport":"rq"', '"transport":"tcp","transport":"rq"'),
    good.replace('"verified_file_sha256":', '"verified_file_sha256":"wrong","verified_file_sha256":'),
  ]) assert.throws(() => verifiedReceipt(output, 'seed', digest), /duplicate JSON field/);
  const report = JSON.parse(good);
  report.note = 'text with {"committed": false, "committed": true} and an escaped quote "';
  report.receiver.reason = null;
  report.receiver.sha_ok = true;
  assert.equal(verifiedReceipt(JSON.stringify(report), 'seed', digest).bytes_received, 80);
});

test('multi-donor receipts bind every wired leg and the descriptor to the selected set', () => {
  const donors = ['a', 'b', 'c'];
  const good = JSON.parse(receipt(donors));
  good.donors.reverse();
  assert.equal(verifiedReceipt(JSON.stringify(good), donors, digest).bytes_received, 80);
  for (const edit of [
    r => { r.descriptor_host = 'stale'; },
    r => { r.donor_hosts[1] = 'stale'; },
    r => { r.donors[1].host = 'stale'; },
    r => { r.donors[1].host = 'a'; },
    r => { r.donor_hosts[1] = 'a'; },
    r => { r.donors.pop(); },
    r => { delete r.donors[1].ssh_tunnel; },
    r => { r.donors[1].ssh_tunnel.live_forward_wired = false; },
    r => { r.donors[1].ssh_tunnel.symbol_transport = 'udp'; },
    r => { r.receiver.enrolled_donors--; },
  ]) {
    const r = JSON.parse(receipt(donors));
    edit(r);
    assert.throws(() => verifiedReceipt(JSON.stringify(r), donors, digest), /committed pull/);
  }
});

test('parallel recipients each get a slot, with spare capacity used for bonding', async () => {
  const seeds = ['a', 'b', 'c', 'd', 'e'];
  const config = fleetOptions({ ...options, seed: seeds, jobs: '2', donorsPerTransfer: '3' },
    ['first', 'slow', 'bad', 'last']);
  const activeDonors = new Set(), groups = new Map(), rows = [];
  let unblock;
  const gate = new Promise(resolve => { unblock = resolve; });
  async function pull(_, donor, host) {
    const group = [].concat(donor);
    assert.ok(!groups.has(host)); // No unsafe retry of a failed transfer.
    groups.set(host, group);
    for (const h of group) {
      assert.ok(!activeDonors.has(h), h + ' lent to two active recipients');
      activeDonors.add(h);
    }
    if (host === 'slow') await gate;
    if (host === 'last') unblock();
    for (const h of group) activeDonors.delete(h);
    const r = JSON.parse(receipt(group));
    if (host === 'bad') delete r.donors.at(-1).ssh_tunnel;
    return JSON.stringify(r);
  }
  const result = await distribute(config, pull, r => rows.push(r));
  assert.deepEqual(groups.get('first'), ['a', 'b', 'c']);
  assert.deepEqual(groups.get('slow'), ['d', 'e']);
  assert.equal(groups.get('bad').length, 3);
  assert.equal(groups.get('last').length, 3);
  assert.ok(!groups.get('last').includes('bad'));
  assert.ok(groups.get('last').some(h => groups.get('bad').includes(h)));
  assert.ok(rows.every(r => r.donor === r.donors[0] && r.donors.length === groups.get(r.recipient).length));
  assert.deepEqual([result.committed, result.failed], [3, 1]);
});

test('one donor can supply two recipients concurrently and splits a single upload budget', async () => {
  for (const uploadsPerDonor of ['0', '1.5', '129', '']) {
    assert.throws(() => fleetOptions({ ...options, uploadsPerDonor }, ['r']), /uploads-per-donor/);
  }
  assert.throws(() => fleetOptions({ ...options, uploadsPerDonor: '3', bwlimit: '2' }, ['r']), /bwlimit/);
  const config = fleetOptions({ ...options, jobs: '4', uploadsPerDonor: '2', bwlimit: '101' },
    ['a', 'b', 'c', 'd', 'e', 'f']);
  const live = new Map(), verified = new Set(['seed']), rows = [];
  let peak = 0, initial = 0;
  const summary = await distribute(config, async (cfg, donor, host) => {
    assert.ok(verified.has(donor));
    assert.match(pullCommand(cfg, donor), /'--bwlimit' '50'/);
    if (verified.size === 1) initial++;
    live.set(donor, (live.get(donor) ?? 0) + 1);
    peak = Math.max(peak, live.get(donor));
    await new Promise(resolve => setTimeout(resolve, 2));
    live.set(donor, live.get(donor) - 1);
    if (host === 'a') throw new Error('disconnected');
    return receipt(donor);
  }, row => {
    rows.push(row);
    if (row.receipt) verified.add(row.recipient);
  });
  assert.equal(peak, 2);
  assert.ok(initial >= 2);
  assert.ok(rows.some(row => row.donor !== 'seed'));
  assert.ok(!rows.some(row => row.donor === 'a'));
  assert.deepEqual([summary.committed, summary.failed, summary.unstarted], [5, 1, []]);
  assert.ok([...live.values()].every(n => n === 0));
});

test('parallel donor slots cannot substitute for different hosts and retire on cancellation', async () => {
  const base = { ...options, jobs: 4, donorsPerTransfer: 3, uploadsPerDonor: 2, minDonors: 2 };
  const blocked = await distribute(fleetOptions(base, ['r']), () => assert.fail('only one donor'), () => {});
  assert.deepEqual(blocked.unstarted, ['r']);
  const cfg = fleetOptions({ ...base, seed: ['a', 'b'] }, ['first', 'second', 'third']);
  const controller = new AbortController();
  const started = [];
  const result = await distribute(cfg, async (_, group, recipient) => {
    started.push(recipient);
    assert.deepEqual(group, ['a', 'b']);
    controller.abort();
    await Promise.resolve();
    return JSON.stringify(minimumReceipt(group, 2));
  }, () => {}, controller.signal);
  assert.deepEqual(started, ['first', 'second']);
  assert.deepEqual([result.committed, result.failed, result.unstarted], [2, 0, ['third']]);
});

test('all available seeds serve independent recipients before any extra donor is reserved', async () => {
  const seeds = ['first', 'second', 'third'];
  const config = fleetOptions({ ...options, seed: seeds, donorsPerTransfer: '8' }, ['a', 'b', 'c']);
  const used = [];
  await distribute(config, (_, donor) => { used.push(donor); return receipt(donor); }, () => {});
  assert.deepEqual(used, seeds);
  for (const seed of [[], ['seed', 'root@SEED'], ['other', 'r']]) {
    assert.throws(() => fleetOptions({ ...options, seed }, ['r']));
  }
  for (const donorsPerTransfer of ['0', '-1', '1.5', '1025']) {
    assert.throws(() => fleetOptions({ ...options, donorsPerTransfer }, ['r']));
  }
});

test('resume accepts only exact regular-file descriptors or explicit bound absence', () => {
  const config = fleetOptions({ ...options, resume: true }, ['r']);
  assert.equal(inspectedArtifact(descriptor(config), config).state, 'already_present');
  assert.equal(inspectedArtifact(descriptor(config, 0), config).verification.bytes, 0);
  assert.deepEqual(inspectedArtifact(missing(config), config), { state: 'absent' });
  assert.throws(() => fleetOptions({ ...options, resume: 'true' }, ['r']));
  for (const edit of [
    r => { r.is_directory = true; }, r => { r.root_name = 'other'; },
    r => { r.entries[0].rel_path = 'other'; }, r => { r.entries[0].sha256_hex = 'b'.repeat(64); },
    r => { r.entries[0].index = 1; }, r => { r.entries[0].size++; },
    r => { r.total_bytes = -1; }, r => { r.total_bytes = 2 ** 53; },
    r => { r.entries.push(r.entries[0]); }, r => { r.entries = {}; },
    r => { delete r.metadata; }, r => { r.metadata.entries.push({ kind: 'symlink' }); },
    r => { r.metadata.directories = { entries: [] }; }, r => { r.metadata.version = 2; },
    r => { r.metadata.commitment_hex = 'not-a-commitment'; },
    r => { r.transfer_id = 'x'.repeat(32); }, r => { r.merkle_root_hex = ''; },
    r => { r.symbol_size = 0; }, r => { r.max_block_size = 1.5; },
    r => { delete r.auth_key_id; }, r => { r.error = 'failed'; },
    r => { r.entries[0].sha_ok = false; }, r => { r.missing = true; },
    r => { r.receiver = { committed: false }; }, r => { r.receipt = {}; },
  ]) {
    const r = JSON.parse(descriptor(config)); edit(r);
    assert.throws(() => inspectedArtifact(JSON.stringify(r), config));
  }
  for (const edit of [
    r => { r.source += '.other'; }, r => { r.expected_file_sha256 = '0'.repeat(64); },
    r => { r.missing = false; }, r => { r.error = 'denied'; },
    r => { r.entries = []; }, r => { r.receiver = { committed: true }; },
    r => { r.committed = true; }, r => { r.receipt = { committed: true }; },
    r => { r.verified_file_sha256 = digest; }, r => { r.metadata = {}; },
  ]) {
    const r = JSON.parse(missing(config)); edit(r);
    assert.throws(() => inspectedArtifact(JSON.stringify(r), config));
  }
  for (const output of ['null', '{}', descriptor() + '\n{}',
    descriptor().replace('"is_directory":false', '"is_directory":true,"is_directory":false'),
    missing().replace('"missing":true', '"missing":false,"missing":true')]) {
    assert.throws(() => inspectedArtifact(output, config));
  }
});

test('discovery builds a fresh ordered inventory and cascades only from verified hosts', async () => {
  const hosts = ['need1', 'holder', 'stale', 'need2', 'denied', 'need3'];
  const scan = { file: options.file, sha256: digest, jobs: '2' };
  for (const flags of [{ seed: 'seed' }, { resume: true }, { inventory: true }]) {
    assert.throws(() => fleetOptions({ ...scan, discover: true, ...flags }, hosts));
  }
  assert.throws(() => fleetOptions({ ...scan, inventory: true }, []));
  assert.throws(() => fleetOptions({ ...scan, inventory: true, source: '/tmp/release' }, hosts));
  assert.throws(() => fleetOptions({ ...scan, discover: true }, ['host', 'x@HOST']));
  const never = () => assert.fail('unexpected transfer');
  const inventory = fleetOptions({ ...scan, inventory: true }, hosts);
  const discover = fleetOptions({ ...scan, discover: true }, hosts);
  let inspected = 0;
  async function probe(config, host) {
    if (host === 'need1') await new Promise(resolve => setTimeout(resolve, 5));
    inspected++;
    if (host === 'denied') throw new Error('unavailable');
    if (host === 'stale') return descriptor({ ...config, sha256: '0'.repeat(64) });
    return host === 'holder' ? descriptor() : missing();
  }
  const report = await distribute(inventory, never, () => {}, undefined, probe);
  assert.deepEqual(report, { event: 'atp_fleet_inventory', file: options.file, sha256: digest,
    donors: ['holder'], missing: ['need1', 'need2', 'need3'], rejected: ['stale', 'denied'], bytes: 80,
    failed: 2, unstarted: [] });
  const rows = [], donors = [];
  const summary = await distribute(discover, (_, donor, host) => {
    assert.equal(inspected, hosts.length * 2);
    assert.ok(report.missing.includes(host));
    assert.ok(donor === 'holder' || rows.some(r => r.recipient === donor && r.receipt));
    donors.push(donor);
    return receipt(donor);
  }, row => rows.push(row), undefined, probe);
  assert.deepEqual(rows.find(row => row.event === 'atp_fleet_inventory'), report);
  assert.ok(donors.includes('need1'));
  assert.deepEqual([summary.already_present, summary.committed, summary.failed], [1, 3, 2]);
  const empty = await distribute(discover, never, () => {}, undefined, () => missing());
  assert.deepEqual(empty.unstarted, hosts);
  assert.match(empty.unstarted_reason, /at least 1.*only 0/);
  const aborted = new AbortController();
  aborted.abort();
  const stopped = await distribute(inventory, never, () => {}, aborted.signal, never);
  assert.deepEqual(stopped.unstarted, hosts);
});

test('resume reuses verified hosts as donors, bounds probes and never transfers to conflicted hosts', async () => {
  const hosts = ['present', 'missing1', 'mismatch', 'unavailable', 'missing2', 'missing3'];
  const config = fleetOptions({ ...options, resume: true, jobs: '2' }, hosts);
  const rows = [], pulls = [], probing = new Set();
  let peak = 0, probes = 0;
  async function probe(_, host) {
    probing.add(host);
    peak = Math.max(peak, probing.size);
    await new Promise(resolve => setTimeout(resolve, 3));
    probing.delete(host);
    probes++;
    if (host === 'present') return descriptor(config);
    if (host === 'mismatch') return descriptor({ ...config, sha256: 'b'.repeat(64) });
    if (host === 'unavailable') throw new Error('inspection denied');
    return missing(config);
  }
  const result = await distribute(config, (_, donor, host) => {
    assert.equal(probes, hosts.length);
    assert.equal(probing.size, 0);
    pulls.push({ donor, host });
    return receipt(donor);
  }, row => rows.push(row), undefined, probe);
  assert.equal(peak, 2);
  assert.deepEqual(pulls.map(p => p.host), ['missing1', 'missing2', 'missing3']);
  assert.ok(pulls.some(p => p.donor === 'present'));
  assert.ok(!pulls.some(p => ['mismatch', 'unavailable'].includes(p.donor)));
  assert.equal(rows.filter(r => r.status === 'already_present').length, 1);
  assert.deepEqual([result.committed, result.already_present, result.failed, result.unstarted.length], [3, 1, 2, 0]);
  assert.equal(new Set(rows.map(row => row.recipient)).size, hosts.length);
});

test('resume of a complete fleet makes no transfers and cancellation drains probes before returning', async () => {
  const config = fleetOptions({ ...options, resume: true, jobs: '2' }, ['one', 'two', 'three', 'four']);
  const neverPull = () => assert.fail('a reused or uninspected recipient must not be transferred');
  const complete = await distribute(config, neverPull, () => {}, undefined, () => descriptor());
  assert.deepEqual([complete.committed, complete.already_present, complete.failed], [0, 4, 0]);
  const controller = new AbortController(), seen = [], rows = [];
  let drained = false;
  const interrupted = await distribute(config, neverPull, row => rows.push(row), controller.signal, async (_, host) => {
    seen.push(host);
    if (host === 'one') { controller.abort(); return missing(); }
    await new Promise(resolve => setTimeout(resolve, 5));
    drained = true;
    return descriptor();
  });
  assert.equal(drained, true);
  assert.deepEqual(seen, ['one', 'two']);
  assert.deepEqual(interrupted.unstarted, ['one', 'three', 'four']);
  assert.deepEqual([interrupted.committed, interrupted.already_present, interrupted.failed], [0, 1, 0]);
  assert.equal(rows.length, 1);
});

function minimumReceipt(donor, minimum, skipped = []) {
  const report = JSON.parse(receipt(donor));
  report.minimum_donors = minimum;
  report.donors = report.donors.map(leg => skipped.includes(leg.host)
    ? { host: leg.host, stage: 'launch', exit_ok: false, error: 'donor unavailable' }
    : { ...leg, transport: 'ssh', exit_ok: true });
  report.receiver.enrolled_donors -= skipped.length;
  return report;
}

test('explicit UDP routes bind each probe and SSH fallback to one authorized receiver', async () => {
  const ip = '100.80.0.1', control = ip + ':38123';
  const donors = ['a', 'b', 'c'];
  const base = { ...options, seed: donors, minDonors: '2', donorsPerTransfer: '3' };
  for (const allowUdp of ['other=' + ip, 'r=0.0.0.0', 'r=127.0.0.1', 'r=224.1.1.1',
    'r=host', 'r=10.0.0.1:9000', 'r=10.0.0.1=other', ['r=' + ip, 'r=10.1.2.3']]) {
    assert.throws(() => fleetOptions({ ...base, allowUdp }, ['r']), /allow-udp/);
  }
  const config = fleetOptions({ ...base, allowUdp: ['r=' + ip] }, ['r']);
  assert.match(pullCommand(config, donors, 'r'), /'--transport' 'auto' '--listen' '100\.80\.0\.1:0'/);
  assert.match(pullCommand(config, donors, 'other'), /'--transport' 'ssh' '--listen' '127\.0\.0\.1:0'/);
  function mixed() {
    const report = minimumReceipt(donors, 2, ['c']);
    report.transport_preference = 'auto';
    report.control_advertise = control;
    report.donors[2].stage = 'path_probe';
    for (const [i, leg] of report.donors.slice(0, 2).entries()) {
      leg.path_probes = [{ transport: 'tailscale', control_addr: control, result: {
        udp_reachable: i === 0, receiver_endpoints: [ip + ':5001', ip + ':5002'],
        confirmed_endpoints: i === 0 ? 2 : 0, reason: i === 0 ? null : 'probe timed out' } }];
      if (i === 0) {
        leg.transport = 'tailscale';
        leg.dial = control;
        delete leg.ssh_tunnel;
      } else {
        leg.dial = '127.0.0.1:38123';
        Object.assign(leg.ssh_tunnel, { local_port: 38123, donor_dial: leg.dial, receiver_endpoint: control });
      }
    }
    return report;
  }
  const check = report => verifiedReceipt(JSON.stringify(report), donors, digest, 2, 80, options.file, ip);
  const rows = [];
  const summary = await distribute(config, () => JSON.stringify(mixed()), row => rows.push(row));
  assert.equal(summary.committed, 1);
  assert.deepEqual(rows[0].receipt.routes, [{ host: 'a', transport: 'tailscale' }, { host: 'b', transport: 'ssh' }]);
  assert.equal(rows[0].receipt.skipped_donors[0].stage, 'path_probe');
  const direct = mixed();
  direct.donors[0].transport = direct.donors[0].path_probes[0].transport = 'direct';
  assert.equal(check(direct).routes[0].transport, 'direct');
  assert.throws(() => verifiedReceipt(JSON.stringify(direct), donors, digest, 2));
  for (const edit of [
    r => { r.transport_preference = 'ssh'; }, r => { r.control_advertise = '10.0.0.1:38123'; },
    r => { r.donors[0].dial = ip + ':1'; }, r => { r.donors[0].path_probes.length = 0; },
    r => { r.donors[0].path_probes[0].result.confirmed_endpoints = 1; },
    r => { r.donors[0].path_probes[0].result.receiver_endpoints[1] = ip + ':5001'; },
    r => { r.donors[0].path_probes[0].result.receiver_endpoints[1] = '10.0.0.1:5002'; },
    r => { r.donors[0].path_probes[0].result.reason = 'timeout'; },
    r => { r.donors[1].path_probes[0].result.udp_reachable = true; },
    r => { r.donors[1].ssh_tunnel.receiver_endpoint = '127.0.0.1:38123'; },
    r => { r.donors[1].ssh_tunnel.local_port++; },
    r => { r.donors[1].ssh_tunnel.live_forward_wired = false; },
  ]) {
    const r = mixed();
    edit(r);
    assert.throws(() => check(r), /committed pull/);
  }
});

test('minimum donor receipts bind the threshold, launched SSH legs and exact skipped outcomes', () => {
  const donors = ['a', 'b', 'c'];
  const report = minimumReceipt(donors, 2, ['c']);
  // The reference donor can provide its descriptor and then fail to launch.
  assert.equal(report.descriptor_host, 'c');
  const confirmed = verifiedReceipt(JSON.stringify(report), donors, digest, 2);
  assert.equal(confirmed.enrolled_donors, 2);
  assert.deepEqual(confirmed.skipped_donors.map(leg => leg.host), ['c']);
  assert.throws(() => verifiedReceipt(JSON.stringify(report), donors, digest));
  report.donors[0].exit_ok = false;
  assert.equal(verifiedReceipt(JSON.stringify(report), donors, digest, 2).bytes_received, 80);

  for (const edit of [
    r => { delete r.minimum_donors; }, r => { r.minimum_donors = 1; },
    r => { r.receiver.enrolled_donors = 1; }, r => { r.receiver.enrolled_donors = 3; },
    r => { r.receiver.enrolled_donors = 2.5; }, r => { r.receiver.enrolled_donors = '2'; },
    r => { r.donors[2].stage = 'after_commit'; }, r => { r.donors[2].exit_ok = true; },
    r => { r.donors[2].error = ''; }, r => { r.donors[2].error = null; },
    r => { r.donors[2].report = { committed: true }; },
    r => { r.donors[2].ssh_tunnel = r.donors[0].ssh_tunnel; },
    r => { r.donors[0].transport = 'ip'; }, r => { delete r.donors[0].transport; },
    r => { r.donors[0].ssh_tunnel.symbol_transport = 'udp'; },
    r => { r.donors[2].host = 'unrequested'; },
  ]) {
    const invalid = minimumReceipt(donors, 2, ['c']);
    edit(invalid);
    assert.throws(() => verifiedReceipt(JSON.stringify(invalid), donors, digest, 2), /committed pull/);
  }
  for (const minimum of [0, -1, 4, 1.5, '2', null]) {
    assert.throws(() => verifiedReceipt(JSON.stringify(report), donors, digest, minimum));
  }
  for (const minDonors of ['0', '-1', '1.5', '3', '9007199254740993']) {
    assert.throws(() => fleetOptions({ ...options, donorsPerTransfer: '2', minDonors }, ['r']));
  }
  for (const bwlimit of ['0', '-1', '1.5', '9007199254740992', '1e6']) {
    assert.throws(() => fleetOptions({ ...options, bwlimit }, ['r']));
  }
  assert.equal(fleetOptions({ ...options, bwlimit: '9007199254740991' }, ['r']).bwlimit,
    Number.MAX_SAFE_INTEGER);
  assert.equal(fleetOptions(options, ['r']).minDonors, undefined);
});

test('minimum donor scheduling reserves complete groups and waits for active capacity', async () => {
  const seeds = ['a', 'b', 'c', 'd', 'e'];
  const config = fleetOptions({ ...options, seed: seeds, jobs: '3', donorsPerTransfer: '4', minDonors: '2' },
    ['first', 'second', 'third', 'fourth']);
  const uploading = new Set(), groups = new Map(), promoted = new Set(seeds);
  let releaseFirst;
  const holdFirst = new Promise(resolve => { releaseFirst = resolve; });
  const result = await distribute(config, async (_, donor, recipient) => {
    const hosts = [].concat(donor);
    assert.ok(hosts.length >= 2 && hosts.length <= 4);
    assert.ok(hosts.every(host => promoted.has(host) && !uploading.has(host)));
    hosts.forEach(host => uploading.add(host));
    groups.set(recipient, hosts);
    if (recipient === 'first') await holdFirst;
    if (recipient === 'third') releaseFirst();
    hosts.forEach(host => uploading.delete(host));
    return JSON.stringify(minimumReceipt(hosts, 2));
  }, row => { if (row.receipt) promoted.add(row.recipient); });
  assert.equal(groups.get('first').length, 3);
  assert.equal(groups.get('second').length, 2);
  assert.ok(groups.get('third').includes('second'));
  assert.deepEqual([result.committed, result.failed, result.unstarted.length], [4, 0, 0]);
  assert.equal(uploading.size, 0);

  const insufficient = fleetOptions({ ...options, donorsPerTransfer: '3', minDonors: '2' }, ['x', 'y']);
  const waiting = await distribute(insufficient, () => assert.fail('must not lower the minimum'), () => {});
  assert.deepEqual(waiting.unstarted, ['x', 'y']);
  assert.match(waiting.unstarted_reason, /at least 2.*only 1/);
  const resumed = await distribute({ ...insufficient, resume: true }, (_, donor) => {
    assert.deepEqual(donor, ['seed', 'x']);
    return JSON.stringify(minimumReceipt(donor, 2));
  }, () => {}, undefined, (_, host) => host === 'x' ? descriptor() : missing());
  assert.deepEqual([resumed.already_present, resumed.committed, resumed.unstarted.length], [1, 1, 0]);
});

test('cancellation drains started donor groups without lowering the minimum or starting waiting hosts', async () => {
  const config = fleetOptions({ ...options, seed: ['a', 'b', 'c', 'd'], jobs: '2',
    donorsPerTransfer: '3', minDonors: '2' }, ['first', 'second', 'waiting']);
  const controller = new AbortController(), started = [];
  let drained = false;
  const result = await distribute(config, async (_, donor, recipient) => {
    started.push(recipient);
    assert.equal(donor.length, 2);
    if (recipient === 'first') {
      controller.abort();
      return JSON.stringify(minimumReceipt(donor, 2));
    }
    await new Promise(resolve => setTimeout(resolve, 5));
    drained = true;
    throw new Error('cancelled');
  }, () => {}, controller.signal);
  assert.equal(drained, true);
  assert.deepEqual(started, ['first', 'second']);
  assert.deepEqual([result.committed, result.failed, result.unstarted], [1, 1, ['waiting']]);
  assert.equal(result.unstarted_reason, undefined);
});

test('CLI uses a probed UDP route only on an explicitly mapped host', () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-fleet-route-'));
  const script = fileURLToPath(new URL('../skills/atp/scripts/fleet-seed.mjs', import.meta.url));
  writeFileSync(join(dir, 'ssh'), [
    '#!/usr/bin/env node',
    "const words = process.argv.at(-1).match(/'[^']*'/g).map(s => s.slice(1, -1));",
    "const arg = key => words[words.indexOf(key) + 1];",
    "const udp = process.argv.at(-2) === 'lan';",
    "if (arg('--transport') !== (udp ? 'auto' : 'ssh') || arg('--listen') !== (udp ? '10.8.0.2:0' : '127.0.0.1:0')) process.exit(23);",
    "const host = arg('--donors'), addr = '10.8.0.2:32010';",
    "const leg = udp ? {host, transport:'direct', exit_ok:true, dial:addr, path_probes:[{transport:'direct',",
    "  control_addr:addr, result:{udp_reachable:true, confirmed_endpoints:1, receiver_endpoints:['10.8.0.2:31900']}}]}",
    "  : {host,transport:'ssh',exit_ok:true,ssh_tunnel:{live_forward_wired:true,symbol_transport:'control-stream'}};",
    "console.log(JSON.stringify({event:'atp_bond_pull', transport:'rq', transport_preference:arg('--transport'),",
    "  control_advertise:udp ? addr : '127.0.0.1:32010', donor_hosts:[host], minimum_donors:1, descriptor_host:host,",
    "  donors:[leg], verified_file_sha256:arg('--expect-file-sha256'), receiver:{event:'atp_bond_receive',",
    "  transport:'rq', committed:true, files:1, bytes_received:80, enrolled_donors:1,",
    "  committed_paths:[words.at(-2)], transfer_id:'ab'.repeat(16)}}));",
  ].join('\n'), { mode: 0o700 });
  const result = spawnSync(process.execPath, [script, '--seed', 'seed', '--file', options.file, '--sha256', digest,
    '--allow-udp', 'lan=10.8.0.2', 'lan', 'tunnel'], { encoding: 'utf8', timeout: 30000,
    env: { ...process.env, PATH: dir + ':' + process.env.PATH } });
  assert.equal(result.status, 0, result.stderr + result.stdout);
  const [lan, tunnel, summary] = result.stdout.trim().split('\n').map(JSON.parse);
  assert.deepEqual(lan.receipt.routes, [{ host: 'seed', transport: 'direct' }]);
  assert.equal(tunnel.receipt.routes, undefined);
  assert.equal(summary.committed, 2);
});

test('minimum donor CLI cascades real fixture bytes, forwards bandwidth, and rejects unsafe subsets', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-fleet-minimum-'));
  const atp = join(dir, 'atp'), attempts = join(dir, 'attempts');
  const script = fileURLToPath(new URL('../skills/atp/scripts/fleet-seed.mjs', import.meta.url));
  const leaf = 'release.bin', file = '/srv/releases/' + leaf;
  const bytes = Buffer.from(Array.from({ length: 32971 }, (_, index) => index % 241));
  const sha256 = createHash('sha256').update(bytes).digest('hex');
  for (const host of ['a', 'b', 'offline', 'one', 'two', 'three']) mkdirSync(join(dir, host));
  for (const host of ['a', 'b']) writeFileSync(join(dir, host, leaf), bytes);
  writeFileSync(attempts, '');
  writeFileSync(join(dir, 'ssh'), '#!/bin/sh\nset -eu\nwhile [ "$1" != -- ]; do shift; done\nshift\nexport TEST_RECEIVER="$1"\nexec /bin/sh -c "$2"\n', { mode: 0o700 });
  writeFileSync(atp, [
    '#!/usr/bin/env node',
    "const fs=require('node:fs'), path=require('node:path'), crypto=require('node:crypto');",
    'const a=process.argv.slice(2), arg=k=>a[a.indexOf(k)+1], root=process.env.TEST_ROOT, mode=process.env.TEST_CASE;',
    'const hosts=arg("--donors").split(","), recipient=process.env.TEST_RECEIVER, pin=arg("--expect-file-sha256");',
    'if(a[0]!=="bond-pull"||arg("--min-donors")!=="2"||arg("--bwlimit")!=="2048"||arg("--transport")!=="ssh") process.exit(31);',
    'fs.appendFileSync(path.join(root,"attempts"),JSON.stringify({recipient,hosts})+"\\n");',
    'if(mode==="cancel"){setTimeout(()=>{},10000);}else if(mode==="rejected"){',
    '  console.log(JSON.stringify({event:"atp_bond_pull_preflight_failed",phase:"reference_preflight",receiver_started:false,',
    '    source:a.at(-2),expected_file_sha256:pin,donor_hosts:hosts,failed_donor_hosts:hosts.slice(0,2)}));process.exitCode=1;',
    '}else{',
    '  const live=hosts.filter(host=>host!=="offline"), copies=live.map(host=>fs.readFileSync(path.join(root,host,path.basename(a.at(-2)))));',
    '  if(live.length<2||copies.some(content=>crypto.createHash("sha256").update(content).digest("hex")!==pin)) process.exit(32);',
    '  fs.writeFileSync(path.join(root,recipient,path.basename(a.at(-2))),copies[0]);',
    '  const donors=hosts.map(host=>host==="offline"?{host,stage:"reference_preflight",exit_ok:false,error:"offline"}:',
    '    {host,transport:"ssh",exit_ok:true,ssh_tunnel:{live_forward_wired:true,symbol_transport:"control-stream"}});',
    '  const report={event:"atp_bond_pull",transport:"rq",transport_preference:"ssh",donor_hosts:hosts,minimum_donors:2,',
    '    descriptor_host:live[0],verified_file_sha256:pin,donors,receiver:{event:"atp_bond_receive",transport:"rq",committed:true,',
    '    files:1,enrolled_donors:live.length,bytes_received:copies[0].length,transfer_id:"ab".repeat(16),committed_paths:[a.at(-2)]}};',
    '  if(mode==="wrong-minimum") report.minimum_donors=1;',
    '  if(mode==="over-enrolled") report.receiver.enrolled_donors=hosts.length;',
    '  if(mode==="bad-skip") donors.find(leg=>leg.stage).stage="after_commit";',
    '  if(mode==="bad-transport") donors.find(leg=>leg.ssh_tunnel).transport="ip";',
    '  console.log(JSON.stringify(report));',
    '}',
  ].join('\n'), { mode: 0o700 });
  const args = [script, '--atp', atp, '--seed', 'offline', '--seed', 'a', '--seed', 'b',
    '--file', file, '--sha256', sha256, '--jobs', '1', '--donors-per-transfer', '3', '--min-donors', '2', '--bwlimit', '2048'];
  const env = { ...process.env, PATH: dir + ':' + process.env.PATH, TEST_ROOT: dir };
  const run = (mode, targets = ['one']) => spawnSync(process.execPath, [...args, ...targets], {
    encoding: 'utf8', timeout: 15000, env: { ...env, TEST_CASE: mode },
  });
  const result = run('success', ['one', 'two', 'three']);
  assert.equal(result.status, 0, result.stderr);
  const outcomes = result.stdout.trim().split('\n').map(JSON.parse);
  assert.equal(outcomes.at(-1).committed, 3);
  assert.equal(outcomes[0].receipt.enrolled_donors, 2);
  assert.ok(outcomes.slice(0, -1).every(row => row.receipt.enrolled_donors >= 2));
  assert.ok(outcomes.some(row => row.donors?.includes('one')));
  for (const host of ['one', 'two', 'three']) assert.deepEqual(readFileSync(join(dir, host, leaf)), bytes);

  for (const mode of ['wrong-minimum', 'over-enrolled', 'bad-skip', 'bad-transport', 'rejected']) {
    writeFileSync(attempts, '');
    const rejected = run(mode);
    assert.equal(rejected.status, 1, mode + ': ' + rejected.stderr);
    const summary = JSON.parse(rejected.stdout.trim().split('\n').at(-1));
    assert.deepEqual([summary.committed, summary.failed], [0, 1]);
    assert.equal(readFileSync(attempts, 'utf8').trim().split('\n').length, 1);
    if (mode === 'rejected') assert.match(rejected.stdout, /fewer than 2 eligible donors/);
  }
  const insufficient = spawnSync(process.execPath, [script, '--seed', 'a', '--file', file,
    '--sha256', sha256, '--donors-per-transfer', '3', '--min-donors', '2', 'one', 'two'], {
    encoding: 'utf8', timeout: 5000, env,
  });
  assert.equal(insufficient.status, 1, insufficient.stderr);
  const summary = JSON.parse(insufficient.stdout.trim());
  assert.deepEqual(summary.unstarted, ['one', 'two']);
  assert.match(summary.unstarted_reason, /at least 2.*only 1/);

  writeFileSync(attempts, '');
  const { spawn } = await import('node:child_process');
  const child = spawn(process.execPath, [...args, 'one', 'two'], {
    env: { ...env, TEST_CASE: 'cancel' }, stdio: ['ignore', 'pipe', 'pipe'],
  });
  let output = '', errors = '';
  child.stdout.on('data', value => { output += value; });
  child.stderr.on('data', value => { errors += value; });
  const closed = new Promise(resolve => child.once('close', code => resolve(code)));
  try {
    const deadline = Date.now() + 5000;
    while (!readFileSync(attempts, 'utf8')) {
      assert.ok(Date.now() < deadline, 'cancel fixture did not start: ' + errors);
      await new Promise(resolve => setTimeout(resolve, 20));
    }
    child.kill('SIGTERM');
    assert.equal(await closed, 1, errors);
    const cancelled = JSON.parse(output.trim().split('\n').at(-1));
    assert.deepEqual([cancelled.committed, cancelled.failed, cancelled.unstarted], [0, 1, ['two']]);
    assert.equal(readFileSync(attempts, 'utf8').trim().split('\n').length, 1);
  } finally {
    if (child.exitCode === null) child.kill('SIGTERM');
  }
});

test('resume CLI executes real Python inspection and sends only genuinely missing files', () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-fleet-resume-'));
  const atp = join(dir, "receiver's atp"), file = join(dir, "release's file.bin");
  const bytes = Buffer.from('pinned release bytes\n');
  const sha256 = createHash('sha256').update(bytes).digest('hex');
  const calls = join(dir, 'calls'), auth = join(dir, 'auth');
  const script = fileURLToPath(new URL('../skills/atp/scripts/fleet-seed.mjs', import.meta.url));
  writeFileSync(join(dir, 'source'), bytes);
  writeFileSync(file, bytes);
  writeFileSync(join(dir, 'ssh'), '#!/bin/sh\nset -eu\nwhile [ "$1" != -- ]; do shift; done\nshift\nexport TEST_RECEIVER="$1"\nexec /bin/sh -c "$2"\n', { mode: 0o700 });
  writeFileSync(atp, [
    '#!/usr/bin/env node',
    "const fs=require('node:fs'), path=require('node:path'), crypto=require('node:crypto');",
    'const a=process.argv.slice(2), arg=k=>a[a.indexOf(k)+1], root=process.env.TEST_ROOT;',
    'if(arg("--max-bytes")!==process.env.TEST_MAX_BYTES) process.exit(44);',
    'fs.appendFileSync(path.join(root,"calls"),a[0]+"\\n");',
    'if(a[0]==="__bond-descriptor"){',
    '  if(a[1]!=="--rq-auth-key-stdin"||a[2]!=="--max-bytes"||a[4]!=="--") process.exit(41);',
    '  const key=fs.readFileSync(0,"utf8");',
    '  if(!/^[a-f0-9]{64}\\n$/.test(key)||process.argv.some(s=>s.includes(key.trim()))) process.exit(42);',
    '  fs.appendFileSync(path.join(root,"auth"),key);',
    '  const content=fs.readFileSync(a.at(-1)), name=path.basename(a.at(-1));',
    '  const hash=crypto.createHash("sha256").update(content).digest("hex");',
    '  console.log(JSON.stringify({transfer_id:"ab".repeat(16),root_name:name,is_directory:false,total_bytes:content.length,',
    '    merkle_root_hex:"cd".repeat(32),metadata:{version:1,commitment_hex:"ef".repeat(32),entries:[]},',
    '    entries:[{index:0,rel_path:name,size:content.length,sha256_hex:hash}],symbol_size:1400,max_block_size:524288,',
    '    auth_key_id:"rq-auth-sha256:"+crypto.createHash("sha256").update(Buffer.from(process.env.TEST_RECEIVER==="replay"?"00".repeat(32):key.trim(),"hex")).digest("hex").slice(0,16)}));',
    '}else if(a[0]==="bond-pull"){',
    '  const hosts=arg("--donors").split(","), pin=arg("--expect-file-sha256"), content=fs.readFileSync(path.join(root,"source"));',
    '  fs.writeFileSync(a.at(-2),content);',
    '  console.log(JSON.stringify({event:"atp_bond_pull",transport:"rq",transport_preference:"ssh",donor_hosts:hosts,',
    '    descriptor_host:hosts[0],verified_file_sha256:pin,donors:hosts.map(host=>({host,ssh_tunnel:{live_forward_wired:true,symbol_transport:"control-stream"}})),',
    '    receiver:{event:"atp_bond_receive",transport:"rq",committed:true,files:1,enrolled_donors:hosts.length,bytes_received:content.length,transfer_id:"ab".repeat(16),committed_paths:[a.at(-2)]}}));',
    '}else process.exit(43);',
  ].join('\n'), { mode: 0o700 });
  const run = (source, targets = ['one'], executable = atp, maxBytes) => spawnSync(process.execPath, [script, '--seed', 'seed',
    '--atp', executable, '--file', source, '--sha256', sha256, '--resume',
    ...(maxBytes === undefined ? [] : ['--max-bytes', String(maxBytes)]), ...targets], {
    encoding: 'utf8', timeout: 15000, env: { ...process.env, PATH: dir + ':' + process.env.PATH,
      TEST_ROOT: dir, TEST_MAX_BYTES: String(maxBytes ?? 4294967296) },
  });
  const result = run(file, ['one', 'two']);
  assert.equal(result.status, 0, result.stderr);
  const rows = result.stdout.trim().split('\n').map(JSON.parse);
  assert.deepEqual([rows.at(-1).committed, rows.at(-1).already_present, rows.at(-1).failed], [0, 2, 0]);
  assert.deepEqual(readFileSync(calls, 'utf8').trim().split('\n'), ['__bond-descriptor', '__bond-descriptor']);
  const keys = readFileSync(auth, 'utf8').trim().split('\n');
  assert.equal(new Set(keys).size, 2);
  for (const key of keys) assert.ok(!result.stdout.includes(key) && !result.stderr.includes(key));
  const replay = run(file, ['replay']);
  assert.equal(replay.status, 1, replay.stderr);
  assert.match(replay.stdout, /descriptor does not match this inspection/);

  const absent = join(dir, 'absent.bin'), created = run(absent);
  assert.equal(created.status, 0, created.stderr);
  assert.deepEqual(readFileSync(absent), bytes);
  assert.equal(JSON.parse(created.stdout.trim().split('\n').at(-1)).committed, 1);

  const scan = (mode, target) => spawnSync(process.execPath, [script, mode, '--atp', atp,
    '--file', target, '--sha256', sha256, 'one', 'two'], {
    encoding: 'utf8', timeout: 15000, env: { ...process.env, PATH: dir + ':' + process.env.PATH, TEST_ROOT: dir, TEST_MAX_BYTES: "4294967296" },
  });
  const beforeScan = readFileSync(calls, 'utf8');
  const noCopies = join(dir, 'not-present');
  for (const mode of ['--inventory', '--discover']) {
    const empty = scan(mode, noCopies);
    assert.equal(empty.status, mode === '--inventory' ? 0 : 1, empty.stderr);
    assert.deepEqual(JSON.parse(empty.stdout.split('\n')[0]).missing, ['one', 'two']);
  }
  assert.equal(readFileSync(calls, 'utf8'), beforeScan);
  const complete = scan('--discover', file);
  assert.equal(complete.status, 0, complete.stderr);
  const discovered = complete.stdout.trim().split('\n').map(JSON.parse);
  assert.deepEqual(discovered.at(-2).donors, ['one', 'two']);
  assert.equal(discovered.at(-1).already_present, 2);

  const largeLimit = run(join(dir, 'larger-budget.bin'), ['one'], atp, 8589934592);
  assert.equal(largeLimit.status, 0, largeLimit.stderr);
  assert.equal(JSON.parse(largeLimit.stdout.trim().split('\n').at(-1)).committed, 1);
  const exact = run(file, ['one'], atp, bytes.length);
  assert.equal(exact.status, 0, exact.stderr);
  assert.equal(JSON.parse(exact.stdout.trim().split('\n').at(-1)).already_present, 1);
  const beforeTooSmall = readFileSync(calls, 'utf8');
  const tooSmall = run(file, ['one'], atp, bytes.length - 1);
  assert.equal(tooSmall.status, 1, tooSmall.stderr);
  assert.match(tooSmall.stdout, /--max-bytes/);
  assert.equal(JSON.parse(tooSmall.stdout.trim().split('\n').at(-1)).failed, 1);
  assert.equal(readFileSync(calls, 'utf8').slice(beforeTooSmall.length).includes('bond-pull'), false);

  const bad = join(dir, 'different.bin'), link = join(dir, 'linked.bin'), dangling = join(dir, 'dangling.bin');
  const directory = join(dir, 'directory'), loop = join(dir, 'loop');
  writeFileSync(bad, 'conflicting release');
  symlinkSync(file, link);
  symlinkSync(join(dir, 'nonexistent'), dangling);
  mkdirSync(directory);
  symlinkSync(loop, loop);
  for (const source of [bad, link, dangling, directory, join(bad, 'nested'), join(loop, 'nested')]) {
    const before = readFileSync(calls, 'utf8');
    const failed = run(source);
    assert.equal(failed.status, 1, source + ': ' + failed.stderr);
    const outcome = JSON.parse(failed.stdout.trim().split('\n').at(-1));
    assert.deepEqual([outcome.committed, outcome.already_present, outcome.failed], [0, 0, 1]);
    assert.equal(readFileSync(calls, 'utf8').slice(before.length).includes('bond-pull'), false);
  }
  assert.equal(readFileSync(bad, 'utf8'), 'conflicting release');
  const unavailable = run(file, ['one'], join(dir, 'missing-atp'));
  assert.equal(unavailable.status, 1);
  assert.match(unavailable.stdout, /SSH inspection failed/);
  assert.deepEqual(readFileSync(file), bytes);
});

function bootstrapReceipt(bytes = 80) {
  return JSON.stringify({ event: 'atp_send', transport: 'tcp', path: 'ssh-stdio',
    committed: true, sha_ok: true, merkle_ok: true, files: 1, bytes_sent: bytes,
    symbols_sent: 0, feedback_rounds: 0, transfer_id: '12'.repeat(16),
    merkle_root: '34'.repeat(32), peer: '127.0.0.1:0' });
}

const localRelease = { file: options.file, sha256: digest, source: '/local/release' };

test('seedless releases use verified copies and supply only the missing donor capacity', async () => {
  for (const holders of [0, 1, 2]) {
    const present = new Set(['c', 'd'].slice(0, holders));
    const config = fleetOptions({ ...localRelease, donorsPerTransfer: '2', minDonors: '2',
      jobs: '3', discover: holders === 1 }, ['a', 'b', 'c', 'd', 'e']);
    assert.equal(config.discover, true);
    const rows = [], uploads = [], probes = new Map();
    const result = await seedFleet(config, (cfg, donors, recipient) => {
      assert.equal(cfg.artifactBytes, 80);
      assert.equal(donors.length, 2);
      assert.ok(donors.every(host => present.has(host)));
      present.add(recipient);
      return JSON.stringify(minimumReceipt(donors, 2, []));
    }, row => rows.push(row), undefined, {
      prepare: async () => ({ bytes: 80 }), cleanup: async () => {},
      probe: (_, host) => {
        probes.set(host, (probes.get(host) ?? 0) + 1);
        return present.has(host) ? descriptor() : missing();
      },
      send: (_, snapshot, host) => {
        assert.equal(probes.size, 5, 'finish inventory before writing');
        assert.equal(probes.get(host), 2, 'recheck absence immediately before upload');
        uploads.push(host);
        present.add(host);
        return bootstrapReceipt();
      },
    });
    assert.deepEqual(uploads.sort(), ['a', 'b'].slice(0, 2 - holders));
    assert.equal(result.controller_committed, 2 - holders);
    assert.deepEqual([result.committed, result.already_present, result.failed, result.unstarted],
      [5 - holders, holders, 0, []]);
    assert.equal(rows.filter(row => row.event === 'atp_fleet_recipient').length, 5);
  }
});

test('seedless rollouts replace failed candidates without retrying uncertain publications', async () => {
  const config = fleetOptions(localRelease, ['conflict', 'late', 'bad', 'appeared', 'ok', 'next']);
  const uploaded = new Set(), probes = new Set(), pulls = [];
  const result = await seedFleet(config, (_, donor, host) => {
    pulls.push([donor, host]);
    return receipt(donor);
  }, () => {}, undefined, {
    prepare: async () => ({ bytes: 80 }), cleanup: async () => {},
    probe: (_, host) => {
      if (host === 'conflict' || (host === 'appeared' && probes.has(host))) return descriptor(options, 81);
      probes.add(host);
      if (uploaded.has(host)) return host === 'bad' ? missing() : descriptor();
      return missing();
    },
    send: (_, snapshot, host) => {
      assert.ok(!uploaded.has(host));
      uploaded.add(host);
      if (host === 'late') throw new Error('connection lost after publication');
      return bootstrapReceipt();
    },
  });
  assert.deepEqual([...uploaded], ['late', 'bad', 'ok']);
  assert.deepEqual(pulls, [['ok', 'next']]);
  assert.deepEqual([result.failed, result.committed, result.controller_committed, result.unstarted],
    [4, 2, 1, []]);
});

test('controller-only uses bounded outbound uploads without any recipient-to-donor access', async () => {
  const flags = { ...localRelease, controllerOnly: true, jobs: '2' };
  for (const extra of [{ seed: 'source' }, { discover: true }, { inventory: true }, { resume: true },
    { bwlimit: '1024' }, { minDonors: 1 }, { donorsPerTransfer: 2 }, { uploadsPerDonor: 2 },
    { allowUdp: ['x=10.1.2.3'] }, { source: undefined }]) {
    assert.throws(() => fleetOptions({ ...flags, ...extra }, ['x']));
  }
  const config = fleetOptions(flags, ['cached', 'x', 'y', 'z', 'bad']);
  const sent = new Set();
  let active = 0, peak = 0;
  const result = await seedFleet(config, () => assert.fail('peer contact forbidden'), () => {}, undefined, {
    prepare: async () => ({ bytes: 80 }), cleanup: async () => { assert.equal(active, 0); },
    probe: (_, host) => host === 'bad' ? descriptor(options, 77)
      : host === 'cached' || sent.has(host) ? descriptor() : missing(),
    send: async (_, snapshot, host) => {
      peak = Math.max(peak, ++active);
      await new Promise(resolve => setTimeout(resolve, 5));
      active--;
      sent.add(host);
      return bootstrapReceipt();
    },
  });
  assert.equal(peak, 2);
  assert.deepEqual([...sent].sort(), ['x', 'y', 'z']);
  assert.deepEqual([result.committed, result.controller_committed, result.already_present, result.failed],
    [3, 3, 1, 1]);
});

test('seedless cancellation drains the active upload and leaves untouched hosts unstarted', async () => {
  const controller = new AbortController();
  const result = await seedFleet(fleetOptions(localRelease, ['a', 'b', 'c']),
    () => assert.fail('no pulls'), () => {}, controller.signal, {
      prepare: async () => ({ bytes: 80 }), cleanup: async () => {},
      probe: () => missing(),
      send: () => { controller.abort(); return bootstrapReceipt(); },
    });
  assert.deepEqual([result.committed, result.failed, result.unstarted], [0, 1, ['b', 'c']]);
});

test('local bootstrap verifies every seed and starts the cascade only from proven copies', async () => {
  const seeds = ['present', 'new', 'conflict', 'denied', 'late', 'badproof', 'wrongsize'];
  const config = fleetOptions({ ...options, source: '/local/original', seed: seeds, jobs: '2' }, ['r1', 'r2']);
  const rows = [], sent = [], donors = [], copied = new Set();
  let active = 0, peak = 0, cleaned = false;
  const snapshot = { bytes: 80 };
  const result = await seedFleet(config, (_, donor) => {
    assert.equal(cleaned, true, 'local staging is retired before recipient work starts');
    donors.push(donor); return receipt(donor);
  }, row => rows.push(row), undefined, {
    prepare: async (source, name, pin, signal, maxBytes) => {
      assert.deepEqual([source, name, pin], ['/local/original', 'archive', digest]);
      assert.equal(maxBytes, config.maxBytes);
      return snapshot;
    },
    probe: async (_, host) => {
      active++; peak = Math.max(peak, active);
      await new Promise(resolve => setTimeout(resolve, 2));
      active--;
      if (host === 'present' || copied.has(host) && host !== 'badproof') return descriptor(config);
      if (host === 'conflict' || copied.has(host)) return descriptor({ ...config, sha256: 'b'.repeat(64) });
      if (host === 'wrongsize') return descriptor(config, 81);
      if (host === 'denied') throw new Error('inspection denied');
      return missing(config);
    },
    send: async (_, state, host) => {
      assert.equal(state, snapshot);
      active++; peak = Math.max(peak, active);
      sent.push(host);
      await new Promise(resolve => setTimeout(resolve, 2));
      active--; copied.add(host);
      if (host === 'late') throw new Error('SSH disconnected after publication');
      return bootstrapReceipt();
    },
    cleanup: async state => { assert.equal(state, snapshot); assert.equal(active, 0); cleaned = true; },
  });
  assert.equal(peak, 2);
  assert.deepEqual(sent.sort(), ['badproof', 'late', 'new']);
  assert.ok(donors.every(host => ['present', 'new', 'r1'].includes(host)));
  assert.deepEqual([result.seed_committed, result.seed_already_present, result.seed_failed,
    result.seed_unstarted.length, result.committed, result.failed], [1, 1, 5, 0, 2, 0]);
  assert.equal(new Set(rows.filter(r => r.event === 'atp_fleet_seed').map(r => r.seed)).size, seeds.length);
});

test('reconciliation can recover a donor after every bootstrap seed fails without trusting the old seed', async () => {
  const config = fleetOptions({ ...options, source: '/local/source', resume: true }, ['cached', 'fresh']);
  const result = await seedFleet(config, (_, donor) => {
    assert.equal(donor, 'cached'); return receipt(donor);
  }, () => {}, undefined, {
    prepare: async () => ({ bytes: 80 }), cleanup: async () => {},
    probe: async (_, host) => host === 'seed' ? descriptor({ ...config, sha256: 'b'.repeat(64) })
      : host === 'cached' ? descriptor(config) : missing(config),
    send: () => assert.fail('an existing conflicting seed must not be overwritten'),
  });
  assert.deepEqual([result.seed_failed, result.seed_committed, result.already_present, result.committed], [1, 0, 1, 1]);
  assert.deepEqual(result.unstarted, []);
});

test('bootstrap cancellation stops phase transitions and drains parallel uploads before removing staging', async () => {
  for (const phase of ['before-upload', 'before-verify', 'parallel']) {
    const controller = new AbortController(), started = [], inspected = [];
    const config = fleetOptions({ ...options, seed: ['a', 'b', 'c'], source: '/local/source',
      jobs: phase === 'parallel' ? '2' : '1' }, ['recipient']);
    let active = 0, cleaned = false;
    const result = await seedFleet(config, () => assert.fail('cancelled rollout must not start recipient pulls'),
      () => {}, controller.signal, {
        prepare: async () => ({ bytes: 80 }),
        probe: async (_, host) => {
          inspected.push(host);
          if (phase === 'before-upload') controller.abort();
          return missing(config);
        },
        send: async (_, state, host, signal) => {
          started.push(host);
          if (phase === 'before-verify') { controller.abort(); return bootstrapReceipt(); }
          active++;
          await new Promise(resolve => {
            signal.addEventListener('abort', () => setTimeout(resolve, 5), { once: true });
            if (active === 2) controller.abort();
          });
          active--;
          throw new Error('upload cancelled');
        },
        cleanup: async () => { assert.equal(active, 0); cleaned = true; },
      });
    assert.equal(cleaned, true);
    assert.equal(started.length, phase === 'before-upload' ? 0 : phase === 'parallel' ? 2 : 1);
    assert.equal(inspected.length, phase === 'parallel' ? 2 : 1, 'no post-upload verification starts after abort');
    assert.equal(result.seed_failed, phase === 'parallel' ? 2 : 1);
    assert.equal(result.seed_unstarted.length + result.seed_failed, 3);
    assert.deepEqual(result.unstarted, ['recipient']);
  }
});

test('unexpected reporting failure cancels active bootstrap workers before snapshot cleanup', async () => {
  const config = fleetOptions({ ...options, seed: ['present', 'uploading'], source: '/local/source', jobs: '2' }, ['recipient']);
  let active = false, drained = false, cleaned = false;
  await assert.rejects(seedFleet(config, () => assert.fail('no recipient work after reporting failure'),
    () => { throw new Error('reporting failed'); }, undefined, {
      prepare: async () => ({ bytes: 80 }),
      probe: async (_, host) => host === 'present' ? descriptor(config) : missing(config),
      send: async (_, snapshot, host, signal) => {
        active = true;
        await new Promise(resolve => signal.addEventListener('abort', () => setTimeout(resolve, 5), { once: true }));
        active = false; drained = true;
        throw new Error('cancelled');
      },
      cleanup: async () => { assert.equal(active, false); assert.equal(drained, true); cleaned = true; },
    }), /reporting failed/);
  assert.equal(cleaned, true);
});

test('source validation errors remain local and seed-only rollouts have explicit failure accounting', async () => {
  assert.throws(() => fleetOptions(options, []));
  for (const source of ['', false, '/bad\nsource']) {
    assert.throws(() => fleetOptions({ ...options, source }, []));
  }
  assert.throws(() => fleetOptions({ ...options, localAtp: 'atp' }, ['r']));
  for (const localAtp of ['', '-invalid', 'bad\ncommand']) {
    assert.throws(() => fleetOptions({ ...options, source: '/local/source', localAtp }, []));
  }
  const config = fleetOptions({ ...options, source: '/local/source' }, []), rows = [];
  const result = await seedFleet(config, () => assert.fail('no transfer after bad source'), row => rows.push(row), undefined, {
    prepare: async () => { throw new Error('SHA-256 mismatch'); },
    probe: () => assert.fail('no SSH before validating source'),
    send: () => assert.fail('no upload after bad source'),
  });
  assert.match(result.error, /SHA-256 mismatch/);
  assert.deepEqual(result.seed_unstarted, ['seed']);
  assert.deepEqual(result.unstarted, []);
  assert.equal(rows[0].event, 'atp_fleet_prepare_failed');
});

test('command line drives receiver-to-donor copies with a quoted executable and artifact name', () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-fleet-'));
  const atp = join(dir, "receiver's atp");
  const leaf = "release's file.bin";
  const file = '/srv/approved/' + leaf;
  const bytes = Buffer.from(Array.from({length: 171319}, (_,i) => i % 251));
  const sha = createHash('sha256').update(bytes).digest('hex');
  const targets = ['one', 'two', 'three', 'four'];
  for (const host of ['source', ...targets]) mkdirSync(join(dir, host));
  writeFileSync(join(dir, 'source', leaf), bytes);
  writeFileSync(join(dir, 'ssh'), "#!/bin/sh\nset -eu\nwhile [ \"$1\" != -- ]; do shift; done\nshift\n[ \"$#\" = 2 ]\nexport TEST_RECEIVER=\"$1\"\nexec /bin/sh -c \"$2\"\n", {mode: 0o700});
  const fixture = [
    '#!/usr/bin/env node', "const fs=require('node:fs'), path=require('node:path'), crypto=require('node:crypto');",
    'const a=process.argv.slice(2), arg=k=>a[a.indexOf(k)+1], hosts=arg("--donors").split(","), r=process.env.TEST_RECEIVER;',
    'const name=path.basename(a.at(-2)), root=process.env.TEST_ROOT, pin=arg("--expect-file-sha256");',
    'if(a[0]!=="bond-pull"||a.at(-1)!==path.dirname(a.at(-2))||arg("--transport")!=="ssh"||arg("--listen")!=="127.0.0.1:0") process.exit(19);',
    'const copies=hosts.map(d=>fs.readFileSync(path.join(root,d,name))), bytes=copies[0];',
    'if(copies.some(b=>crypto.createHash("sha256").update(b).digest("hex")!==pin)) process.exit(20);',
    'fs.writeFileSync(path.join(root,r,name),bytes);',
    'const donors=hosts.map(host=>({host,ssh_tunnel:{live_forward_wired:true,symbol_transport:"control-stream"}}));',
    'console.log(JSON.stringify({event:"atp_bond_pull",transport:"rq",transport_preference:"ssh",donors,donor_hosts:hosts,descriptor_host:hosts.at(-1),verified_file_sha256:pin,receiver:{event:"atp_bond_receive",transport:"rq",committed:true,files:1,enrolled_donors:hosts.length,bytes_received:bytes.length,transfer_id:"ab".repeat(16),committed_paths:[a.at(-2)]}}));',
  ].join('\n');
  writeFileSync(atp, fixture, {mode: 0o700});
  const script = fileURLToPath(new URL('../skills/atp/scripts/fleet-seed.mjs', import.meta.url));
  const res = spawnSync(process.execPath, [script,'--atp',atp,'--seed','source','--file',file,'--sha256',sha,...targets], {
    encoding:'utf8', timeout:20000, env:{...process.env,TEST_ROOT:dir,PATH:dir+':'+process.env.PATH},
  });
  assert.equal(res.status, 0, res.stderr);
  const out=res.stdout.trim().split('\n').map(line=>JSON.parse(line));
  assert.equal(out.at(-1).committed, targets.length);
  assert.ok(out.some(row=>row.donor==='one'));
  for(const target of targets) assert.deepEqual(readFileSync(join(dir,target,leaf)), bytes);
  mkdirSync(join(dir, 'fresh'));
  const multi = spawnSync(process.execPath, [script, '--atp', atp, '--seed', 'one', '--seed', 'two',
    '--donors-per-transfer', '2', '--file', file, '--sha256', sha, 'fresh'], {
    encoding: 'utf8', timeout: 20000, env: { ...process.env, TEST_ROOT: dir, PATH: dir + ':' + process.env.PATH },
  });
  assert.equal(multi.status, 0, multi.stderr);
  const [fresh, summary] = multi.stdout.trim().split('\n').map(line => JSON.parse(line));
  assert.deepEqual(fresh.donors, ['one', 'two']);
  assert.equal(summary.committed, 1);
  assert.deepEqual(readFileSync(join(dir, 'fresh', leaf)), bytes);
  for (const extra of ['east', 'west']) mkdirSync(join(dir, extra));
  const parallel = spawnSync(process.execPath, [script, '--atp', atp, '--seed', 'source', '--jobs', '2',
    '--uploads-per-donor', '2', '--file', file, '--sha256', sha, 'east', 'west'], {
    encoding: 'utf8', timeout: 20000, env: { ...process.env, TEST_ROOT: dir, PATH: dir + ':' + process.env.PATH },
  });
  assert.equal(parallel.status, 0, parallel.stderr);
  const results = parallel.stdout.trim().split('\n').map(line => JSON.parse(line));
  assert.equal(results.at(-1).committed, 2);
  assert.deepEqual(results.slice(0, -1).map(r => r.donors), [['source'], ['source']]);
  for (const host of ['east', 'west']) assert.deepEqual(readFileSync(join(dir, host, leaf)), bytes);
});

test('release inventory and delivery rediscover donors independently for each checksum', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-list-'));
  const checksums = join(dir, 'SHA256SUMS'), dest = '/srv/build';
  const second = 'b'.repeat(64);
  writeFileSync(checksums, digest + '  first.bin\r\n' + second.toUpperCase() + ' *second.bin');
  const hosts = ['cold', 'red', 'blue'];
  const probe = (cfg, host) => host === (cfg.sha256 === digest ? 'red' : 'blue')
    ? descriptor(cfg) : missing(cfg);
  const inventory = await releasePlan({ checksums, dest, inventory: true }, hosts);
  const rows = [];
  const scan = await distributeRelease(inventory, () => assert.fail('inventory cannot transfer'),
    row => rows.push(row), undefined, { probe });
  assert.deepEqual([scan.files, scan.missing, scan.already_present, scan.committed], [2, 4, 2, 0]);
  assert.deepEqual(scan.complete_hosts, []);
  assert.deepEqual(scan.incomplete_hosts, hosts);
  assert.deepEqual(scan.failed_files, [], 'missing files are normal in read-only inventory');
  assert.equal(scan.checksums_sha256, createHash('sha256').update(readFileSync(checksums)).digest('hex'));
  assert.deepEqual(rows.filter(r => r.donors).map(r => r.donors), [['red'], ['blue']]);

  const plan = await releasePlan({ checksums, dest, jobs: '1' }, hosts);
  const pulls = [];
  const summary = await distributeRelease(plan, (cfg, donor, recipient) => {
    pulls.push([cfg.file, donor, recipient]);
    const report = JSON.parse(receipt(donor));
    report.receiver.committed_paths = [cfg.file];
    report.verified_file_sha256 = cfg.sha256;
    return JSON.stringify(report);
  }, () => {}, undefined, { probe });
  assert.deepEqual([summary.files_started, summary.failed, summary.committed, summary.already_present],
    [2, 0, 4, 2]);
  assert.deepEqual(pulls[0], ['/srv/build/first.bin', 'red', 'cold']);
  assert.deepEqual(pulls[2], ['/srv/build/second.bin', 'blue', 'cold']);
  assert.deepEqual(summary.failed_files, []);
  assert.deepEqual(summary.complete_hosts, hosts);
  assert.deepEqual(summary.incomplete_hosts, []);
});

test('release verification binds the exact list and requires a live match on each host for every file', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-certify-'));
  const checksums = join(dir, 'SHA256SUMS'), dest = '/release';
  const list = digest + '  first\n' + digest + '  second\n';
  writeFileSync(checksums, list);
  const checksumsSha256 = createHash('sha256').update(list).digest('hex').toUpperCase();
  const flags = { dest, checksums, checksumsSha256, verifyOnly: true };
  const hosts = ['good', 'partial', 'stale', 'ready'];
  for (const invalid of [{ inventory: true }, { sourceDir: dir }, { discover: true },
    { seed: 'peer' }, { checksumsSha256: 'x' }, { checksumsSha256: digest }]) {
    await assert.rejects(releasePlan({ ...flags, ...invalid }, hosts));
  }
  const plan = await releasePlan(flags, hosts);
  const seen = [];
  const nonces = new Set();
  const result = await distributeRelease(plan, () => assert.fail('verification cannot pull'),
    () => {}, undefined, {
      release: (cfg, host, request) => {
        seen.push(host);
        assert.equal(Buffer.from(request.checksums_base64, 'base64').toString(), list);
        assert.equal(request.operation, 'verify');
        assert.match(request.nonce, /^[0-9a-f]{64}$/);
        nonces.add(request.nonce);
        return releaseReceipt(cfg, request, entry => {
          if (host === 'partial' && entry.name === 'first') return { status: 'missing' };
          if (host === 'stale' && entry.name === 'second') return { status: 'failed', error: 'SHA-256 mismatch' };
          return { status: 'verified', bytes: 80 };
        });
      },
      probe: () => assert.fail('whole-release verification must not start per-artifact probes'),
      send: () => assert.fail('verification cannot upload'),
    });
  assert.equal(seen.length, 4);
  assert.equal(nonces.size, 4);
  assert.equal(result.mode, 'verify');
  assert.deepEqual(result.complete_hosts, ['good', 'ready']);
  assert.deepEqual(result.incomplete_hosts, ['partial', 'stale']);
  assert.deepEqual(result.failed_files, ['/release/first', '/release/second']);
  assert.deepEqual([result.failed, result.already_present, result.missing], [1, 6, 1]);
  writeFileSync(checksums, list.replaceAll('\n', '\r\n'));
  await assert.rejects(releasePlan(flags, hosts), /--checksums-sha256/);
});

function releaseReceipt(plan, request, outcome = () => ({ status: 'verified', bytes: 80 })) {
  const results = plan.entries.map((entry, index) => ({ ...entry,
    ...(plan.fileModes ? { mode: plan.fileModes[index] ?? 0o400 } : {}), ...outcome(entry) }));
  const verified = results.filter(row => row.status === 'verified');
  return JSON.stringify({ event: 'atp_fleet_release_verified', version: 1,
    status: verified.length === results.length ? 'verified' : 'incomplete',
    directory: request.directory, canonical_directory: request.directory,
    checksums_sha256: plan.digest, nonce: request.nonce,
    ...(plan.fileModes ? { operation: request.operation, file_modes_sha256: plan.fileModesDigest } : {}),
    files: results.length, verified_files: verified.length, missing: results.filter(row => row.status === 'missing').length,
    failed: results.filter(row => row.status === 'failed').length,
    bytes: verified.reduce((sum, row) => sum + row.bytes, 0), results });
}

test('whole-release receipts reject stale, partial and contradictory success evidence', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-release-receipt-'));
  const checksums = join(dir, 'SHA256SUMS');
  writeFileSync(checksums, digest + '  first\n' + digest + '  second\n');
  const plan = await releasePlan({ checksums, dest: '/srv/release', verifyOnly: true }, ['edge']);
  const request = { directory: '/srv/release', nonce: 'b'.repeat(64) };
  const good = releaseReceipt(plan, request);
  assert.equal(verifiedReleaseReceipt(good, plan, request.nonce).verified_files, 2);
  for (const change of [
    row => { row.nonce = 'c'.repeat(64); }, row => { row.directory = '/other'; },
    row => { row.canonical_directory = '../other'; },
    row => { row.checksums_sha256 = digest; }, row => { row.verified_files = 1; },
    row => { row.results.reverse(); }, row => { row.results.pop(); },
    row => { row.results[1] = row.results[0]; }, row => { row.bytes++; },
    row => { row.results[0].sha256 = 'f'.repeat(64); }, row => { row.missing = 1; },
    row => { row.results[0].bytes = -1; }, row => { row.results[0].error = 'corrupt'; },
    row => { row.committed = false; }, row => { row.results[0].committed = false; },
    row => { row.status = 'incomplete'; }, row => { row.results[0].bytes = plan.config.maxBytes + 1; },
  ]) {
    const row = JSON.parse(good);
    change(row);
    assert.throws(() => verifiedReleaseReceipt(JSON.stringify(row), plan, request.nonce));
  }
  assert.throws(() => verifiedReleaseReceipt(good + '\n' + good, plan, request.nonce));
  assert.throws(() => verifiedReleaseReceipt(good.replace('"version":1', '"version":1,"version":1'), plan, request.nonce));
});

test('whole-release verification bounds host concurrency and drains cancellation or reporting failure', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-release-drain-'));
  const checksums = join(dir, 'SHA256SUMS');
  writeFileSync(checksums, digest + '  first\n' + digest + '  second\n');
  const plan = await releasePlan({ checksums, dest: '/srv/release', verifyOnly: true, jobs: '2' }, ['a', 'b', 'c', 'd']);
  const controller = new AbortController(), started = [], ended = [];
  const result = await verifyRelease(plan, () => controller.abort(), controller.signal, {
    release: async (cfg, host, request, signal) => {
      started.push(host);
      if (host === 'a') return releaseReceipt(cfg, request);
      await new Promise(resolve => signal.addEventListener('abort', resolve, { once: true }));
      ended.push(host);
      throw new Error('cancelled');
    },
  });
  assert.deepEqual(started, ['a', 'b']);
  assert.deepEqual(ended, ['b']);
  assert.deepEqual(result.complete_hosts, ['a']);
  assert.deepEqual(result.incomplete_hosts, ['b', 'c', 'd']);
  assert.deepEqual(result.unstarted_hosts, ['c', 'd']);
  assert.equal(result.unstarted, 4);
  let drained = false;
  await assert.rejects(verifyRelease(plan, () => { throw new Error('report failed'); }, undefined, {
    release: async (cfg, host, request, signal) => {
      if (host === 'a') return releaseReceipt(cfg, request);
      await new Promise(resolve => signal.addEventListener('abort', resolve, { once: true }));
      drained = true;
      throw new Error('cancelled');
    },
  }), /report failed/);
  assert.equal(drained, true);
});

function activationReceipt(plan, request, extra = {}) {
  return JSON.stringify({ event: 'atp_fleet_activation', version: 1, status: 'activated',
    directory: request.directory, link: request.link, previous_target: request.expected_current,
    target: request.expected_target ?? request.directory, checksums_sha256: plan.digest, files: plan.entries.length,
    bytes: request.expected_bytes ?? plan.entries.length * 80, nonce: request.nonce, published: true, durable: true,
    ...(plan.fileModes ? { operation: request.operation, file_modes_sha256: plan.fileModesDigest } : {}), ...extra });
}

test('file permission policies validate defaults and exact per-path overrides before work', async () => {
  const root = mkdtempSync(join(tmpdir(), 'atp-mode-policy-'));
  const checksums = join(root, 'SHA256SUMS');
  writeFileSync(checksums, digest + '  ./bin/app\n' + digest + '  config/private.json\n' + digest + '  assets/app\n');
  const options = { checksums, dest: '/srv/v2', verifyOnly: true };
  const plan = await releasePlan({ ...options, fileMode: '644',
    pathMode: ['0755:./bin/app', '600:config/private.json'] }, ['edge']);
  assert.deepEqual(plan.fileModes, [0o755, 0o600, 0o644]);
  assert.equal(plan.fileModesDigest, createHash('sha256').update('[493,384,420]').digest('hex'));
  const partial = await releasePlan({ ...options, pathMode: '0750:bin/app' }, ['edge']);
  assert.deepEqual(partial.fileModes, [0o750, null, null]);
  for (const fileMode of ['0000', '4444', '4755', '0777', '0022', 'u+x', '64', '00644', ' 644', 420, true, null]) {
    await assert.rejects(releasePlan({ ...options, fileMode }, ['edge']), /mode/);
  }
  for (const pathMode of [[], 493, ['0755'], ['0755:missing'], ['0755:BIN/app'],
    ['0755:bin/app', '0750:./bin/app'], ['0755:../app'], ['0755:/bin/app'], ['0755:bin/app:stream']]) {
    await assert.rejects(releasePlan({ ...options, pathMode }, ['edge']));
  }
  await assert.rejects(releasePlan({ ...options, verifyOnly: false, inventory: true, fileMode: '644' }, ['edge']), /inventory/);
});

test('mode-aware verification and activation receipts bind the exact policy and operation', async () => {
  const root = mkdtempSync(join(tmpdir(), 'atp-mode-receipt-'));
  const checksums = join(root, 'SHA256SUMS');
  writeFileSync(checksums, digest + '  bin/app\n' + digest + '  config/private.json\n');
  const plan = await releasePlan({ checksums, dest: '/srv/v2', pathMode: '0755:bin/app',
    activate: '/srv/current', expectAbsent: true }, ['edge']);
  const request = { directory: '/srv/v2', nonce: 'c'.repeat(64), operation: 'verify', file_modes: plan.fileModes };
  const good = releaseReceipt(plan, request);
  assert.equal(verifiedReleaseReceipt(good, plan, request.nonce).status, 'verified');
  for (const mutate of [
    row => { delete row.operation; }, row => { row.operation = 'prepare'; },
    row => { delete row.file_modes_sha256; }, row => { row.file_modes_sha256 = digest; },
    row => { row.results[0].mode = 0o644; }, row => { delete row.results[1].mode; },
    row => { row.results[1].mode = true; }, row => { row.results[1].mode = -1; },
    row => { row.results[1].mode = 0o10000; },
  ]) {
    const row = JSON.parse(good);
    mutate(row);
    assert.throws(() => verifiedReleaseReceipt(JSON.stringify(row), plan, request.nonce));
  }
  const prepare = { ...request, operation: 'prepare' };
  assert.equal(verifiedReleaseReceipt(releaseReceipt(plan, prepare), plan, request.nonce, 'prepare').status, 'verified');
  assert.throws(() => verifiedReleaseReceipt(good, plan, request.nonce, 'prepare'));
  const activate = { ...request, operation: 'activate', link: '/srv/current', expected_current: null,
    expected_target: '/srv/v2', expected_bytes: 160 };
  assert.equal(verifiedActivationReceipt(activationReceipt(plan, activate), plan, activate).status, 'activated');
  for (const extra of [{ operation: 'verify' }, { operation: undefined },
    { file_modes_sha256: digest }, { file_modes_sha256: undefined }]) {
    assert.throws(() => verifiedActivationReceipt(activationReceipt(plan, activate, extra), plan, activate));
  }
});

test('permission preparation covers seeds and recipients before fresh verification and activation', async () => {
  const root = mkdtempSync(join(tmpdir(), 'atp-mode-order-'));
  const checksums = join(root, 'SHA256SUMS');
  writeFileSync(checksums, digest + '  bin/app\n' + digest + '  config/private.json\n');
  const plan = await releasePlan({ checksums, dest: '/srv/v2', sourceDir: root, seed: 'origin',
    fileMode: '0644', pathMode: '0755:bin/app', activate: '/srv/current', expectAbsent: true }, ['east', 'west']);
  for (const failure of [undefined, 'placement', 'prepare', 'policy', 'verify']) {
    const stages = [], inspected = new Set(), rows = [];
    const summary = await distributeRelease(plan, () => assert.fail('already present files must not pull'),
      row => rows.push(row), undefined, {
        prepare: async () => ({ bytes: 80 }), cleanup: async () => {},
        probe: async (config, host) => {
          inspected.add(host + ':' + config.file);
          if (failure === 'placement' && host === 'west') throw new Error('unavailable file');
          return descriptor(config);
        },
        send: () => assert.fail('already present files must not upload'),
        release: async (config, host, request) => {
          stages.push([host, request.operation]);
          assert.deepEqual(request.file_modes, [0o755, 0o644]);
          assert.equal(inspected.size, 6);
          if (request.operation === 'prepare') {
            if (failure === 'prepare' && host === 'east') throw new Error('permissions interrupted after possible chmod');
            if (failure === 'policy' && host === 'east') {
              return releaseReceipt({ ...config, fileModesDigest: digest }, request);
            }
          } else if (request.operation === 'verify') {
            assert.equal(stages.filter(([, operation]) => operation === 'prepare').length, 3);
            if (failure === 'verify' && host === 'east') return releaseReceipt(config, request, () => ({ status: 'failed', error: 'mode changed' }));
          } else {
            assert.equal(request.operation, 'activate');
            assert.equal(stages.filter(([, operation]) => operation === 'verify').length, 3);
            return activationReceipt(config, request);
          }
          return releaseReceipt(config, request);
        },
      });
    assert.equal(summary.file_modes_sha256, plan.fileModesDigest);
    if (!failure) {
      assert.equal(summary.permissions.status, 'complete');
      assert.deepEqual(summary.permissions.prepared_hosts, ['origin', 'east', 'west']);
      assert.deepEqual(summary.complete_hosts, ['origin', 'east', 'west']);
      assert.equal(summary.activation.status, 'complete');
      assert.equal(rows.filter(row => row.stage === 'prepare').length, 3);
    } else {
      assert.equal(summary.activation.status, 'blocked');
      assert.equal(stages.some(([, operation]) => operation === 'activate'), false);
      if (failure === 'placement') {
        assert.deepEqual(stages, []);
        assert.equal(summary.permissions.status, 'blocked');
        assert.deepEqual(summary.complete_hosts, []);
      } else if (failure === 'prepare' || failure === 'policy') {
        assert.equal(summary.permissions.status, 'partial');
        assert.deepEqual(summary.permissions.failed_hosts, ['east']);
        assert.deepEqual(summary.complete_hosts, ['origin', 'west']);
        assert.equal(stages.some(([, operation]) => operation === 'verify'), false);
      } else assert.deepEqual(summary.incomplete_hosts, ['east']);
    }
  }
});

test('cancelling permission preparation drains active work and never activates', async () => {
  const root = mkdtempSync(join(tmpdir(), 'atp-mode-cancel-'));
  const checksums = join(root, 'SHA256SUMS');
  writeFileSync(checksums, digest + '  app\n');
  const plan = await releasePlan({ checksums, dest: '/srv/v2', fileMode: '0644', jobs: '1',
    activate: '/srv/current', expectAbsent: true }, ['a', 'b', 'c']);
  const controller = new AbortController(), started = [];
  const summary = await distributeRelease(plan, () => assert.fail('no pulls'), row => {
    if (row.stage === 'prepare') controller.abort();
  }, controller.signal, {
    probe: async config => descriptor(config),
    release: async (config, host, request) => {
      started.push(host);
      assert.equal(request.operation, 'prepare');
      return releaseReceipt(config, request);
    },
  });
  assert.deepEqual(started, ['a']);
  assert.equal(summary.permissions.status, 'cancelled');
  assert.deepEqual(summary.permissions.prepared_hosts, ['a']);
  assert.deepEqual(summary.permissions.unstarted_hosts, ['b', 'c']);
  assert.equal(summary.activation.status, 'cancelled');
});

test('release activation validates explicit intent and binds every publication receipt', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-activation-args-'));
  const checksums = join(dir, 'SHA256SUMS');
  writeFileSync(checksums, digest + '  file\n');
  const flags = { checksums, dest: '/srv/v2', activate: '/srv/current', expectCurrent: 'v1', activateOnly: true };
  const plan = await releasePlan(flags, ['a']);
  for (const extra of [{ activate: undefined }, { expectCurrent: undefined }, { expectAbsent: true },
    { expectCurrent: '' }, { expectCurrent: 'bad\nvalue' }, { activate: '/srv/v2/current' },
    { activate: '/srv' }, { activate: '/srv/current/..' }, { activate: '/' },
    { verifyOnly: true }, { inventory: true }, { sourceDir: dir }, { seed: 'seed' },
    { source: '/source' }, { sourceBwlimit: '1000' }, { discover: true }, { controllerOnly: true }]) {
    await assert.rejects(releasePlan({ ...flags, ...extra }, ['a']));
  }
  const empty = await releasePlan({ ...flags, expectCurrent: undefined, expectAbsent: true }, ['a']);
  assert.equal(empty.activation.expected_current, null);
  const request = { operation: 'activate', directory: '/srv/v2', link: '/srv/current',
    expected_current: 'v1', nonce: 'b'.repeat(64), expected_target: '/srv/v2', expected_bytes: 80 };
  const good = activationReceipt(plan, request);
  assert.equal(verifiedActivationReceipt(good, plan, request).status, 'activated');
  const already = activationReceipt(plan, request, { status: 'already_active', previous_target: '/srv/v2' });
  assert.equal(verifiedActivationReceipt(already, plan, request).status, 'already_active');
  const uncertain = activationReceipt(plan, request, { status: 'uncertain', durable: false, error: 'fsync failed' });
  assert.equal(verifiedActivationReceipt(uncertain, plan, request).published, true);
  for (const extra of [{ nonce: digest }, { checksums_sha256: digest }, { directory: '/other' },
    { link: '/other' }, { previous_target: '/unexpected' }, { target: '/srv/current' },
    { target: '/unrelated' }, { bytes: 0 },
    { target: '/srv/current/loop' }, { target: '/' }, { target: 'relative' }, { files: 2 },
    { published: false }, { durable: false }, { error: 'failed' }, { committed: false },
    { status: 'already_active' }, { status: 'uncertain' }, { status: 'success' }, { bytes: -1 }]) {
    assert.throws(() => verifiedActivationReceipt(activationReceipt(plan, request, extra), plan, request));
  }
  assert.throws(() => verifiedActivationReceipt(good + '\n' + good, plan, request));
});

test('activation verifies all deployment targets together and blocks changed or incomplete releases', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-activation-barrier-'));
  const checksums = join(dir, 'SHA256SUMS');
  writeFileSync(checksums, digest + '  file\n');
  const plan = await releasePlan({ checksums, dest: '/srv/v2', sourceDir: dir, seed: 'seed',
    activate: '/srv/current', expectCurrent: '/srv/v1', jobs: '1' }, ['a', 'b']);
  const events = [], calls = [];
  const operations = {
    prepare: async () => ({ bytes: 80 }), probe: cfg => descriptor(cfg), cleanup: async () => {},
    release: async (cfg, host, request) => {
      calls.push([request.operation, host]);
      return request.operation === 'verify' ? releaseReceipt(cfg, request) : activationReceipt(cfg, request);
    },
  };
  const result = await distributeRelease(plan, () => assert.fail('all files present'), row => events.push(row), undefined, operations);
  assert.equal(result.activation.status, 'complete');
  assert.deepEqual(calls, [['verify', 'seed'], ['verify', 'a'], ['verify', 'b'],
    ['activate', 'seed'], ['activate', 'a'], ['activate', 'b']]);
  assert.deepEqual(result.activation.activated_hosts, ['seed', 'a', 'b']);
  assert.equal(events.filter(row => row.event === 'atp_fleet_activation_barrier').length, 1);
  calls.length = 0;
  const stale = await distributeRelease(plan, () => assert.fail('all files initially present'), () => {}, undefined, {
    ...operations,
    release: async (cfg, host, request) => {
      calls.push([request.operation, host]);
      assert.equal(request.operation, 'verify');
      return releaseReceipt(cfg, request, () => host === 'b'
        ? { status: 'failed', error: 'changed since distribution' } : { status: 'verified', bytes: 80 });
    },
  });
  assert.equal(stale.activation.status, 'blocked');
  assert.deepEqual(stale.complete_hosts, ['seed', 'a']);
  assert.deepEqual(stale.incomplete_hosts, ['b']);
  assert.deepEqual(stale.failed_files, ['/srv/v2/file']);
  assert.deepEqual(stale.activation.unstarted_hosts, ['seed', 'a', 'b']);
  const failed = await distributeRelease(plan, () => assert.fail('no transfers'), () => {}, undefined, {
    ...operations, prepare: async () => { throw new Error('bad local source'); },
    release: () => assert.fail('failed staging must block activation before SSH'),
  });
  assert.equal(failed.activation.status, 'blocked');
});

test('activation stops new switches after uncertainty and drains in-flight work on cancellation', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-activation-drain-'));
  const checksums = join(dir, 'SHA256SUMS');
  writeFileSync(checksums, digest + '  file\n');
  const plan = await releasePlan({ checksums, dest: '/srv/v2', activate: '/srv/current',
    expectAbsent: true, activateOnly: true, jobs: '2' }, ['a', 'b', 'c']);
  const ready = () => ({ failed_files: [], failed: 0, unstarted: 0, files_unstarted: 0,
    complete_hosts: ['a', 'b', 'c'], incomplete_hosts: [],
    verified_releases: ['a', 'b', 'c'].map(recipient => ({ recipient, directory: '/srv/v2', bytes: 80 })) });
  const calls = [];
  const result = await activateRelease(plan, ready(), () => {}, undefined, {
    release: async (cfg, host, request) => {
      calls.push(host);
      if (host === 'a') return activationReceipt(cfg, request, { status: 'uncertain', durable: false, error: 'fsync failed' });
      await new Promise(resolve => setTimeout(resolve, 15));
      return activationReceipt(cfg, request);
    },
  }, true);
  assert.deepEqual(calls, ['a', 'b']);
  assert.equal(result.activation.status, 'partial');
  assert.deepEqual(result.activation.activated_hosts, ['b']);
  assert.deepEqual(result.activation.uncertain_hosts, ['a']);
  assert.deepEqual(result.activation.unstarted_hosts, ['c']);
  for (const failure of ['uncertain', 'disconnect']) {
    const started = [];
    const raced = await activateRelease(plan, ready(), () => {}, undefined, {
      release: async (cfg, host, request) => {
        started.push(host);
        if (host === 'a') return activationReceipt(cfg, request);
        if (failure === 'disconnect') throw new Error('SSH disconnected');
        return activationReceipt(cfg, request, { status: 'uncertain', durable: false, error: 'fsync failed' });
      },
    }, true);
    assert.deepEqual(started, ['a', 'b'], 'an already-settled failure must prevent the next switch');
    assert.deepEqual(raced.activation.failed_hosts, ['b']);
    assert.deepEqual(raced.activation.unstarted_hosts, ['c']);
  }
  let drained = false;
  await assert.rejects(activateRelease(plan, ready(), row => {
    if (row.stage === 'activate') throw new Error('reporting failed');
  }, undefined, {
    release: async (cfg, host, request, signal) => {
      if (host === 'a') return activationReceipt(cfg, request);
      await new Promise(resolve => signal.addEventListener('abort', resolve, { once: true }));
      drained = true;
      throw new Error('cancelled');
    },
  }, true), /reporting failed/);
  assert.equal(drained, true);
  const controller = new AbortController();
  const cancelled = await activateRelease(plan, ready(), row => {
    if (row.stage === 'activate') controller.abort();
  }, controller.signal, {
    release: async (cfg, host, request, signal) => {
      if (host === 'a') return activationReceipt(cfg, request);
      await new Promise(resolve => signal.addEventListener('abort', resolve, { once: true }));
      throw new Error('cancelled');
    },
  }, true);
  assert.equal(cancelled.activation.status, 'cancelled');
  assert.deepEqual(cancelled.activation.unstarted_hosts, ['c']);
});

test('verify-only CLI rejects the wrong list before SSH and returns failure on missing content', () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-verify-only-'));
  const checksums = join(dir, 'SHA256SUMS'), calls = join(dir, 'calls');
  const script = fileURLToPath(new URL('../skills/atp/scripts/fleet-seed.mjs', import.meta.url));
  const data = digest + '  missing.bin\n';
  writeFileSync(checksums, data);
  writeFileSync(calls, '');
  writeFileSync(join(dir, 'ssh'), `#!/bin/sh
set -eu
while [ "$1" != -- ]; do shift; done
shift
echo "$1" >> "$CALLS"
exec /bin/sh -c "$2"
`, { mode: 0o700 });
  const check = pin => spawnSync(process.execPath, [script, '--verify-only', '--checksums', checksums,
    '--checksums-sha256', pin, '--dest', dir, 'edge'], {
    encoding: 'utf8', timeout: 15000, env: { ...process.env, CALLS: calls, PATH: dir + ':' + process.env.PATH },
  });
  assert.equal(check(digest).status, 2);
  assert.equal(readFileSync(calls, 'utf8'), '');
  const result = check(createHash('sha256').update(data).digest('hex'));
  assert.equal(result.status, 1, result.stderr + result.stdout);
  assert.equal(readFileSync(calls, 'utf8'), 'edge\n');
  const summary = JSON.parse(result.stdout.trim().split('\n').at(-1));
  assert.deepEqual(summary.incomplete_hosts, ['edge']);
  assert.equal(summary.missing, 1);
  assert.deepEqual(summary.failed_files, [join(dir, 'missing.bin')]);
});

test('a release validates every path and the complete checksum list before any work', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-checksums-'));
  const checksums = join(dir, 'SHA256SUMS'), dest = '/srv/releases';
  const plan = (extra = {}) => releasePlan({ checksums, dest, ...extra }, ['east']);
  for (const name of ['.', '..', '', '../escape', '/absolute', 'nested//file', 'nested/../file',
    'nested/./file', '././file', 'nested/', 'a\\b', 'nul\x00x',
    'bad\tname', 'x'.repeat(256), 'café', 'CAFE\u0301', 'data:stream', 'aux.log', 'COM¹',
    'ending.', 'trailing ', '.ASUPERSYNC-atp-delta-v1', '.asupersync-atp-delta-package-1',
    '.atp-staging-test', '.ATP-rq-staging-1', '.atp-quic-staging-1']) {
    writeFileSync(checksums, digest + '  café\n' + digest + '  ' + name + '\n');
    await assert.rejects(plan(), /checksum/);
  }
  writeFileSync(checksums, digest + '  STRASSE.bin\n' + digest + '  straße.bin');
  await assert.rejects(plan(), /duplicate checksum/);
  for (const content of ['', '  ', digest + ' one', 'invalid *name', Buffer.from([255, 254])]) {
    writeFileSync(checksums, content);
    await assert.rejects(plan());
  }
  writeFileSync(checksums, digest + '  item');
  symlinkSync(checksums, join(dir, 'link'));
  for (const extra of [{ dest: '' }, { dest: '/parent/../dir' }, { checksums: join(dir, 'link') },
    { file: '/srv/other' }, { sha256: digest }, { source: '/tmp/local' }, { sourceDir: checksums },
    { inventory: true, sourceDir: dir }, { sourceDir: dir, seed: 'east' }]) {
    await assert.rejects(plan(extra));
  }
});

test('release paths retain directory structure and reject portable prefix collisions', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-tree-paths-'));
  const checksums = join(dir, 'SHA256SUMS');
  const make = names => writeFileSync(checksums, names.map(name => digest + '  ' + name + '\n').join(''));
  const read = () => releasePlan({ checksums, dest: '/srv/release' }, ['edge']);
  make(['./bin/app', 'docs/app', 'docs/readme', 'assets/café.txt', 'root.json']);
  const plan = await read();
  assert.deepEqual(plan.entries.map(row => row.name), ['bin/app', 'docs/app', 'docs/readme', 'assets/café.txt', 'root.json']);
  assert.equal(plan.digest, createHash('sha256').update(readFileSync(checksums)).digest('hex'));
  assert.equal(plan.config.releaseRoot, '/srv/release');
  for (const paths of [
    ['bin', 'bin/app'], ['bin/app', 'bin'], ['bin/app', './bin/app'],
    ['bin/app', 'BIN/other'], ['café/a', 'CAFE\u0301/b'],
    ['straße/a', 'STRASSE/b'], ['a/' + 'x'.repeat(256)],
    ['x'.repeat(255) + '/' + Array(16).fill('y'.repeat(255)).join('/')],
    ['a/COM1/data'], ['a/.atp-rq-staging-tmp/data'],
  ]) {
    make(paths);
    await assert.rejects(read(), /checksum/);
  }
});

test('release inventory walks each directory without following internal symlinks', () => {
  const root = mkdtempSync(join(tmpdir(), 'atp-tree-probe-'));
  const releaseRoot = join(root, 'release'), outside = join(root, 'outside');
  mkdirSync(join(releaseRoot, 'real'), { recursive: true });
  mkdirSync(outside);
  writeFileSync(join(releaseRoot, 'real', 'app'), 'payload');
  writeFileSync(join(outside, 'app'), 'payload');
  writeFileSync(join(releaseRoot, 'plain'), 'not a directory');
  symlinkSync(outside, join(releaseRoot, 'linked'));
  symlinkSync(join(root, 'absent'), join(releaseRoot, 'dangling'));
  symlinkSync(releaseRoot, join(root, 'root-link'));
  const atp = join(root, 'descriptor');
  writeFileSync(atp, '#!/bin/sh\nprintf "descriptor-reached\\n"\n', { mode: 0o700 });
  const inspect = (name, base = releaseRoot) => spawnSync('/bin/sh', ['-c', probeCommand({
    ...options, file: base + '/' + name, releaseRoot: base, atp,
  })], { encoding: 'utf8', input: '12'.repeat(32) + '\n', timeout: 5000 });
  const present = inspect('real/app');
  assert.equal(present.status, 0, present.stderr);
  assert.equal(present.stdout, 'descriptor-reached\n');
  for (const name of ['missing/app', 'real/missing', 'missing/deep/app']) {
    const absent = inspect(name);
    assert.equal(absent.status, 0, absent.stderr);
    const row = JSON.parse(absent.stdout);
    assert.equal(row.event, 'atp_fleet_missing');
    assert.equal(row.source, releaseRoot + '/' + name);
    assert.equal(row.auth_key_id, 'rq-auth-sha256:' + createHash('sha256').update(Buffer.from('12'.repeat(32), 'hex')).digest('hex').slice(0, 16));
  }
  for (const [name, base] of [['linked/app'], ['dangling/app'], ['plain/app'], ['real/app', join(root, 'root-link')]]) {
    const rejected = inspect(name, base);
    assert.equal(rejected.status, 1, name + ': ' + rejected.stderr);
    assert.equal(rejected.stdout, '');
  }
});

test('a release stops after cleanup failure or cancellation and accounts for remaining placements', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-release-stop-'));
  const checksums = join(dir, 'SHA256SUMS');
  writeFileSync(checksums, digest + '  one\n' + digest + '  two\n' + digest + '  three\n');
  const plan = await releasePlan({ checksums, dest: '/', sourceDir: dir, seed: 'origin' }, ['a', 'b']);
  assert.equal(plan.config.resume, true);
  let preparations = 0;
  const failed = await distributeRelease(plan, () => assert.fail('no pulls'), () => {}, undefined, {
    prepare: async (...args) => {
      preparations++;
      assert.equal(args[5], 20214835200);
      throw Object.assign(new Error('failed to prepare snapshot'), { cleanup_error: 'cleanup denied' });
    },
    probe: () => assert.fail('no SSH after failed local validation'),
  });
  assert.equal(preparations, 1);
  assert.deepEqual(failed.failed_files, ['/one']);
  assert.deepEqual([failed.files_unstarted, failed.unstarted], [2, 9]);
  assert.deepEqual(failed.complete_hosts, []);
  for (const cancel of [true, false]) {
    const controller = new AbortController(), snapshots = [];
    const summary = await distributeRelease(plan, () => assert.fail('all files present'),
      row => {
        if (cancel && row.event === 'atp_fleet_complete') controller.abort();
      }, controller.signal, {
        prepare: source => { snapshots.push(source); return { bytes: 80 }; },
        probe: cfg => descriptor(cfg),
        cleanup: async () => { if (!cancel) throw new Error('cleanup failed'); },
      });
    assert.deepEqual(snapshots, [join(dir, 'one')]);
    assert.deepEqual(summary.failed_files, cancel ? [] : ['/one']);
    assert.deepEqual(summary.complete_hosts, []);
    assert.deepEqual(summary.incomplete_hosts, ['origin', 'a', 'b']);
    assert.deepEqual([summary.files_started, summary.files_unstarted, summary.already_present, summary.unstarted],
      [1, 2, 3, 6]);
  }
});

test('a controller repairs an isolated group once and never retries uncertain publication', () => {
  const flags = { ...localRelease, sourceFallbackAfter: 2 };
  for (const overrides of [{ seed: 'origin' }, { minDonors: 1 }, { controllerOnly: true },
    { source: undefined, discover: true }, { sourceFallbackAfter: 0 }, { sourceFallbackAfter: 1.5 }]) {
    assert.throws(() => fleetOptions({ ...flags, ...overrides }, ['a']));
  }
  const root = mkdtempSync(join(tmpdir(), 'atp-fallback-'));
  const script = fileURLToPath(new URL('../skills/atp/scripts/fleet-seed.mjs', import.meta.url));
  const payload = Buffer.alloc(80, 13);
  const sha = createHash('sha256').update(payload).digest('hex');
  for (const host of ['origin', 'copy']) writeFileSync(join(root, host), payload);
  const sender = join(root, 'sender');
  writeFileSync(sender, `#!/usr/bin/env python3
import os, shutil, sys
assert '--ssh-stdio' in sys.argv
name = sys.argv[-1].split(':')[0]
assert name in ('a', 'limited')
shutil.copyfile(sys.argv[-2], os.path.join(os.environ['FIXTURE'], name))
print('${bootstrapReceipt()}')
`, { mode: 0o700 });
  writeFileSync(join(root, 'ssh'), `#!/usr/bin/env python3
import hashlib, json, os, shlex, sys
from pathlib import Path
root = Path(os.environ['FIXTURE'])
host, command = sys.argv[-2:]
args = shlex.split(command)
target = root / host
if args[0] == 'python3':
    key = bytes.fromhex(sys.stdin.readline())
    if target.exists():
        row = json.loads('${descriptor({ ...options, sha256: sha })}')
        row['entries'][0]['sha256_hex'] = hashlib.sha256(target.read_bytes()).hexdigest()
    else:
        row = json.loads('${missing({ ...options, sha256: sha })}')
    row['auth_key_id'] = 'rq-auth-sha256:' + hashlib.sha256(key).hexdigest()[:16]
    print(json.dumps(row))
else:
    assert args[1] == 'bond-pull'
    donor = args[args.index('--donors') + 1]
    if donor == 'a' and host == 'b':
        target.write_bytes((root / donor).read_bytes())
        row = json.loads('${receipt('a')}')
        row['verified_file_sha256'] = '${sha}'
        print(json.dumps(row))
    else:
        row = dict(event='atp_bond_pull_preflight_failed', phase='reference_preflight',
                   receiver_started=False, source=args[-2], expected_file_sha256='${sha}',
                   donor_hosts=[donor], failed_donor_hosts=[donor])
        if host == 'late': row['receiver_started'] = True
        if host == 'conflict': target.write_bytes(b'unrelated')
        print(json.dumps(row))
        sys.exit(255 if host == 'disconnect' else 1)
`, { mode: 0o700 });
  function run(limit, hosts) {
    const res = spawnSync(process.execPath, [script, '--source', join(root, 'origin'), '--file', options.file,
      '--sha256', sha, '--jobs', '2', '--local-atp', sender, '--source-fallback-after', limit, ...hosts],
    { encoding: 'utf8', timeout: 30000, env: { ...process.env, PATH: root + ':' + process.env.PATH, FIXTURE: root } });
    assert.ifError(res.error);
    return { status: res.status, rows: res.stdout.trim().split('\n').map(JSON.parse) };
  }
  const group = run('2', ['origin', 'a', 'b']);
  assert.equal(group.status, 0, JSON.stringify(group.rows));
  assert.equal(group.rows.at(-1).controller_committed, 1);
  assert.equal(group.rows.at(-1).committed, 2);
  assert.ok(group.rows.some(r => r.stage === 'source_fallback' && r.recipient === 'a'));
  assert.ok(group.rows.some(r => r.recipient === 'b' && r.donor === 'a' && r.receipt));
  assert.deepEqual(readFileSync(join(root, 'b')), payload);
  const bounded = run('1', ['origin', 'copy', 'limited', 'late', 'disconnect', 'conflict']);
  assert.equal(bounded.status, 1);
  assert.equal(bounded.rows.at(-1).failed, 3);
  assert.equal(bounded.rows.at(-1).controller_committed, 1);
  assert.deepEqual(bounded.rows.filter(r => r.stage === 'source_fallback').map(r => r.recipient).sort(),
    ['conflict', 'limited']);
  assert.deepEqual(readFileSync(join(root, 'limited')), payload);
  assert.equal(readFileSync(join(root, 'conflict'), 'utf8'), 'unrelated');
});

test('retry only an exact pre-transfer rejection and exclude the failing route', () => {
  const dir = mkdtempSync(join(tmpdir(), 'atp-fleet-failover-'));
  const script = fileURLToPath(new URL('../skills/atp/scripts/fleet-seed.mjs', import.meta.url));
  const fixture = [
    '#!/usr/bin/env node',
    "const fs = require('node:fs');",
    "const words = process.argv.at(-1).match(/'[^']*'/g).map(s => s.slice(1, -1));",
    "const donors = words[words.indexOf('--donors') + 1].split(',');",
    "const sha = words[words.indexOf('--expect-file-sha256') + 1], source = words.at(-2);",
    "fs.appendFileSync(process.env.FLEET_ATTEMPTS, donors.join(',') + '\\n');",
    "const mode = process.env.FLEET_CASE;",
    "if (donors.includes('bad') || mode === 'exhausted') {",
    "  const fail = { event: 'atp_bond_pull_preflight_failed', phase: 'reference_preflight', receiver_started: false,",
    "    source, expected_file_sha256: sha, donor_hosts: donors, failed_donor_hosts: [donors[0]] };",
    "  if (mode === 'started') fail.receiver_started = true;",
    "  if (mode === 'wrong-pin') fail.expected_file_sha256 = '0'.repeat(64);",
    "  if (mode === 'wrong-host') fail.failed_donor_hosts = ['unrelated'];",
    "  if (mode === 'out-of-order') fail.failed_donor_hosts = [donors[1]];",
    "  if (mode === 'too-many') fail.failed_donor_hosts = donors;",
    "  if (mode === 'extra') fail.committed_paths = [source];",
    "  if (mode === 'wrong-path') fail.source += '.other';",
    "  if (mode === 'committed') fail.committed = true;",
    "  if (mode === 'receiver') fail.receiver = { committed: true };",
    "  if (mode === 'receipt') fail.receipt = { transfer_id: 'a1'.repeat(16) };",
    "  if (mode === 'verified') fail.verified_file_sha256 = sha;",
    "  if (mode === 'mixed') console.log('{}');",
    "  if (mode === 'duplicate-status') { console.log(JSON.stringify(fail).replace('\"receiver_started\":false', '\"receiver_started\":true,\"receiver_started\":false')); process.exit(1); }",
    "  console.log(JSON.stringify(fail)); process.exit(mode === 'disconnect' ? 255 : 1);",
    "}",
    "console.log(JSON.stringify({event:'atp_bond_pull', transport:'rq', transport_preference:'ssh',",
    "  donor_hosts: donors, descriptor_host: donors[0], verified_file_sha256: sha,",
    "  donors: donors.map(host => ({host, ssh_tunnel:{live_forward_wired:true, symbol_transport:'control-stream'}})),",
    "  receiver:{event:'atp_bond_receive', transport:'rq', committed:true, files:1,",
    "    enrolled_donors:donors.length, bytes_received:80, transfer_id:'a1'.repeat(16), committed_paths:[source]}}));",
  ].join('\n');
  writeFileSync(join(dir, 'ssh'), fixture, {mode: 0o700});
  for (const mode of ['retry', 'exhausted', 'started', 'wrong-pin', 'wrong-host', 'wrong-path', 'mixed', 'disconnect', 'duplicate-status',
    'committed', 'receiver', 'receipt', 'verified', 'extra', 'out-of-order', 'too-many']) {
    const attempts = join(dir, mode);
    const result = spawnSync(process.execPath, [script, '--seed', 'bad', '--seed', 'second',
      '--donors-per-transfer', '2', '--file', options.file, '--sha256', digest, 'recipient'], {
      encoding: 'utf8', timeout: 10000,
      env: {...process.env, PATH: dir + ':' + process.env.PATH, FLEET_CASE: mode, FLEET_ATTEMPTS: attempts},
    });
    const rows = result.stdout.trim().split('\n').map(line => JSON.parse(line));
    const calls = readFileSync(attempts, 'utf8').trimEnd().split('\n');
    const canRetry = mode === 'retry' || mode === 'exhausted';
    assert.deepEqual(calls, canRetry ? ['bad,second', 'second'] : ['bad,second'], mode);
    assert.equal(result.status, mode === 'retry' ? 0 : 1, mode);
    assert.equal(rows.filter(row => row.event === 'atp_fleet_recipient').length, 1, mode);
    assert.equal(rows.at(-1).committed, mode === 'retry' ? 1 : 0, mode);
    assert.equal(rows.at(-1).failed, mode === 'retry' ? 0 : 1, mode);
  }
});

test('local SSH process groups retire proxies on completion, failure, timeout and cancellation',
  { skip: process.platform === 'win32', timeout: 30000 }, async t => {
    const { spawn } = await import('node:child_process');
    const { existsSync } = await import('node:fs');
    const script = fileURLToPath(new URL('../skills/atp/scripts/fleet-seed.mjs', import.meta.url));
    const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
    const running = pid => {
      try {
        process.kill(pid, 0);
        // Orphan zombies cannot run or retain descriptors; the host's init
        // decides when to reap them. Do not mistake one for a live proxy.
        if (process.platform === 'linux') {
          return !/^\d+ \(.*\) Z /.test(readFileSync('/proc/' + pid + '/stat', 'utf8'));
        }
        const state = spawnSync('ps', ['-p', String(pid), '-o', 'stat='], { encoding: 'utf8' }).stdout.trim();
        return state !== '' && !state.startsWith('Z');
      } catch (error) {
        if (['ESRCH', 'ENOENT'].includes(error.code)) return false;
        throw error;
      }
    };
    const until = async (predicate, label) => {
      const deadline = Date.now() + 4000;
      while (!predicate()) {
        assert.ok(Date.now() < deadline, label);
        await pause(20);
      }
    };
    const proxyCode = [
      "const fs = require('node:fs'), marker = process.argv[1];",
      "process.on('SIGTERM', () => {});",
      "fs.writeFileSync(marker, JSON.stringify({pid: process.pid, parent: process.ppid}));",
      // Fixture cleanup uses a private file, not a PID that might be recycled.
      "setInterval(() => { if (fs.existsSync(marker + '.retire')) process.exit(0); }, 20);",
    ].join('\n');
    const fixture = [
      '#!/usr/bin/env node',
      "const fs = require('node:fs'), path = require('node:path'), cp = require('node:child_process');",
      "const recipient = process.argv.at(-2), root = process.env.FLEET_LIFECYCLE_ROOT;",
      "const marker = path.join(root, recipient + '.started');",
      'const proxy = cp.spawn(process.execPath, [\'-e\', ' + JSON.stringify(proxyCode) + ', marker], {stdio: \'inherit\'});',
      "const ready = setInterval(() => {",
      "  if (!fs.existsSync(marker)) return;",
      "  clearInterval(ready);",
      "  const words = process.argv.at(-1).match(/'[^']*'/g).map(s => s.slice(1, -1));",
      "  const donors = words[words.indexOf('--donors') + 1].split(',');",
      "  const sha = words[words.indexOf('--expect-file-sha256') + 1];",
      "  const mode = recipient === 'first' ? process.env.FLEET_LIFECYCLE_MODE : 'success';",
      "  if (mode === 'timeout' || mode === 'cancel') return;",
      "  if (mode === 'failure') { console.error('fixture SSH failure'); process.exit(23); }",
      "  if (mode === 'stdout' || mode === 'stderr') { process[mode].write('x'.repeat(2 << 20)); return; }",
      "  console.log(JSON.stringify({event:'atp_bond_pull', transport:'rq', transport_preference:'ssh',",
      "    donor_hosts:donors, descriptor_host:donors[0], verified_file_sha256:sha,",
      "    donors:donors.map(host => ({host, ssh_tunnel:{live_forward_wired:true, symbol_transport:'control-stream'}})),",
      "    receiver:{event:'atp_bond_receive', transport:'rq', committed:true, files:1,",
      "      enrolled_donors:donors.length, bytes_received:80, transfer_id:'1f'.repeat(16), committed_paths:[words.at(-2)]}}));",
      "  process.exit(0);",
      "}, 10);",
    ].join('\n');
    for (const mode of ['success', 'failure', 'timeout', 'cancel', 'stdout', 'stderr']) {
      await t.test(mode, async () => {
        const dir = mkdtempSync(join(tmpdir(), 'atp-fleet-lifecycle-' + mode + '-'));
        writeFileSync(join(dir, 'ssh'), fixture, { mode: 0o700 });
        let controller;
        const run = recipients => {
          controller = spawn(process.execPath, [script, '--seed', 'seed', '--jobs', '1',
            '--timeout', '1', '--file', options.file, '--sha256', digest, ...recipients], {
            stdio: ['ignore', 'pipe', 'pipe'],
            env: { ...process.env, PATH: dir + ':' + process.env.PATH,
              FLEET_LIFECYCLE_ROOT: dir, FLEET_LIFECYCLE_MODE: mode },
          });
          let stdout = '', stderr = '';
          controller.stdout.on('data', chunk => { stdout += chunk; });
          controller.stderr.on('data', chunk => { stderr += chunk; });
          return new Promise((resolve, reject) => {
            const deadline = setTimeout(() => {
              controller.kill('SIGKILL');
              reject(new Error('fleet controller did not finish within 6 seconds'));
            }, 6000);
            controller.on('error', error => { clearTimeout(deadline); reject(error); });
            controller.on('close', (code, signal) => {
              clearTimeout(deadline);
              resolve({ code, signal, stdout, stderr });
            });
          });
        };
        const marker = recipient => join(dir, recipient + '.started');
        try {
          const complete = run(['first', 'later']);
          await until(() => existsSync(marker('first')), 'SSH must start a real proxy before the assertion');
          const first = JSON.parse(readFileSync(marker('first'), 'utf8'));
          assert.ok(running(first.pid), 'fixture proxy was running');
          if (mode === 'cancel') controller.kill('SIGTERM');
          const result = await complete;
          assert.equal(result.signal, null, result.stderr);
          assert.equal(result.code, mode === 'success' ? 0 : 1, result.stderr);
          const rows = result.stdout.trim().split('\n').map(line => JSON.parse(line));
          const summary = rows.at(-1);
          assert.equal(summary.committed, mode === 'success' ? 2 : mode === 'cancel' ? 0 : 1);
          assert.equal(summary.failed, mode === 'success' ? 0 : 1);
          await until(() => !running(first.pid), mode + ': SSH proxy must retire before completion');
          await until(() => !running(first.parent), mode + ': SSH process must retire before completion');
          if (mode !== 'success') {
            const detail = rows.find(row => row.event === 'atp_fleet_recipient').error;
            assert.match(detail, { failure: /status 23.*fixture SSH failure/, timeout: /timed out after 1 seconds/,
              cancel: /cancelled/, stdout: /stdout exceeded/, stderr: /stderr exceeded/ }[mode]);
            assert.ok(detail.length < 4096, 'diagnostics stay bounded');
          }
          if (mode === 'cancel') {
            assert.deepEqual(summary.unstarted, ['later']);
            assert.equal(existsSync(marker('later')), false, 'cancellation must stop new recipients');
            const resumed = await run(['later']);
            assert.equal(resumed.code, 0, resumed.stderr);
            assert.equal(JSON.parse(resumed.stdout.trim().split('\n').at(-1)).committed, 1);
          }
          const later = JSON.parse(readFileSync(marker('later'), 'utf8'));
          await until(() => !running(later.pid), 'a later recipient must finish without a surviving proxy');
          await until(() => !running(later.parent), 'a later SSH process must also retire');
        } finally {
          // Never signal a remembered numeric PID after its owner has retired.
          controller?.kill('SIGKILL');
          for (const recipient of ['first', 'later']) writeFileSync(marker(recipient) + '.retire', 'stop');
        }
      });
    }
  });

async function activationCliFixture(hosts = ['first', 'second']) {
  const { realpathSync, readlinkSync, renameSync } = await import('node:fs');
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'atp-activation-cli-')));
  const script = fileURLToPath(new URL('../skills/atp/scripts/fleet-seed.mjs', import.meta.url));
  const directory = '/srv/releases/current-build', previous = '/srv/releases/previous-build';
  const link = '/srv/current', names = ["application's bundle.bin", 'metadata.json'];
  const payloads = [Buffer.from('current executable payload\n'), Buffer.from('{"build":42}\n')];
  const oldPayloads = [Buffer.from('previous executable payload\n'), Buffer.from('{"build":41}\n')];
  const manifest = bytes => Buffer.from(names.map((name, index) =>
    createHash('sha256').update(bytes[index]).digest('hex') + '  ' + name + '\n').join(''));
  const content = manifest(payloads), oldContent = manifest(oldPayloads);
  const checksums = join(root, 'SHA256SUMS'), oldChecksums = join(root, 'OLD-SHA256SUMS');
  const pin = createHash('sha256').update(content).digest('hex');
  const oldPin = createHash('sha256').update(oldContent).digest('hex');
  writeFileSync(checksums, content);
  writeFileSync(oldChecksums, oldContent);
  const local = (host, path) => join(root, 'hosts', host, path.slice(1));
  for (const host of hosts) {
    for (const [path, bytes] of [[directory, payloads], [previous, oldPayloads]]) {
      mkdirSync(local(host, path), { recursive: true });
      for (const [index, name] of names.entries()) writeFileSync(join(local(host, path), name), bytes[index]);
    }
    symlinkSync(local(host, previous), local(host, link));
  }
  writeFileSync(join(root, 'calls.jsonl'), '');
  writeFileSync(join(root, 'ssh'), String.raw`#!/usr/bin/env python3
import fcntl, hashlib, json, os, pathlib, shlex, subprocess, sys, unicodedata

args = sys.argv[1:]
end = args.index("--")
assert "StrictHostKeyChecking=yes" in args[:end]
assert "ForwardAgent=no" in args[:end]
host = args[end + 1]
command = shlex.split(args[end + 2])
assert command[:2] == ["python3", "-c"] and len(command) == 3
request = json.load(sys.stdin)
base = pathlib.Path(os.environ["FLEET_ACTIVATION_ROOT"])
root = base / "hosts" / host
operation = request["operation"]
with open(base / "calls.jsonl", "a", encoding="utf-8") as calls:
    calls.write(json.dumps({"host": host, "operation": operation,
                           "checksums_sha256": request["checksums_sha256"],
                           "nonce": request["nonce"], "expected_target": request.get("expected_target"),
                           "expected_bytes": request.get("expected_bytes")}) + "\n")
if operation == "verify" and host == "first" and os.environ.get("FLEET_ACTIVATION_MUTATE"):
    pathlib.Path(os.environ["FLEET_ACTIVATION_MUTATE"]).write_text("changed after the controller read its pin\n")
for field in ("directory", "link", "expected_current", "expected_target"):
    value = request.get(field)
    if isinstance(value, str) and value.startswith("/"):
        request[field] = str(root / value[1:])
mode = os.environ.get("FLEET_ACTIVATION_MODE")
if operation == "activate" and host == "first" and mode == "corrupt":
    (pathlib.Path(request["directory"]) / "metadata.json").write_text("changed after the fleet verification")
holder = None
if operation == "activate" and host == "first" and mode == "stall":
    link = pathlib.Path(request["link"])
    key = unicodedata.normalize("NFC", unicodedata.normalize("NFC", link.name).upper())
    lock = ".atp-activate-" + hashlib.sha256(key.encode()).hexdigest()[:32] + ".lock"
    holder = open(link.parent / lock, "a+")
    fcntl.flock(holder.fileno(), fcntl.LOCK_EX)
child = subprocess.Popen([sys.executable, "-c", command[2]], stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
if holder is not None:
    (base / "activation-blocked.json").write_text(json.dumps({"ssh": os.getpid(), "helper": child.pid}))
stdout, stderr = child.communicate(json.dumps(request) + "\n")
if stderr:
    sys.stderr.write(stderr)
if operation == "activate" and host == "first" and mode == "disconnect":
    assert child.returncode == 0
    sys.stderr.write("fixture disconnected after successful publication\n")
    sys.exit(23)
if stdout:
    report = json.loads(stdout)
    prefix = str(root)
    for field in ("directory", "link", "previous_target", "target", "canonical_directory"):
        value = report.get(field)
        if isinstance(value, str) and value.startswith(prefix + "/"):
            report[field] = value[len(prefix):]
    if operation == "activate" and host == "first" and mode == "receipt-target":
        report["target"] = "/srv/releases/forged-target"
    if operation == "activate" and host == "first" and mode == "receipt-bytes":
        report["bytes"] += 1
    print(json.dumps(report), flush=True)
sys.exit(child.returncode)
`, { mode: 0o700 });
  const calls = () => readFileSync(join(root, 'calls.jsonl'), 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse);
  const args = (options = {}) => [
    script, '--checksums', options.checksums ?? checksums,
    '--checksums-sha256', options.pin ?? pin, '--dest', options.directory ?? directory,
    '--activate', link, ...(options.expect ?? ['--expect-current', previous]),
    '--activate-only', '--jobs', options.jobs ?? '1', '--timeout', '10', ...(options.hosts ?? hosts),
  ];
  const env = (options = {}) => ({ ...process.env, PATH: root + ':' + process.env.PATH,
    FLEET_ACTIVATION_ROOT: root, FLEET_ACTIVATION_MODE: options.mode,
    FLEET_ACTIVATION_MUTATE: options.mutateManifest ? checksums : undefined });
  const invoke = (options = {}) => {
    const before = calls().length;
    const result = spawnSync(process.execPath, args(options), {
      encoding: 'utf8', timeout: 20000, env: env(options),
    });
    assert.equal(result.error, undefined);
    assert.equal(result.signal, null, result.stderr);
    const rows = result.stdout.trim().split('\n').filter(Boolean).map(JSON.parse);
    return { ...result, rows, summary: rows.at(-1), calls: calls().slice(before) };
  };
  let replacements = 0;
  const replaceCurrent = (host, target) => {
    renameSync(local(host, link), local(host, link) + '.saved-' + replacements++);
    if (target !== null) symlinkSync(target, local(host, link));
  };
  return { root, hosts, directory, previous, link, names, payloads, oldPayloads, content, checksums,
    oldChecksums, pin, oldPin, local, calls, args, env, invoke, replaceCurrent,
    target: host => readlinkSync(local(host, link)) };
}

test('activation CLI publishes only a freshly verified fleet and supports reconciliation and rollback',
  { skip: process.platform === 'win32', timeout: 90000 }, async () => {
    const { renameSync } = await import('node:fs');
    const f = await activationCliFixture();
    const badPin = f.invoke({ pin: '0'.repeat(64) });
    assert.equal(badPin.status, 2);
    assert.deepEqual(badPin.calls, [], 'a wrong release-list pin must fail before any SSH command');

    const missingPath = join(f.local('second', f.directory), f.names[0]);
    renameSync(missingPath, missingPath + '.saved');
    const missing = f.invoke();
    assert.equal(missing.status, 1, missing.stderr + missing.stdout);
    assert.equal(missing.summary.activation.status, 'blocked');
    assert.deepEqual(missing.calls.map(call => call.operation), ['verify', 'verify']);
    for (const host of f.hosts) assert.equal(f.target(host), f.local(host, f.previous));
    renameSync(missingPath + '.saved', missingPath);

    const damaged = join(f.local('second', f.directory), f.names[1]);
    writeFileSync(damaged, 'wrong digest');
    const corrupt = f.invoke();
    assert.equal(corrupt.status, 1, corrupt.stderr + corrupt.stdout);
    assert.equal(corrupt.summary.activation.status, 'blocked');
    assert.ok(corrupt.calls.every(call => call.operation === 'verify'));
    for (const host of f.hosts) assert.equal(f.target(host), f.local(host, f.previous));
    writeFileSync(damaged, f.payloads[1]);

    const activated = f.invoke({ mutateManifest: true });
    assert.equal(activated.status, 0, activated.stderr + activated.stdout);
    assert.equal(activated.summary.activation.status, 'complete');
    assert.deepEqual(activated.summary.activation.activated_hosts, f.hosts);
    assert.deepEqual(activated.calls.map(call => call.operation), ['verify', 'verify', 'activate', 'activate']);
    assert.ok(activated.calls.every(call => call.checksums_sha256 === f.pin));
    assert.ok(activated.calls.filter(call => call.operation === 'activate').every(call =>
      call.expected_target === f.directory && call.expected_bytes === f.payloads.reduce((sum, bytes) => sum + bytes.length, 0)));
    assert.equal(new Set(activated.calls.map(call => call.nonce)).size, activated.calls.length);
    assert.notDeepEqual(readFileSync(f.checksums), f.content, 'the fixture changed the controller manifest after preflight');
    for (const host of f.hosts) {
      assert.equal(f.target(host), f.local(host, f.directory));
      assert.deepEqual(readFileSync(join(f.local(host, f.link), f.names[0])), f.payloads[0]);
    }
    writeFileSync(f.checksums, f.content);

    const repeated = f.invoke();
    assert.equal(repeated.status, 0, repeated.stderr + repeated.stdout);
    assert.deepEqual(repeated.summary.activation.activated_hosts, []);
    assert.deepEqual(repeated.summary.activation.already_active_hosts, f.hosts);
    assert.deepEqual(repeated.calls.map(call => call.operation), ['verify', 'verify', 'activate', 'activate']);

    writeFileSync(damaged, 'corrupted after activation');
    const drift = f.invoke();
    assert.equal(drift.status, 1, drift.stderr + drift.stdout);
    assert.equal(drift.summary.activation.status, 'blocked');
    assert.ok(drift.calls.every(call => call.operation === 'verify'), 'already-active pointers cannot bypass fresh hashes');
    writeFileSync(damaged, f.payloads[1]);

    const rollback = f.invoke({ checksums: f.oldChecksums, pin: f.oldPin, directory: f.previous,
      expect: ['--expect-current', f.directory] });
    assert.equal(rollback.status, 0, rollback.stderr + rollback.stdout);
    assert.deepEqual(rollback.summary.activation.activated_hosts, f.hosts);
    for (const host of f.hosts) {
      assert.equal(f.target(host), f.local(host, f.previous));
      assert.deepEqual(readFileSync(join(f.local(host, f.link), f.names[0])), f.oldPayloads[0]);
    }
  });

test('activation CLI preserves unexpected targets and stops after a failed or uncertain switch',
  { skip: process.platform === 'win32', timeout: 90000 }, async () => {
    const f = await activationCliFixture();
    f.replaceCurrent('first', f.local('first', '/srv/releases/unexpected'));
    const conflict = f.invoke();
    assert.equal(conflict.status, 1, conflict.stderr + conflict.stdout);
    assert.equal(conflict.summary.activation.status, 'partial');
    assert.deepEqual(conflict.calls.filter(call => call.operation === 'activate').map(call => call.host), ['first']);
    assert.deepEqual(conflict.summary.activation.unstarted_hosts, ['second']);
    assert.equal(f.target('first'), f.local('first', '/srv/releases/unexpected'));
    assert.equal(f.target('second'), f.local('second', f.previous));
    f.replaceCurrent('first', f.local('first', f.previous));

    const changed = f.invoke({ mode: 'corrupt' });
    assert.equal(changed.status, 1, changed.stderr + changed.stdout);
    assert.deepEqual(changed.calls.map(call => call.operation), ['verify', 'verify', 'activate']);
    for (const host of f.hosts) assert.equal(f.target(host), f.local(host, f.previous));
    writeFileSync(join(f.local('first', f.directory), f.names[1]), f.payloads[1]);

    const disconnected = f.invoke({ mode: 'disconnect' });
    assert.equal(disconnected.status, 1, disconnected.stderr + disconnected.stdout);
    assert.equal(disconnected.summary.activation.status, 'partial');
    assert.deepEqual(disconnected.summary.activation.uncertain_hosts, ['first']);
    assert.deepEqual(disconnected.summary.activation.unstarted_hosts, ['second']);
    assert.deepEqual(disconnected.calls.filter(call => call.operation === 'activate').map(call => call.host), ['first']);
    assert.equal(f.target('first'), f.local('first', f.directory), 'publication can survive an SSH disconnect');
    assert.equal(f.target('second'), f.local('second', f.previous));

    const recovered = f.invoke();
    assert.equal(recovered.status, 0, recovered.stderr + recovered.stdout);
    assert.deepEqual(recovered.summary.activation.already_active_hosts, ['first']);
    assert.deepEqual(recovered.summary.activation.activated_hosts, ['second']);

    for (const host of f.hosts) f.replaceCurrent(host, 'releases/previous-build');
    const relative = f.invoke({ expect: ['--expect-current', 'releases/previous-build'] });
    assert.equal(relative.status, 0, relative.stderr + relative.stdout);
    assert.deepEqual(relative.summary.activation.activated_hosts, f.hosts);
    for (const host of f.hosts) f.replaceCurrent(host, null);
    const firstDeployment = f.invoke({ expect: ['--expect-absent'] });
    assert.equal(firstDeployment.status, 0, firstDeployment.stderr + firstDeployment.stdout);
    assert.deepEqual(firstDeployment.summary.activation.activated_hosts, f.hosts);
  });

test('activation CLI rejects success receipts that disagree with the verified target or byte count',
  { skip: process.platform === 'win32', timeout: 60000 }, async () => {
    for (const mode of ['receipt-target', 'receipt-bytes']) {
      const f = await activationCliFixture();
      const result = f.invoke({ mode });
      assert.equal(result.status, 1, result.stderr + result.stdout);
      assert.equal(result.summary.activation.status, 'partial');
      assert.deepEqual(result.summary.activation.activated_hosts, []);
      assert.deepEqual(result.summary.activation.uncertain_hosts, ['first']);
      assert.deepEqual(result.summary.activation.unstarted_hosts, ['second']);
      assert.deepEqual(result.calls.filter(call => call.operation === 'activate').map(call => call.host), ['first']);
      assert.equal(f.target('first'), f.local('first', f.directory), 'the fixture changed only evidence after publication');
      assert.equal(f.target('second'), f.local('second', f.previous));
      const reconciled = f.invoke();
      assert.equal(reconciled.status, 0, reconciled.stderr + reconciled.stdout);
      assert.deepEqual(reconciled.summary.activation.already_active_hosts, ['first']);
      assert.deepEqual(reconciled.summary.activation.activated_hosts, ['second']);
    }
  });

test('cancelling activation drains the real SSH helper waiting for its publication lock',
  { skip: process.platform !== 'linux', timeout: 30000 }, async () => {
    const { spawn } = await import('node:child_process');
    const { existsSync } = await import('node:fs');
    const f = await activationCliFixture();
    const marker = join(f.root, 'activation-blocked.json');
    const controller = spawn(process.execPath, f.args(), {
      stdio: ['ignore', 'pipe', 'pipe'], env: f.env({ mode: 'stall' }),
    });
    let stdout = '', stderr = '';
    controller.stdout.on('data', chunk => { stdout += chunk; });
    controller.stderr.on('data', chunk => { stderr += chunk; });
    const completion = new Promise((resolve, reject) => {
      const deadline = setTimeout(() => {
        controller.kill('SIGKILL');
        reject(new Error('activation controller did not finish within 20 seconds'));
      }, 20000);
      controller.on('error', error => { clearTimeout(deadline); reject(error); });
      controller.on('close', (code, signal) => { clearTimeout(deadline); resolve({ code, signal }); });
    });
    const running = pid => {
      try { return !/^\d+ \(.*\) Z /.test(readFileSync('/proc/' + pid + '/stat', 'utf8')); }
      catch (error) { if (error.code === 'ENOENT') return false; throw error; }
    };
    try {
      const deadline = Date.now() + 10000;
      while (!existsSync(marker)) {
        assert.ok(Date.now() < deadline, 'activation helper did not reach its lock wait ' + stderr);
        await new Promise(resolve => setTimeout(resolve, 20));
      }
      const children = JSON.parse(readFileSync(marker, 'utf8'));
      assert.ok(running(children.ssh) && running(children.helper), 'real remote-helper processes must be live');
      controller.kill('SIGTERM');
      const result = await completion;
      assert.deepEqual(result, { code: 1, signal: null }, stderr + stdout);
      const summary = JSON.parse(stdout.trim().split('\n').at(-1));
      assert.equal(summary.activation.status, 'cancelled');
      assert.deepEqual(summary.activation.unstarted_hosts, ['second']);
      assert.deepEqual(f.calls().filter(call => call.operation === 'activate').map(call => call.host), ['first']);
      assert.equal(f.target('second'), f.local('second', f.previous));
      assert.equal(running(children.ssh), false, 'SSH fixture must retire before controller completion');
      assert.equal(running(children.helper), false, 'blocked publication helper must retire before controller completion');
    } finally {
      controller.kill('SIGKILL');
      await completion.catch(() => {});
    }
  });
