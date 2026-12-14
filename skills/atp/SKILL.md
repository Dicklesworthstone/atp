---
name: atp
description: >-
  Run, debug, and tune atp transfers (fountain-coded rsync alternative). Use
  when sending files with atp, picking transports or security tiers, reading
  reports, or embedding the asupersync crate.
dependencies:
  - "atp release binary (install.sh) — debug builds are orders of magnitude slower at RaptorQ decode"
  - "Both ends run atp; explicit tuning flags must match on both ends"
---

# atp — fountain-coded file transfer

<!-- TOC: Dispatch | One Rule | Transport Policy | Peer Profiles | Update/Install | Release compatibility | Choose a Transport | Canonical Invocations | Exit Codes & Report | Gotchas | Failure→Fix | Anti-Patterns | Reference Index -->

## Dispatch (start here)

| You need to… | Do |
|--------------|----|
| Install or update atp (either end) | Update section below — one-liner, safe to re-run, keeps both ends on the same version |
| Roll atp out across the user's ssh machines | `scripts/fleet-install.sh --list`, ASK the user which hosts (all or some), then run it with their picks |
| Send to a machine you've sent to before | `~/.config/atp/peers/<host>.md` — reuse the saved command verbatim; do NOT rediscover transport/certs/data-host |
| Verify atp works in this environment | `scripts/smoke.sh` for authenticated RQ, or `scripts/smoke.sh --transport all` for TCP, RQ, and QUIC |
| Verify authenticated RQ delta reuse with matching source builds | `scripts/smoke.sh --rq-resync` checks full, edited and unchanged transfers. Add `--peer HOST --address IP` for a trusted network with a known SSH host key. |
| Verify encrypted QUIC delta reuse with matching source builds | `scripts/smoke.sh --transport quic --quic-resync` checks full, edited and unchanged transfers. Add `--peer HOST --address IP` for a known SSH host. Requires OpenSSL on the controller. |
| Send/receive a file or tree | Canonical Invocations below — pick the row from Choose a Transport first |
| Judge whether a transfer succeeded | exit code 0, or pipe the report into `scripts/check-report.sh` |
| Check what was published locally after an interrupted receive or SSH pull | `scripts/check-report.sh --local-commit receiver.json` checks the receiver’s recorded publication and identifies later errors. |
| Decode an error message | Failure→Fix table, then [TROUBLESHOOTING.md](references/TROUBLESHOOTING.md) |
| Look up a flag's exact semantics | [CLI.md](references/CLI.md) |
| Set up keys/certs, tune a lossy link, benchmark | [OPERATIONS.md](references/OPERATIONS.md) |
| Embed transfer capability in a Rust project | [LIBRARY.md](references/LIBRARY.md) — atp is the `asupersync` crate's transfer subsystem |
| Pull one file/tree from MANY machines at once (multi-donor "bonding") | `atp bond-pull SRC DEST --donors u@h1,u@h2 --advertise <my-ip:port>` — one command; see Multi-Donor Pull below (binaries ≥ v0.3.8 / current main) |

## One Rule

Never trade integrity for speed, and never claim a speed atp did not earn.
Every transfer is SHA-256 verified and fails closed; every performance claim
must trace to the append-only evidence ledger (see Provenance). If a transfer
did not commit (`"committed": true` in the JSON report), it did not happen.

## Transport Policy (standing owner preference)

**"Optimal" means the fountain tiers: always `quic` (RaptorQ symbols under
TLS 1.3); `rq` as the fallback when QUIC is blocked. Never plain `tcp` for
interactive sends** — the fountain-coded data plane is the entire point of
atp; a tcp transfer is what rsync already does. QUIC/TLS is built into every
atp binary. For QUIC over SSH bootstrap, pass the remote receiver's
`--server-cert` and `--server-key` paths to `atp send`. The Choose a Transport table
below is generic protocol guidance, not permission to pick tcp for
convenience.

## Peer Profiles (zero-rediscovery repeat sends)

- Before any send, check `~/.config/atp/peers/<host>.md`. If present, reuse
  the saved command verbatim — transport, `--data-host`, cert paths,
  `--server-name`, quirks are already solved.
