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
const receipt = donor => JSON.stringify({
  event: 'atp_bond_pull', transport: 'rq', transport_preference: 'ssh', descriptor_host: donor,
  donors: [{ host: donor, ssh_tunnel: { live_forward_wired: true, symbol_transport: 'control-stream' } }],
  donor_hosts: [donor], verified_file_sha256: digest, receiver: { event: 'atp_bond_receive',
    transport: 'rq', committed: true, enrolled_donors: 1, files: 1,
    bytes_received: 80, transfer_id: '1f'.repeat(16) },
});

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
    'const a=process.argv.slice(2), arg=k=>a[a.indexOf(k)+1], d=arg("--donors"), r=process.env.TEST_RECEIVER;',
    'const name=path.basename(a.at(-2)), root=process.env.TEST_ROOT, pin=arg("--expect-file-sha256");',
    'if(a[0]!=="bond-pull"||a.at(-1)!==path.dirname(a.at(-2))||arg("--transport")!=="ssh"||arg("--listen")!=="127.0.0.1:0") process.exit(19);',
    'const bytes=fs.readFileSync(path.join(root,d,name));',
    'if(crypto.createHash("sha256").update(bytes).digest("hex")!==pin) process.exit(20);',
    'fs.writeFileSync(path.join(root,r,name),bytes);',
    'console.log(JSON.stringify({event:"atp_bond_pull",transport:"rq",transport_preference:"ssh",donors:[{host:d,ssh_tunnel:{live_forward_wired:true,symbol_transport:"control-stream"}}],donor_hosts:[d],descriptor_host:d,verified_file_sha256:pin,receiver:{event:"atp_bond_receive",transport:"rq",committed:true,files:1,enrolled_donors:1,bytes_received:bytes.length,transfer_id:"ab".repeat(16)}}));',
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
});
