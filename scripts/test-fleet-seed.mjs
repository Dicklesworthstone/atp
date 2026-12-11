import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { distribute, fleetOptions, verifiedReceipt } from '../skills/atp/scripts/fleet-seed.mjs';

const digest = 'a'.repeat(64);
const options = { seed: 'seed', file: '/srv/releases/archive', sha256: digest };
function receipt(donor) {
  const hosts = Array.isArray(donor) ? donor : [donor];
  return JSON.stringify({
  event: 'atp_bond_pull', transport: 'rq', transport_preference: 'ssh', descriptor_host: hosts.at(-1),
  donors: hosts.map(host => ({ host, ssh_tunnel: { live_forward_wired: true, symbol_transport: 'control-stream' } })),
  donor_hosts: hosts, verified_file_sha256: digest, receiver: { event: 'atp_bond_receive',
    transport: 'rq', committed: true, enrolled_donors: hosts.length, files: 1,
    bytes_received: 80, transfer_id: '1f'.repeat(16) },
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
    'console.log(JSON.stringify({event:"atp_bond_pull",transport:"rq",transport_preference:"ssh",donors,donor_hosts:hosts,descriptor_host:hosts.at(-1),verified_file_sha256:pin,receiver:{event:"atp_bond_receive",transport:"rq",committed:true,files:1,enrolled_donors:hosts.length,bytes_received:bytes.length,transfer_id:"ab".repeat(16)}}));',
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
    "  if (mode === 'wrong-path') fail.source += '.other';",
    "  if (mode === 'mixed') console.log('{}');",
    "  if (mode === 'duplicate-status') { console.log(JSON.stringify(fail).replace('\"receiver_started\":false', '\"receiver_started\":true,\"receiver_started\":false')); process.exit(1); }",
    "  console.log(JSON.stringify(fail)); process.exit(mode === 'disconnect' ? 255 : 1);",
    "}",
    "console.log(JSON.stringify({event:'atp_bond_pull', transport:'rq', transport_preference:'ssh',",
    "  donor_hosts: donors, descriptor_host: donors[0], verified_file_sha256: sha,",
    "  donors: donors.map(host => ({host, ssh_tunnel:{live_forward_wired:true, symbol_transport:'control-stream'}})),",
    "  receiver:{event:'atp_bond_receive', transport:'rq', committed:true, files:1,",
    "    enrolled_donors:donors.length, bytes_received:80, transfer_id:'a1'.repeat(16)}}));",
  ].join('\n');
  writeFileSync(join(dir, 'ssh'), fixture, {mode: 0o700});
  for (const mode of ['retry', 'exhausted', 'started', 'wrong-pin', 'wrong-host', 'wrong-path', 'mixed', 'disconnect', 'duplicate-status']) {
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