- After the first successful transfer to a NEW peer (or when settings
  change), write that file: the exact working command, why each non-default
  flag is there, cert locations + expiry, last-verified date + result.
  Template: [PEER-TEMPLATE.md](references/PEER-TEMPLATE.md).
- Profiles live under `~/.config/atp/` — NOT inside the skill folder — so
  skill upgrades/reinstalls never delete them, and both the Claude and Codex
  copies of the skill share them.
- Profiles carry no secrets: quic needs no symbol key (TLS AEAD covers it)
  and ssh bootstrap generates per-transfer rq keys; store only paths/flags.

## Update / Install (do this when versions lag or differ)

When `atp --version` on either end is older than the release covered below
— or the two ends differ — update BEFORE debugging flag or behavior
mismatches; explicit tuning flags must match across the pair and defaults
evolve. The installer is idempotent and safe to re-run:

```bash
# Linux / macOS (also fine over ssh for the remote end)
curl -fsSL https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.sh | bash
```

```powershell
# Windows (PowerShell 5.1+)
irm https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.ps1 | iex
```

Pin a version with `bash -s -- --version vX.Y.Z` / `-Version vX.Y.Z`;
`--skill` also refreshes this skill. Verify after: `atp --version` +
`scripts/smoke.sh`.

**Fleet rollout**: offer to install/update atp on the user's ssh machines.
`scripts/fleet-install.sh --list` enumerates concrete `~/.ssh/config` hosts;
present the list and let the user choose all or some (never assume), then
`scripts/fleet-install.sh <picks…>` (or `--all`). BatchMode ssh (no
password hangs), idempotent, per-host `HOST/STATUS/version` verdicts,
with automatic installation on Linux, macOS, and native Windows x64 remotes.
Windows hosts use `install.ps1` through Windows PowerShell; the local machine
needs Bash and Python 3.6+ on Linux/macOS, plus `iconv` and `base64` to encode
Windows commands. Listing hosts with `--list` does not require Python. To roll out one release
across selected hosts, use `scripts/fleet-install.sh --version v0.3.8 host1 host2`.
Each host downloads the tagged installer completely, runs its verification, and
checks the version at the installed path before reporting success. A fresh peer machine
becoming reachable is a natural moment to offer this.

Use `--jobs N` to install on 1–64 hosts concurrently (default 1). Set
`--timeout SECONDS` for a per-host limit from 1–86400 seconds; the default is
300 seconds for release/offline installs and 3600 for source builds. Queued
hosts receive their own full deadline when scheduled. Results remain in the
chosen host order, and duplicate host arguments are rejected before connecting.
A timed-out host reports `FAILED` while other selected hosts continue.
Cancellation stops the controller's local worker groups and SSH sessions;
inspect timed-out hosts before retrying because a remote compiler or installer
can outlive its SSH session.

For matching source builds, use `scripts/fleet-install.sh --from-source <picks…>`;
use `--with-zstd` to build the negotiated compression codec on every selected
peer. Add `--with-local-sync` to deploy the local directory commands to selected
Linux/glibc hosts. It can be combined with `--with-zstd`. The controller
stages the installers and resolves one source pin before
the rollout. `--source-rev SHA` selects an exact upstream commit; `--version`
selects a release pin and checks the executable version. Source rollouts require
native build tools and outbound access on each host, rebuild matching versions,
and report the source revision and features with the installed version. Run the
transfer smoke test afterward or request it during installation. Use
`--verify-transfer quic --peer-address HOST=IP` with a reachable IP for each
selected host, known host keys, a matching local ATP sender and OpenSSL.
The helper checks the installed binary and reports the SHA-256 and elapsed
milliseconds for each verified transport. For matching source builds,
`--verify-transfer quic --quic-resync` verifies encrypted chunk reuse and a
zero-payload retry. On a trusted network, use `--verify-transfer rq --rq-resync`
or `--verify-transfer all --rq-resync --quic-resync`. Check the per-tier
changed and unchanged byte counts alongside the digest.
Verification failures leave the installed binary in place and fail that host.

## Distribute a pinned artifact across a fleet

Use `scripts/fleet-seed.mjs` from a Linux/macOS controller with Node.js 20+
and matching ATP source builds on participating hosts. Supply an absolute
regular-file path, the SHA-256 from the release record, and explicit recipients:

```bash
node scripts/fleet-seed.mjs --seed build@seed \
  --file /srv/releases/release.tar --sha256 "$RELEASE_SHA256" \
  --jobs 4 deploy@edge1 deploy@edge2 deploy@edge3
```

Recipients pull directly from donors; a verified successful receiver becomes
another donor. Repeat `--seed HOST` for more initial copies, or use
`--donors-per-transfer N` to combine free donors. Each recipient needs SSH
access to all potential donors, including recipients promoted after completion.

For a fast seed serving slower receivers, `--uploads-per-donor 2` lets it
feed two independent pulls at once. Each donor can appear only once within
a given pull. `--jobs` still limits total concurrent recipients. The default
is one upload per donor. With multiple uploads, the helper divides
`--bwlimit` evenly among the configured slots and rounds down to whole
bytes per second. Idle slots leave part of that budget unused.

By default every donor uses an SSH stream. Only on an explicitly authorized
trusted network, add `--allow-udp RECIPIENT=IPv4` with the exact recipient
alias and a reachable address on that host. This opens TCP and UDP listeners
on that interface. The pinned binary probes each donor, prefers a reachable
tailnet or direct path and can fall back to SSH. Direct RQ lacks encryption.
The controller checks each route before promoting a recipient.

When the initial donors are unknown, replace `--seed HOST` with `--inventory`
and list all authorized hosts as positional arguments. This read-only scan
reports donors, missing files and rejected hosts. Use `--discover` in its place
to inspect again and distribute from verified copies to missing paths. Both
modes require Python 3 on every host and exclude `--resume`. Read-only
inventory also excludes `--source`.
Conflicted or inaccessible hosts stay untouched and cause a failure exit.

With a local release, use `--source ./release.tar` without `--seed` to
discover copies first and supply only enough missing copies to start a
cascade. Candidate hosts are tried in argument order. The default needs one
verified donor, or choose a higher `--min-donors` with `--donors-per-transfer`.
When hosts cannot contact each other, add `--controller-only` to `--source`
and omit discovery, seed and peer options. This inspects, uploads and verifies
directly over outbound SSH with up to `--jobs` concurrent hosts. In both
modes `controller_committed` is a subset of the total recipient `committed`.

For partially connected fleets, `--source-fallback-after 2` with automatic
`--source` allows a controller upload after two explicit peer preflight
rejections or earlier route exhaustion. A verified copy can seed the
remaining hosts. Omit `--seed` and `--min-donors`. A timeout, interrupted
publication or ambiguous receipt never authorizes a fallback upload.

To tolerate an unavailable extra donor, combine `--donors-per-transfer 3` with
`--min-donors 2`. The scheduler reserves at least two donors for every started
recipient, and promotion still requires a verified native commit and explicit
outcomes for all selected donors. Without the minimum option, all selected
donors must enroll. Insufficient capacity leaves recipients unstarted with a
reason. `--bwlimit BYTES_PER_SEC` caps each donor's encoded symbol traffic,
including repairs; total fleet traffic can reach the active donor count times
the cap, with additional SSH overhead.

Set `--max-bytes BYTES` for artifacts above the default 4 GiB limit. The helper
passes the limit to seed uploads, file inspections, and bonded pulls, and rejects
oversized descriptors or receipts. Local snapshot preparation checks the initial
size and enforces the limit while copying, before any host is contacted.
The helper sizes bonded blocks automatically. Set the limit to the known
artifact size when using uninspected seeds to keep the initial blocks small.
The pinned bonded format supports up to 20,214,835,200 bytes per regular file.
For a larger local source, use `--controller-only` and raise `--max-bytes`.
Promotion requires a receipt for the exact destination and matching byte count.

Add `--source ./local-release.tar` to prepare the selected seeds automatically.
The controller needs the matching ATP source build (`--local-atp PATH` chooses
it separately from remote `--atp`), and seeds need Python 3. A private snapshot
is hashed against the supplied release digest before SSH and uses the remote
filename; reserve temporary space for one full artifact copy. Matching seed
files are reused, only missing seed paths receive an outbound SSH-stdio upload,
and a fresh remote descriptor must verify the exact file after uploading.
The strict SSH wrapper requires an executable `TMPDIR` with no colon in
its path. Seed preparation is bounded by
`--jobs`, requires no inbound SSH access to the controller, and can run alone
by omitting recipients. `--bwlimit` applies to later bonded transfers, not
these initial uploads. Seed outcomes are reported separately; a failed or
unstarted seed produces a failure exit even if healthy seeds finish recipients.

For a multi-file release, replace `--file` and `--sha256` with
`--checksums ./dist/SHA256SUMS --dest /srv/releases/v42`. Use a trusted
UTF-8 GNU checksum list of relative POSIX paths, optionally prefixed with
one `./`. Use exact directory spelling, avoid aliases and file/directory
collisions, and keep both trees under exclusive control. Internal symlinks
are rejected and destination parents are created as needed. With
`--inventory` each artifact gets
a read-only scan. Supply `--source-dir ./dist` for local seeding or let
verified remote copies supply each file. Files run in order with bounded
concurrency per file. Check `failed_files` and `unstarted` in the final
`atp_fleet_release_complete` record before activating the release.
Publication is per file. A repeat run reuses verified copies. Pin the exact
list with `--checksums-sha256 HEX` from a trusted release record. Use
`--verify-only` in place of inventory or transfer options to recheck all
files and fail on missing content. Check `complete_hosts` and
`incomplete_hosts` for the requested targets.

For deployable permissions, add `--file-mode 0644` and repeat
`--path-mode 0755:bin/app` or `--path-mode 0600:config/private.json` for
exact listed paths. Omit the default to change only selected paths. Use
ordinary owner-readable octal modes without world-write or special bits.
Preparation starts after all file placements succeed, verifies the entire
release before chmod, and rejects changed files with multiple hard links.
Check `permissions.status` and `complete_hosts` before consuming a release.
Repeat the same mode flags with `--verify-only` or `--activate-only` to
check permissions without repairing them; `--inventory` excludes mode
flags. After interrupted preparation, ensure remote work is idle and
rerun distribution to finish the policy before activation.

After interruption, first ensure remote transfers have stopped, then rerun
the same list with `--resume`. This requires Python 3 on recipients. Fresh
read-only inspection skips exact matching regular files and admits those hosts
as donors. Only explicit missing paths receive a new transfer; mismatches,
links, permission errors, unsupported binaries, and disconnected inspections
fail without transferring to that recipient. The final JSON counts newly
`committed` and verified `already_present` recipients separately, plus `failed`
and `unstarted`. Keep donors immutable and destination paths under exclusive
access throughout the rollout. This reuses whole artifacts, not partial ranges.
`--timeout SECONDS` bounds each SSH operation; cancellation drains local SSH
and proxy process groups, but cannot guarantee remote work has stopped.

## Release compatibility

- The v0.3.8 release packages seven platform binaries. Check `atp --version`
  on each peer when choosing commands.
- Since v0.3.7 `--symbol-size` is **automatic per transport** (1400 on rq,
  1144 on quic). Pre-0.3.7 binaries require `--symbol-size 1144` by hand on
  QUIC or they fail closed at startup.
- `--rq-auth-key-hex` on `--transport quic` is ignored (QUIC's TLS 1.3 AEAD
  already authenticates datagrams); ≥0.3.7 prints a notice saying so.
- Bonded transfers require v0.3.8 or newer on each peer.
- Honest losing cells (do not oversell): encrypted single huge files on
  pristine fast links (rsync-over-ssh ~1.5×, trees ~2.5×); sender RSS can
  peak ~10× rsync's on 2–10% loss links (receiver stays ≤ 18 MB).

## Choose a Transport

(Generic protocol guidance — the Transport Policy above overrides this for
interactive sends: quic first, rq fallback.)

| Situation | Transport | Auth you must provide |
|-----------|-----------|----------------------|
| CLI default; scripted/legacy pipelines | `tcp` | none |
| Lossy/latent link (Wi-Fi, WAN, cross-continent) | `rq` | `atp rq-keygen` key on both ends, or `--rq-allow-unauthenticated-lab` on both (trusted lab only) |
| Encryption required | `quic` | receiver `--server-cert/--server-key`; sender `--ca` unless the cert chains to a system root |
| "Just pick the best" | `auto` (quic→rq→tcp) | **only engages beyond TCP with `--no-delta`** (br-asupersync-dg8juf) |

Receiver `--transport` must match the sender's data plane. `rq` refuses to
run unauthenticated unless BOTH ends explicitly opt into the lab tier.

## Canonical Invocations

```bash
# Encrypted fountain tier (quic — the policy default; certs per OPERATIONS.md)
atp recv ./inbox --listen 0.0.0.0:8472 --transport quic --once \
  --server-cert cert.pem --server-key key.pem
atp send ./dataset receiver.example.com:8472 --transport quic \
  --ca ca.pem --server-name receiver.example.com

# SSH starts the QUIC receiver with its remote certificate and key.
atp send ./dataset user@receiver.example.com:/backups/dataset --transport quic \
  --server-cert /etc/atp/chain.pem --server-key /etc/atp/server.key \
  --ca ca.pem --server-name receiver.example.com

# Authenticated fountain tier (rq — the fallback; one shared key, no certs)
KEY=$(atp rq-keygen)                                   # once; or ATP_RQ_AUTH_KEY_HEX
atp recv ./inbox --listen 0.0.0.0:8472 --transport rq --once --rq-auth-key-hex "$KEY"
atp send ./dataset host:8472 --transport rq --rq-auth-key-hex "$KEY"

# ssh-bootstrap one-liner — say --transport rq explicitly: the CLI default is
# tcp, which violates the policy; rq bootstrap auto-generates a per-transfer
# key (quic bootstrap works too once the peer has certs — see the profile)
atp send ./dataset user@host:/backups/dataset --transport rq

atp serve ./inbox --transport rq --rq-auth-key-hex "$KEY"   # persistent daemon
atp send ./dataset host:8472 --dry-run                 # plan JSON, sends nothing
```

## Multi-Donor Pull (bonding — N machines feed one receiver)

Donors holding a **byte-identical** copy each spray a residue-disjoint slice
of the same RaptorQ fountain; any K symbols from any mix reconstruct each
block, a dead donor's repair windows are reallocated to the survivors, and
goodput scales with donor count. Enrollment assigns each donor its
index/slice server-side; commit stays fail-closed sha+merkle.

```bash
# One command on the receiving machine (donors need atp on PATH via ssh):
atp bond-pull /data/big.tar ./inbox --donors ubuntu@h1,ubuntu@h2,ubuntu@h3 \
  --advertise 10.0.0.5:8473        # control address donors dial — explicit,
                                   # never inferred; wildcard fails closed

# Or run the legs yourself:
atp bond-recv ./inbox /local/byte-identical-copy --expect-donors 2 --listen 0.0.0.0:8473
atp bond-donate /data/big.tar --to receiver:8473     # on each donor
```

`bond-recv` standalone needs a local byte-identical SOURCE to derive the
transfer descriptor (the protocol never transmits it; enrollment fail-closes
on any transfer-id/merkle/metadata mismatch). `bond-pull` removes that need
by fetching the descriptor from the first donor over ssh. Descriptors commit
the portable content shape, so fleet replicas with different mtimes/OSes
still agree. Report adds `enrolled_donors`, per-donor `donor_ingress`, and
`reallocated_repair_windows`.

## Exit Codes & Report

Contract (from `main()`): **exit 0 ⇒ the transfer committed and verified;
exit 1 ⇒ failed closed** with `atp failed: <reason>` on stderr. The JSON
report is on **stdout**, diagnostics on **stderr** — capture them separately
(`atp send … > report.json 2> diag.log`). Never parse stderr.

Reading the report — check in this order:

1. `committed` — false means nothing was written to the destination.
2. `sha_ok` / `merkle_ok` — the integrity verdict (fail-closed; a false here
   with committed=true cannot happen).
3. `feedback_rounds` — 0 on clean links; growing numbers mean loss-driven
   repair rounds (expected on bad links, suspicious on a LAN).
4. `bytes_*`, wall time, `transport` — what actually ran (matters with auto).

## Remaining Gotchas (real, by design)

- **Transfers > 4 GiB**: raise `--max-bytes` on **both** ends (deliberate
  fail-closed ceiling, not a capability limit).
- **`auto` + delta**: the QUIC→RQ ladder only engages with `--no-delta`;
  otherwise auto = tcp. Explicit `--transport rq|quic` work fine with delta.
- **Delta sidecar port**: the receiver's planner listens on **listen-port+1**.
  If firewalled, transfers still work — sender warns and falls back to
  full-object transfer.
- **Explicit tuning flags must match both ends** (`--symbol-size`,
  `--max-block-size`, `--repair-overhead`). Defaults always agree; only
  explicit values can diverge.
- **`Address already in use`** right after a previous run = TIME_WAIT; wait a
  few seconds or change `--listen` port.
- Not an rsync drop-in: no `--exclude`, no `--delete`, no mirror-mode
  semantics. It moves data fast and verified; it is not a mirroring toolchain.

## Failure → Fix (fast path)

| Symptom | Cause | Fix |
|---------|-------|-----|
| `direct rq transfers require symbol authentication` | rq without key | `atp rq-keygen` → both ends, or lab flag on both |
| QUIC cert error at handshake | verification working as designed | `--ca` must sign the receiver's cert; `--server-name` must match a SAN (defaults to target host) |
| `object size exceeds limit` | 4 GiB guard | `--max-bytes N` on both ends |
| `max_datagram_size (1200) must be at least symbol_size…` | explicit oversize on quic (or pre-0.3.7 binary) | drop the flag; upgrade |
| Slow transfers, high CPU | debug build | use release binaries / install.sh |
| Connect/handshake timeout ~30–60 s | wrong port, UDP blocked, or another process on the socket pair | verify reachability; check the sidecar port too |

More: [TROUBLESHOOTING.md](references/TROUBLESHOOTING.md)

## Anti-Patterns

- **Don't "fix" an auth error with `--rq-allow-unauthenticated-lab`** on a
  real link — it disables symbol auth on both ends. Generate a key instead.
- **Don't look for a QUIC skip-verify flag.** There isn't one; fix the cert
  chain / `--server-name` instead.
- **Don't benchmark or bisect with a debug build** — RaptorQ decode is
  orders-of-magnitude slower; every conclusion will be wrong.
- **Don't set `--symbol-size` on one end only.** Omit it everywhere (defaults
  agree) or set it identically on both.
- **Don't compare against lazy rsync.** Claims are only valid vs
  `-aW --inplace --no-compress` (+ `aes128-gcm` over ssh) — see OPERATIONS.md.
- **Don't retry a failed transfer blind.** Read `atp failed: <reason>` on
  stderr first — fail-closed errors state the exact fix.
- **Don't interpret "optimal" as "least setup" and quietly use tcp.** The
  owner's standing policy is quic (rq fallback); tcp forfeits the fountain
  data plane that justifies using atp at all.
- **Don't rediscover a known peer.** Check `~/.config/atp/peers/<host>.md`
  first; write it after any first successful transfer.

## Reference Index

| Need | Read |
|------|------|
| Full flag reference per subcommand, env vars, per-transport resolution | [CLI.md](references/CLI.md) |
| Playbooks: keys/certs, ssh bootstrap, daemon, tuning, honest benchmarking | [OPERATIONS.md](references/OPERATIONS.md) |
| Exact error strings → root cause → fix | [TROUBLESHOOTING.md](references/TROUBLESHOOTING.md) |
| Library embedding (crate features, Cx runtime, module map) | [LIBRARY.md](references/LIBRARY.md) |
| Save a known-good peer setup for instant reuse | [PEER-TEMPLATE.md](references/PEER-TEMPLATE.md) → `~/.config/atp/peers/<host>.md` |
| Where these claims come from (ledger, beads, commits) | [PROVENANCE.md](references/PROVENANCE.md) |

Source of truth when this skill disagrees with reality: the asupersync
source at the commit pinned in this repo's `UPSTREAM_REV`, then `atp --help`
from the exact binary in use, then this skill. File a bead when they diverge.
