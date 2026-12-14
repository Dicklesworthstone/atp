<p align="center">
  <img src="atp_illustration.webp" alt="atp: fountain-coded file transfer" width="800">
</p>

# atp

<div align="center">

[![License: MIT+Rider](https://img.shields.io/badge/License-MIT%2BOpenAI%2FAnthropic%20Rider-blue.svg)](./LICENSE)
[![Release](https://img.shields.io/github/v/release/Dicklesworthstone/atp)](https://github.com/Dicklesworthstone/atp/releases/latest)
[![Rust](https://img.shields.io/badge/Rust-nightly-orange.svg)](https://www.rust-lang.org/)
[![Platforms](https://img.shields.io/badge/Platforms-Linux%20%7C%20macOS%20%7C%20Windows-lightgrey.svg)](#installation)
[![Source](https://img.shields.io/badge/Source-asupersync-8A2BE2.svg)](https://github.com/Dicklesworthstone/asupersync)

**Fountain-coded file transfer that outruns tuned rsync on real networks.**

RaptorQ erasure coding over raw UDP or QUIC turns loss into a repair budget
instead of a retransmit stall. Every transfer is SHA-256 verified end-to-end and fails closed.

<h3>Quick Install</h3>

One command, nothing else to install first:

```bash
# Linux / macOS
curl -fsSL https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.sh | bash
```

```powershell
# Windows (PowerShell 5.1+)
irm https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.ps1 | iex
```

</div>

---

## TL;DR

**The Problem**: rsync, scp, and sftp all ride a single TCP stream. TCP interprets packet loss as congestion and collapses its window, so on real
links (WAN latency, Wi-Fi loss, congested paths, cross-continent hops) throughput
degrades roughly with `1/(RTT·√loss)`. A 2% loss rate on an 80 ms link doesn't slow a
TCP transfer down by 2%; it can slow it down by 10× or stall it entirely. And every
lost packet costs at least a round trip to repair, because TCP must re-send *exactly
the bytes that were lost*.

**The Solution**: `atp` encodes each file into **RaptorQ fountain symbols (RFC 6330)**.
Any K(+ε) of the N symbols sprayed at the receiver reconstruct the data. No symbol
is special, so *which* packets got lost doesn't matter, only *how many*. Loss stops being
a latency problem (round trips per lost packet) and becomes a bandwidth line item
(a few percent of repair symbols). Feedback is a small number of bounded rounds, not
a per-packet ACK conversation. On the fountain transports (`rq`/`quic`), the
default zero-loss hint selects a paced reliable source stream so clean links do
not pay the FEC tax; lossy paths require an explicit loss hint today. (The
out-of-the-box `--transport` default is plain TCP; pick `rq` or `quic` to get
any of this.)

### Why atp?

| Feature | What It Means |
|---------|---------------|
| **Loss-tolerant data plane** | RaptorQ symbols over UDP/QUIC turn packet loss into repair traffic instead of per-loss retransmit stalls. Across the displayed harsh-regime cells (10% loss + reorder + dup + 200 ms RTT), atp's geomean is **~1.9× faster than tuned rsync** |
| **Fail-closed verification** | SHA-256 over every file (and a Merkle-committed manifest for trees). Bytes are staged, verified, then committed; a failed transfer never leaves partially-written garbage in the destination |
| **Fast on clean links too** | Adaptive path on the rq/quic transports: a BBR-style delivery-rate-sampled, gain-cycled stream on clean links (~946 Mbit/s on a 1 Gbit path), fountain spray under loss. atp beats tuned rsync on large clean transfers as well (500 MB: 4.52 s vs 5.13 s) |
| **Small files & trees** | Trees are packed (2,000 small files → 1 wire entry) and Merkle-verified. 500 KB transfers run 2.9–4.8× faster than rsync across all four link regimes |
| **Explicit security tiers** | Plain TCP is the unauthenticated default; raw UDP can use lab plaintext or per-symbol HMAC; QUIC provides TLS 1.3 with fail-closed certificate verification. v0.3.8's `auto --no-delta` may select a weaker tier; source builds require explicit permission for unencrypted fallback |
| **rsync-like delta re-sync** | Content-defined chunking (FastCDC) + IBLT set reconciliation + sub-chunk rolling-checksum diffs move only what changed, and the reconstruction is still hash-verified, so a checksum collision can never commit wrong bytes |
| **Multi-donor bonding** | N machines holding the same file feed one receiver simultaneously — disjoint slices of one fountain, donor-death repair reallocation, one `bond-pull` command (binaries after v0.3.7) |
| **1-RTT startup** | QUIC handshake instead of ssh session setup: encrypted 500 KB transfers are **3–5× faster** than rsync-over-ssh |

---

## Quick Example

```bash
# 0. One-time: generate a symbol-authentication key (32 bytes, hex) and share
#    it with both machines (env var ATP_RQ_AUTH_KEY_HEX also works)
ATP_RQ_AUTH_KEY_HEX=$(atp rq-keygen)
export ATP_RQ_AUTH_KEY_HEX

# 1. On the receiving machine
atp recv ./inbox --listen 0.0.0.0:8472 --transport rq --once

# 2. On the sending machine: file or directory, fountain-coded over UDP
atp send ./dataset receiver.example.com:8472 --transport rq

# rsync-style one-liner: SSH-bootstrap a remote receiver, then stream directly
# (needs `atp` on the remote host; a per-transfer auth key is generated for you)
atp send ./dataset user@receiver.example.com:/backups/dataset --transport rq

# Pull one file from your whole fleet at once (multi-donor bonding)
atp bond-pull /data/big.tar ./inbox --donors ubuntu@h1,ubuntu@h2 --advertise 10.0.0.5:8473

# Long-running receive daemon (accepts transfer after transfer)
atp serve ./inbox --transport rq

# See exactly what would be sent (file list, sizes, Merkle root) without connecting
atp send ./dataset receiver.example.com:8472 --dry-run
```

Every transfer prints a JSON report: bytes moved, wall time, throughput, transport
used, feedback rounds, and verification status.

Source builds also support ordinary [SSH pulls of files and directories](#pull-files-and-directories-over-ssh-source-builds)
with `atp pull user@host:/remote/path ./dest`. This command is not included in
the v0.3.8 prebuilt binaries.

---

## Benchmarks: atp vs rsync

These numbers come from a fail-closed benchmark harness with an integrity standard
designed so that a false win is structurally impossible. The full method, every
result, and, just as importantly, every *refuted* optimization hypothesis are
logged in the append-only
[evidence ledger](https://github.com/Dicklesworthstone/asupersync/blob/64ebd17d31d401b1041fb5f4c6f2605b36b36519/docs/atp_rq_beat_rsync_ledger.md)
(over 230 numbered experiments at the source revision pinned by v0.3.7).

### The method (summarized)

- **Opponent**: rsync with its optimal flags (`--whole-file --inplace --no-compress`)
  on its fastest transport: the plaintext rsync daemon for the no-crypto tier, ssh
  with `aes128-gcm` for the encrypted tier. Never a strawman.
- **Crypto-symmetric**: atp's plaintext tier races the rsync daemon; atp's TLS 1.3
  tier races rsync-over-ssh. Mixing tiers is treated as an invalid experiment.
- **SHA-256 verification of every admitted transfer** (per-file digests; sorted digest
  sets for trees). A timeout, error, or hash mismatch is recorded separately and is
  never scored as a win.
- **Rate-capped links only**: each cell runs in a hermetic network namespace with
  `netem` rate + delay + jitter + loss applied symmetrically on both ends.
- **Medians of ≥3–5 reps** with coefficient-of-variation reported; noisy cells are
  flagged, not hidden. Peak/average RSS is recorded on both ends.
- **Losses and failures are retained.** The selected scoreboards below cover 20 of
  the 28 plaintext workload/regime cells in the benchmark specification; `—` means
  unmeasured here, not a win. The run artifacts remain local/ignored in the upstream
  development tree, so the ledger is currently the durable public evidence.

Link regimes: **perfect** (1 Gbit, 2 ms), **good** (200 Mbit, 25 ms, 0.1% loss),
**bad** (50 Mbit, 80±20 ms, 2% loss), **broken** (10 Mbit, 200±50 ms, 10% loss +
5% reorder + 1% duplication).

### Scoreboard: plaintext tier (atp vs tuned rsync daemon)

Wall-clock ratio = atp median ÷ rsync median (lower is better; **< 1.0 = atp wins**).
Measured 2026-07-08/09 with atp 0.3.5 release builds (the most recent full
scoreboard sweep), all displayed cells SHA-verified:

| Workload | perfect | good | bad | broken |
|----------|---------|------|-----|--------|
| 500 KB file | **0.21** (4.8×) | **0.34** (2.9×) | **0.31** (3.2×) | **0.21** (4.8×) |
| 50 MB file | **0.45** (2.2×) | **0.72** (1.4×) | **0.71** (1.4×) | **0.83** (1.2×) |
| 500 MB file | **0.88** (4.52 s vs 5.13 s) | — | **0.98** (parity) | **0.93** (converges 3/3) |
| 5 GB file | **0.99** (46.0 s vs 46.6 s) | — | — | — |
| tree (2,000 files) | 1.09 (loss, noisy) | **0.95** | **0.79** | **0.68** (4/5) |
| tree (400 files, large) | **0.60** (1.7×) | **0.67** (1.5×) | **0.62** (1.6×) | **0.41** (2.5×) |

Per-regime geometric means over the available cells above: **perfect 0.61 · good
0.63 · bad 0.64 · broken 0.54**. These are useful within each regime, but they are
not directly comparable across regimes because the workload sets differ: good has
four measured workloads while perfect has six. Across the displayed valid cells,
atp is roughly 1.6× faster than tuned rsync; this is a selected-board summary, not a
claim that all 28 specification cells passed.

The broken-link 2,000-file tree cell completed 4 of 5 atp repetitions. The ratio
uses the successful runs; the excluded failure was a recorded route-setup error.

The headline cell: **500 MB over a 10%-loss, 200 ms, 10 Mbit link**. When first won
(ledger MATRIX-209), atp posted **564.8 s vs rsync's 574.5 s** with atp's *worst*
rep beating rsync's *best* rep; a 2026-07-09 re-measure on the then-current
build holds the win at 0.93.
Before the congestion-control campaign, atp timed out entirely on that cell
(900 s+); TCP-based tools survive it only because TCP grinds; fountain coding
wins it.

The one loss among the displayed plaintext cells is the tiny-tree-on-perfect-link
cell (2,000 small files on a 1 Gbit/2 ms LAN), where rsync is ~8.6% faster and the
result is within noise. That cell is a fixed handshake-round-trip floor, not a
throughput gap. Missing cells and failed runs are not implied to share this result.

### Scoreboard: encrypted tier (atp QUIC/TLS 1.3 vs rsync-over-ssh)

Selected measured cells are mixed:

| Cell | Result |
|------|--------|
| 500 KB, perfect / good | **atp wins 3.0× / 5.0×** (QUIC 1-RTT vs ssh session setup) |
| 50 MB, good | **atp wins** (marginal, 0.98) |
| tree (2,000 files), good | parity (1.00) |
| 50 MB, perfect | rsync wins (1.48, noisy) |
| 500 MB, perfect | rsync wins (1.47; atp ~74 MB/s vs ssh ~108 MB/s) |
| trees, perfect | rsync wins (~1.2–1.6×; an early 2.46× reading was a noisy-median artifact, per the ledger) |
| bad / broken, large | currently gated by known issues (tracked in the ledger) |

Over the available encrypted cells, the good-regime geomean is **0.70 (atp wins)**
and the perfect-regime geomean is **1.10 (rsync wins ~10%)**. As with the plaintext
table, missing workloads prevent treating these as a complete or directly comparable
matrix. The encrypted clean-large gap is a hand-rolled-QUIC-stack vs kernel-TCP
throughput frontier: architectural, known, and being worked. If your encrypted
workload is huge single files on pristine gigabit links, rsync-over-ssh is still the
faster tool today.

### Memory footprint

A measured 5 GB encrypted receive that once peaked at 882 MB now runs at **~12 MB
RSS**. Other scorecard cells vary by workload and transport; recent large/lossy
receives reached roughly **49 MB**, so 12 MB is not a global ceiling. On the lossy
fountain cells receiver RSS stays in rsync's neighborhood (0.4–1.6×). The honest
trade-off is on the *sender* during lossy-tier fountain coding: peak RSS can reach
~10× rsync's on 2–10% loss cells; that memory is the forward-repair machinery that
buys convergence where TCP tools stall.

### The negative-evidence ledger

Most performance READMEs list the optimizations that worked. The atp campaign also
kept every one that *didn't*, with the mechanism of failure, so nobody re-chases
them and the numbers above keep their provenance. A sample of refuted hypotheses from
the ledger:

- Receipt-clocked flow-control credit: refuted **four times** (the bare version
  collapsed outright, re-sending 2× the payload; the final attempt measured a
  wash); settled with a written mechanism.
- "Receiver ACKs too slowly (~30 ms)": refuted by direct measurement (ACKs flow
  every ~1.3 ms; the latency was repair-episode smearing).
- BDP-based in-flight caps: refuted twice (the transport's RTT estimator was being
  fed by a synthetic clock; the "evidence" was manufactured by a sample clamp).
- SIMD GF(256) kernels for decode: zero benefit (the wall was the serial symbol
  intake pump, not the field arithmetic).
- Bigger flow windows: refuted in both directions (2 MiB is a measured optimum:
  4 MiB improved delivery rate but exploded repair traffic 39 → 289 MB).
- Sender "spray faster": refuted three times (you cannot outrun the receiver's
  drain rate).

Each landed improvement (the delivery-rate sampler, PROBE_BW-style gain cycling,
the bounded receive window, zero-copy receive, packed trees, the source-stream
fast path) survived a deterministic lab gate *and* a same-day A/B against its parent
commit before it was believed.

---

## How It Works

### Two planes: reliable control, fungible data

```
  SENDER                                                RECEIVER
  ──────                                                ────────
  manifest (files, chunk plan,           control plane (reliable, ordered)
  Merkle root, coding params)   ───────────────────────►  validate manifest
                                 QUIC bidi stream / TCP    stage entries
                                                           │
  RaptorQ symbol spray                data plane (unordered, loss-tolerant)
  src symbols + repair symbols ───────────────────────►  decode per entry:
  (fresh repair each round)      QUIC DATAGRAMs / UDP     any K of N symbols
                                                           │
                          ◄───────  NeedMore(entries)  ───┘  (bounded rounds)
                          ────────  fresh repair batch ──►
                                                           │
                          ◄───────  Proof (verified)  ────┘
                                                       SHA-256 verify → commit
```

- **Control plane** (QUIC bidirectional stream, or TCP): handshake, manifest,
  `NeedMore` feedback, final verified-proof receipt. Reliable and ordered. QUIC
  authenticates this plane; raw RQ's TCP control plane currently does not.
- **Data plane** (QUIC DATAGRAMs, or raw UDP across N sockets): RaptorQ source and
  repair symbols. Unordered, unacknowledged per-packet, loss-absorbed by coding.
  Because RaptorQ is *rateless*, every repair round generates brand-new symbols;
  the sender never needs to know which packets were lost.

This split is the core design decision: TCP-style reliability never fights the
fountain code, and the fountain code never has to reimplement ordering for the
metadata that genuinely needs it.

### The adaptive path

The FEC spray is not always the right tool, so the path is chosen per transfer:

- **The default zero-loss hint** → a reliable, paced *source stream*: BBR-style delivery-rate
  sampling (per-packet delivered counters, wall-clock intervals), a PROBE_BW-style
  gain cycle (1.25 probe / 0.75 drain / 6× cruise per RTprop), and a bounded 2 MiB
  receive window advertised loss-proof on every ACK. Measured at ~946 Mbit/s on a
  1 Gbit path, which is effectively line rate.
- **A nonzero `--rq-round0-loss-pct`** → the RaptorQ spray with proactive repair
  overhead sized from that supplied loss hint, arrival-driven pacing, and bounded
  feedback rounds. v0.3.7 does not passively detect link loss before choosing the
  initial RQ path.
- **Small trees** → consecutive small files are packed into single wire entries
  (2,000-file tree → 1 entry) so tiny files don't each pay a coding + round-trip
  floor; the Merkle commitment is still over the logical files on both sides.
- In source builds, `--transport auto` starts with QUIC for direct and SSH targets.
  Explicit `--allow-plaintext-fallback` permits TCP, and adds RQ before TCP when
  the caller configured RQ. The sender records transport attempts in its report.
  The [release limitations](#limitations) describe the older v0.3.8 behavior.

### Verification cannot be turned off

Every entry is staged, hash-verified (SHA-256 per chunk and per file, Merkle root
per transfer), and only then committed to the destination. There is no flag to skip
verification. A transfer that cannot verify **fails closed**: partial or corrupt
data never lands in your destination path, and interrupted transfers never expose
partially-verified output.

### Delta re-sync

For re-syncing changed files, atp uses a two-level delta codec:

1. **Chunk level**: content-defined chunking (FastCDC) with a content-addressed
   store and IBLT set reconciliation; the endpoints discover *which chunks differ*
   with communication proportional to the delta, not the file size.
2. **Sub-chunk level**: within a changed chunk, a classic rolling-checksum diff
   (64-byte sub-blocks, weak rolling hash + truncated SHA-256 strong hash) emits
   copy/literal ops so a small edit inside a large chunk doesn't reship the chunk.

Reconstructed chunks are re-verified against the manifest hash, so even a
strong-checksum collision cannot commit wrong bytes. Delta is on by default for
re-syncs; `--no-delta` forces whole-object transfer. The receiver keeps its delta
state in a `.asupersync-atp-delta-v1` directory inside the destination; the
hidden directory is expected, and safe to delete if you never re-sync.

### Multi-donor bonding (pull one object from N machines at once)

Fountain coding makes multi-source transfer almost embarrassingly natural:
because any K(+ε) symbols reconstruct a block regardless of *which* symbols
they are, N machines holding a byte-identical copy can each spray a
**residue-disjoint slice of the same RaptorQ fountain** at one receiver — no
coordination about who sends which bytes, duplicates impossible by
construction, aggregate goodput scaling with donor count, and loss on one
donor repaired by symbols from another. If a donor dies mid-transfer, its
outstanding repair windows are reallocated to the survivors and the transfer
still commits.

The correctness invariant is enforced, not assumed: every donor proves it
holds the exact same bytes (a Merkle holding-proof against a transfer
descriptor derived from the *portable content shape*, so fleet replicas with
different mtimes or OSes still agree), enrollment assigns each donor its
index and slice server-side, and the commit is the same fail-closed
stage → SHA-256/Merkle-verify → commit as every other atp transfer.

```bash
# One command on the receiving machine (donors need atp on PATH over ssh):
atp bond-pull /data/big.tar ./inbox \
  --donors ubuntu@h1,ubuntu@h2,ubuntu@h3 \
  --advertise 10.0.0.5:8473    # the control address donors dial (explicit)
```

Available on `main` and in release binaries **after v0.3.7** (older binaries
have no `bond-` subcommands — both ends must be current).

---

## Security Model

Plain TCP is the unauthenticated default. Direct RQ and QUIC modes are explicit.
In the v0.3.8 prebuilt binary, `auto --no-delta` tries QUIC, then RQ, then plaintext TCP,
including after certificate or authentication failures. Use an explicit transport
whenever a minimum security tier matters on that release. In source builds, auto stops on certificate or authentication failure.

| Tier | Flags | What you get |
|------|-------|--------------|
| **Plain TCP** | `--transport tcp` (default) | No transport authentication or encryption. Use only on trusted links or inside an authenticated tunnel |
| **Lab / plaintext** | `--rq-allow-unauthenticated-lab` (both ends) | No crypto. For benchmarks, airgapped labs, and trusted links only. The flag name is deliberately embarrassing to type in production |
| **Symbol-authenticated** | `--rq-auth-key-hex <64-hex>` (both ends, or env `ATP_RQ_AUTH_KEY_HEX`) | Per-symbol HMAC on every UDP symbol. Forged symbol payloads are rejected before decode, but the TCP control stream/manifest is not authenticated and signed symbols are not session-bound or replay-protected. Generate keys with `atp rq-keygen` |
| **Encrypted** | `--transport quic` + receiver `--server-cert/--server-key`, sender `--ca/--server-name` | Full TLS 1.3 with real X.509 verification (chain, hostname, signature; fail-closed, with no `--insecure` escape hatch); every packet, symbols included, is authenticated and encrypted by the QUIC 1-RTT AEAD |

Details that matter (from the
[threat model](https://github.com/Dicklesworthstone/asupersync/blob/64ebd17d31d401b1041fb5f4c6f2605b36b36519/docs/quic_atp_threat_model.md)):

- The QUIC handshake uses a real rustls-backed TLS 1.3 driver with in-handshake
  certificate chain, hostname, signature, and time checks. Untrusted roots, wrong
  hostnames, and expired certs fail closed. There is **no insecure skip-verify mode**.
- Replay windows, anti-amplification limits (3× envelope), and bounded datagram
  queues are on by default.
- On direct QUIC transfers the per-symbol HMAC key is **ignored** (the CLI says so
  in `--help`): QUIC's 1-RTT AEAD already authenticates and encrypts every symbol
  datagram, so a second MAC would be redundant. The per-symbol HMAC tier exists for
  the raw-UDP data plane, which has no transport crypto of its own.
- RQ's HMAC authenticates only UDP symbol envelopes. It does not authenticate the
  sender, handshake, manifest, `NeedMore`, or completion frames on the TCP control
  connection, and its tags are not bound to a fresh session challenge. Do not treat
  this tier as active-MITM protection on an untrusted network; use QUIC/TLS or an
  authenticated tunnel until the control transcript is authenticated.
- The delta-planning sidecar on `listen-port + 1` is plaintext and unauthenticated.
  It exposes content hashes and rolling-checksum signatures to any reachable peer,
  and its JSON request/response bodies are not length-framed or size-capped. Disable
  it with `--no-delta`, or firewall it to trusted senders.
- Honest boundaries: the encrypted tier's data plane uses an asupersync-specific
  short header (it is not generic-QUIC wire-interoperable), and the plain TCP
  transport verifies content against the received manifest but has no per-symbol auth.
  The full threat model documents exactly what is and is not claimed.

---

## Installation

### Quick install (recommended)

Installing atp takes one command and needs nothing else installed first.

```bash
# Linux / macOS
curl -fsSL https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.sh | bash
```

```powershell
# Windows (PowerShell 5.1+)
irm https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.ps1 | iex

# Add the install directory to your User PATH and run the post-install self-test
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.ps1))) -EasyMode -Verify
```

The installer detects your platform, downloads the right prebuilt binary from the
latest GitHub release, checks its SHA-256 against the published `SHA256SUMS`, and
installs to `~/.local/bin` on Linux/macOS or `%USERPROFILE%\.local\bin` on
Windows. The PowerShell installer supports native Windows x64 on PowerShell 5.1+.

The Unix installer also checks the archive’s Minisign signature when the
verifier and signature are available. For an offline install, place the
`.minisig` beside the tarball. The Windows installer checks the published
SHA-256. Both installers accept a local archive and its checksum.

```bash
# Auto-add ~/.local/bin to your PATH
curl -fsSL https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.sh | bash -s -- --easy-mode

# Specific version, with a post-install self-test
curl -fsSL https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.sh | bash -s -- --version v0.3.8 --verify

# System-wide
curl -fsSL https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.sh | sudo bash -s -- --system

# Build from the pinned source instead of downloading a binary
curl -fsSL https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.sh | bash -s -- --from-source

# Air-gapped: install a pre-downloaded release tarball.
# On a connected machine, download install.sh, the tarball, and SHA256SUMS,
# then transfer all three together.
ARCHIVE=./atp-x86_64-unknown-linux-musl.tar.gz
bash install.sh --offline "$ARCHIVE"

# Also install the atp agent skill for Claude Code / Codex without being asked
# (interactive installs offer it; --no-skill suppresses the prompt;
#  --uninstall-skill removes installer-managed copies later)
curl -fsSL https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.sh | bash -s -- --skill
```

Offline archives are always verified and installed, even when the installed
version matches, so an explicitly selected same-version build is not silently
ignored. A missing archive, invalid checksum, or failed candidate check leaves
the existing executable intact. `--force` / `-Force` bypasses the same-version
shortcut for online release installs.

### Install across SSH hosts

From this checkout, use the fleet installer to update selected Linux, macOS,
and native Windows x64 hosts. SSH must already work without an interactive
password prompt. Windows remotes use Windows PowerShell 5.1+; the local machine
needs Bash and Python 3.6+ on Linux/macOS, plus `iconv` and `base64` for Windows
targets. Listing configured hosts with `--list` does not require Python.

```bash
# List concrete aliases from ~/.ssh/config, then choose the hosts to update
skills/atp/scripts/fleet-install.sh --list
skills/atp/scripts/fleet-install.sh --version v0.3.8 linux-box mac-box windows-box

# Install the latest release on selected hosts
skills/atp/scripts/fleet-install.sh linux-box windows-box

# Install on up to four hosts at once, with a ten-minute limit per host
skills/atp/scripts/fleet-install.sh --jobs 4 --timeout 600 --version v0.3.8 linux-box mac-box windows-box
```

For an unversioned rollout, the controller resolves the latest release once before
contacting any host. Each host downloads its complete platform installer, verifies the installation,
and checks the installed executable's version before reporting `OK`. Output is
one tab-separated `HOST`, `STATUS`, and detail row per host. A failed or
unreachable host makes the overall command exit nonzero after processing the
remaining hosts. Unsupported operating systems are reported as `SKIPPED`.

`--jobs` accepts 1–64 concurrent hosts and defaults to 1. `--timeout` accepts
1–86400 seconds and defaults to 300 seconds for release/offline installs or
3600 seconds for source builds. Each deadline starts when that host is
scheduled, so queued hosts receive their full allowance. Results stay in the
requested host order even when installations finish out of order. Duplicate
host arguments are rejected before connecting.

A timeout reports `FAILED` and stops the host's local worker, SSH session, and
carrier processes after a short cleanup grace period; other selected hosts
continue. Interrupting the controller stops its active local workers and
leaves queued hosts unstarted. Closing SSH does not guarantee that a remote
installer or compiler has exited. Inspect a timed-out host before retrying a
source build.

To test the data route immediately after installation, add `--verify-transfer`
and provide one explicit address for each selected SSH host. Each address
must be a unicast IP the receiver can bind and the controller can reach.
The controller checks the mappings before changing any host.

```bash
skills/atp/scripts/fleet-install.sh --from-source --jobs 2 \
  --verify-transfer quic --local-atp "$HOME/.local/bin/atp" \
  --peer-address linux-box=192.0.2.10 --peer-address mac-box=192.0.2.11 \
  linux-box mac-box
```

Use matching ATP builds and known SSH host keys. The controller needs Python 3
and a local ATP sender (`atp` on PATH by default), plus OpenSSL for QUIC.
The remote interpreter defaults to `python3` on Unix and `python` on Windows.
Use `--remote-python` to override it. The check runs the installed executable
in the remote user's `~/.local/bin` and verifies the received 3 MiB sample
and both endpoint reports. Successful rows include a SHA-256 and elapsed
milliseconds per transport. A failed transfer marks that host `FAILED` and
leaves the installed binary in place. The host deadline includes verification.

Choose `quic` for encryption. On trusted networks, `tcp`, `rq` and `all` are
also available and send unencrypted data. With matching source builds, use
`--verify-transfer quic --quic-resync` to check an encrypted one-byte edit
and a repeat transfer. Use `--verify-transfer rq --rq-resync` for authenticated
RQ or `--verify-transfer all --rq-resync --quic-resync` to check both and run
a TCP copy. The host result includes changed and unchanged payload counts
for each requested resync. A full-copy fallback fails that host.

For features available in the current source pin, deploy matching source builds
to all selected peers:

```bash
# Build the checkout's UPSTREAM_REV on every host
skills/atp/scripts/fleet-install.sh --from-source linux-box mac-box windows-box

# Run those native builds concurrently, allowing ninety minutes per host
skills/atp/scripts/fleet-install.sh --jobs 3 --timeout 5400 --from-source linux-box mac-box windows-box

# Build the same revision with negotiated Zstandard compression on every peer
skills/atp/scripts/fleet-install.sh --with-zstd linux-box windows-box

# Build reviewed local directory commands on selected Linux/glibc hosts
skills/atp/scripts/fleet-install.sh --with-local-sync linux-box backup-box

# Reproduce an explicitly selected upstream revision
skills/atp/scripts/fleet-install.sh --source-rev "$(cat UPSTREAM_REV)" linux-box windows-box
```

The controller resolves the source revision once and stages the installers
before contacting any host. Every host receives those same installer bytes and
the exact revision over SSH, so a change to `main` or the controller checkout
during a rollout cannot change later hosts' inputs. Unversioned source rollouts
use this checkout's pin, or ATP's `main` pin when run from an installed skill.
Add `--version vX.Y.Z` to select that release's source pin and validate the
resulting executable version. An explicit `--source-rev` overrides pin lookup
while retaining any requested version check.

Combine `--with-zstd` and `--with-local-sync` to enable both features on
Linux/glibc. A mixed rollout reports unsupported hosts individually and
continues installing on eligible hosts.

Each successful source row reports the installed version, source revision, and
requested feature set. Source requests rebuild even if the existing version
matches. They require outbound access to the source and Rust dependencies, plus
the platform's native build tools; expect a full asupersync compilation on each
host. `--offline` remains a prebuilt-archive option and cannot be combined with
source builds. Updating source installations does not publish a new release.

For targets without outbound internet, put the release's `SHA256SUMS` and
the archives for the target OSes and architectures in a directory on the
controller. Run the rollout from this checkout:

```bash
skills/atp/scripts/fleet-install.sh --offline ./atp-v0.3.8 --version v0.3.8 linux-box windows-box
```

The controller sends each host its archive, checksum manifest, and installer
over SSH. Linux prefers the static musl archive and can use the corresponding
GNU archive if the bundle omits musl. Include any Unix `.minisig` next to its
archive. Windows targets use the x64 MSVC ZIP and need Python 3 on the
controller to package the transfer. When running from an installed skill
outside a checkout, include the trusted `install.sh` or `install.ps1` for the
target alongside the archives. Each installer verifies the archive and the
candidate executable before replacing ATP.

### Verify an installation with a real transfer

From a checkout of this repository, run the following command against the
installed binary. It sends a 3 MiB file over loopback on each transport,
checks the sender and receiver reports, and compares the received file with
the original. The report checks use Python 3. The QUIC check uses OpenSSL
to create a temporary CA and checks the receiver’s localhost certificate.

```bash
skills/atp/scripts/smoke.sh --transport all "$HOME/.local/bin/atp"
```

To check receipts collected on two machines, copy both JSON reports to one host
and run the checker with the transport you intended to use:

```bash
skills/atp/scripts/check-report.sh --pair quic sender.json receiver.json
```

It checks the endpoint roles, selected transport, matching transfer IDs, and
commit and integrity flags. Explicit failure reasons, ambiguous JSON, and
malformed counters cannot produce a passing verdict. When both reports include
byte or file totals, those totals must agree; older reports that omit them
remain supported. Native SDK send reports are also checked against their nested
receive receipt. The loopback smoke test additionally compares the delivered
file with its source.

In builds from `UPSTREAM_REV`, `recv` and `serve` retain the local receive report
when files were fully committed but final receipt delivery or staging cleanup
failed. Such a report keeps `committed: true` and `committed_paths`, and also
includes `error` plus the specific `receipt_error`, `cleanup_error`, or
`post_receive_error`. The files remain available for reconciliation; the error
does not imply rollback. A one-shot receiver exits unsuccessfully, while a
persistent server records the failure and continues accepting transfers. The
default checker returns failure for these records.

After an interrupted transfer, run
`skills/atp/scripts/check-report.sh --local-commit receiver.json` to check what
the receiver recorded as published. This also accepts the `atp_pull` report
from an SSH pull. It checks the receiver’s transfer ID, counters, committed
paths and any reported integrity flags. When a recognized failure occurred
after publication, it lists the affected stage. Exit 0 in this mode confirms
the receiver’s recorded local publication. Use the ordinary paired check to
confirm end-to-end completion. The underlying report contains the paths to
inspect before deciding whether to resend.

For a persistent `serve` or `recv` process, use `--stream` to check each compact
JSON report as it arrives, or to verify a saved newline-delimited report log:

```bash
skills/atp/scripts/check-report.sh --stream receipts.ndjson

set -o pipefail
atp serve ./inbox --transport quic --server-cert cert.pem --server-key key.pem \
  2> serve.log | tee receipts.ndjson | skills/atp/scripts/check-report.sh --stream
```

Stream verdicts are flushed immediately. The checker continues reading after
failed or malformed records and returns a nonzero final status even if later
reports pass. Explicit failures return 1; otherwise unknown or malformed
evidence returns 2. The default per-record limit is 1 MiB. A large directory
transfer can exceed it because the receipt lists the committed paths. Use
`check-report.sh --stream --max-record-mib 32 receipts.ndjson` for these logs.
The option accepts 1 through 64 MiB. The checker drains an oversized record
before reading the next one. Single-report mode also accepts pretty-printed JSON.

An `atp_serve_stopped` record is a shutdown status, not a committed transfer.
A positive `aborted_receives` count fails verification; an empty stream or a
shutdown record without any transfer reports cannot pass. A passing stream
verdict means every observed transfer report committed. Ordinary server
transfer errors can appear only on stderr, so retain and inspect `serve.log`
and the command's exit status as well.

For a single transport, use `--transport tcp`, `--transport rq`, or
`--transport quic`. Running the script without flags tests symbol-authenticated RQ.
A failed tier gives the full run a nonzero exit status.

For matching current source builds, add `--rq-authenticated-control` to verify
the strict RQ control path. Both endpoints receive the option, and a binary
without support fails the test. With `--transport all`, it applies to the RQ
tier only. The strict RQ check requires positive sent and accepted UDP symbol
counts as well as matching receipts and payload bytes:

```bash
skills/atp/scripts/smoke.sh --transport rq --rq-authenticated-control "$HOME/.local/bin/atp"
```

To check whether a one-byte edit actually saves bandwidth, run the RQ resync
test with matching pinned source builds. It uses a private destination and
checks three pairs of receipts against the resulting bytes. The first transfer
must send the full 3 MiB over UDP. The edit must send a smaller, nonzero
payload over authenticated control, and the unchanged retry must send zero
file bytes. A full-copy fallback fails this check. All three phases share the
`ATP_SMOKE_TIMEOUT` deadline. The strict RQ modes pass a temporary key to ATP
over stdin.

```bash
skills/atp/scripts/smoke.sh --rq-resync "$HOME/.local/bin/atp"
skills/atp/scripts/smoke.sh --rq-resync --peer user@receiver --address 192.0.2.10
```

For encrypted incremental transfers, run the same three phases over QUIC.
The helper creates a temporary TLS certificate and passes a separate
proof key to both ATP processes over stdin. It turns off compression to
exercise fixed-chunk reuse. The baseline can use a reliable QUIC stream.
The edit must transfer fewer bytes than a full copy and the unchanged
retry must transfer zero file bytes. Each endpoint must report the same
result and the destination must match the expected file in every phase.

```bash
skills/atp/scripts/smoke.sh --transport quic --quic-resync
skills/atp/scripts/smoke.sh --transport quic --quic-resync \
  --peer user@receiver --address 192.0.2.10 --remote-atp @installed
```

On a trusted network, `--transport all --rq-resync --quic-resync` runs both
resync checks and one TCP transfer. Each transport gets its own deadline.

Use a trusted network for RQ because authentication leaves the payload
unencrypted. Peer checks require a known SSH host key and disable agent
forwarding. To require the binary under the remote account's `~/.local/bin`,
add `--remote-atp @installed`.

### Verify a transfer to another machine

From this checkout on a Linux or macOS sender, choose an SSH host and the IP
address that the receiver can bind and the sender can reach directly. For
example, on a trusted test network:

```bash
skills/atp/scripts/smoke.sh --peer user@receiver --address 192.0.2.10 --transport all
```

SSH starts a one-shot receiver in a temporary directory and returns its
receipt. ATP carries the 3 MiB payload directly between the hosts. Each tier
gets fresh random bytes. A pass requires matching receipts and an independent
SHA-256 check of the file on the receiver. RQ requests a 1% loss budget to
exercise UDP and requires positive sent and accepted symbol counts. The output
includes the payload digest and elapsed time from sender start through
verification.

Both hosts need Python 3.6+ and ATP. The sender needs noninteractive SSH and
OpenSSL for QUIC. Use `--remote-atp PATH` to select the peer executable or
`--remote-python python` if the remote Python 3 command is named `python`.
By default the helper tries the per-user ATP install and then the peer's PATH.
Pass `--port 8472` for a fixed listener port. RQ also needs direct access to
the UDP ports negotiated by the receiver.

Use `--transport quic` for an encrypted-only test. It provisions a temporary
test certificate over SSH. The `all` run includes a plaintext TCP transfer and
an authenticated RQ transfer. `ATP_SMOKE_TIMEOUT` bounds each tier (default
60 seconds), including ATP version/key/option probes and TLS certificate
setup. A timeout or interruption terminates and reaps the active local helper
along with the transfer processes.

The strict RQ check also works across SSH with matching source builds:

```bash
skills/atp/scripts/smoke.sh --peer user@receiver --address 192.0.2.10 \
  --transport rq --rq-authenticated-control
```

It uses the fresh shared key through the environment and SSH stdin, preserves
authenticated negotiation, and fails if either binary rejects the option.
The fresh receiver directory ensures this is a full transfer rather than an
already-in-sync completion. RQ authentication does not encrypt the payload.

### Prebuilt binaries

Beginning with v0.3.8, releases ship all seven archives below plus `SHA256SUMS`.
The v0.3.7 release ships five (no aarch64 musl or Windows archive yet; the
installer automatically falls back to the aarch64 glibc build). Older releases
may have a smaller platform set:

| Platform | Artifact |
|----------|----------|
| Linux x86_64 (static, any glibc) | `atp-x86_64-unknown-linux-musl.tar.gz` |
| Linux x86_64 (glibc 2.39+) | `atp-x86_64-unknown-linux-gnu.tar.gz` |
| Linux aarch64 (static, any glibc) | `atp-aarch64-unknown-linux-musl.tar.gz` |
| Linux aarch64 (glibc 2.39+) | `atp-aarch64-unknown-linux-gnu.tar.gz` |
| macOS Apple Silicon | `atp-aarch64-apple-darwin.tar.gz` |
| macOS Intel | `atp-x86_64-apple-darwin.tar.gz` |
| Windows x64 (native MSVC) | `atp-x86_64-pc-windows-msvc.zip` |

### From source

The canonical source lives in the
[asupersync](https://github.com/Dicklesworthstone/asupersync) repository (`atp` is
its standalone transfer CLI). The tree pins its own nightly toolchain via
`rust-toolchain.toml`, so with `rustup` installed:

```bash
# Direct cargo install from the canonical repo
cargo install --git https://github.com/Dicklesworthstone/asupersync asupersync \
  --bin atp --features atp-cli

# Or build the same pinned source snapshot used by this repository
git clone https://github.com/Dicklesworthstone/atp
cd atp || exit 1
scripts/build-atp.sh --pinned          # → dist/atp
```

On native Windows x64, install Git, rustup with the MSVC toolchain, and the
Visual Studio C++ build tools with a Windows SDK. From a checkout of this
repository, run:

```powershell
.\install.ps1 -FromSource -Verify
# To build with the Zstandard codec on the current source pin:
.\install.ps1 -WithZstd -Verify
```

An unversioned source install uses the checkout's `UPSTREAM_REV`. When run
from a downloaded script block, it reads the pin from ATP's `main`.
`-FromSource -Version v0.3.8` selects the source recorded for that release.
Source installs rebuild on every invocation and verify the staged executable
before replacing an existing installation.

To select an exact upstream commit independently of the release lookup, use
`--source-rev SHA` on Unix or `-SourceRevision SHA` on Windows. Both imply a
source build and require a lowercase, 40-character commit ID. They combine
with the Zstandard option; an optional version still checks the executable's
reported version before replacement:

```bash
bash install.sh --source-rev "$(cat UPSTREAM_REV)" --with-zstd --verify
```

```powershell
.\install.ps1 -SourceRevision (Get-Content .\UPSTREAM_REV -Raw).Trim() -WithZstd -Verify
```

Source builds use a separate Cargo home by default, keeping the user's usual
Cargo configuration out of the dependency graph. The cache persists between
builds; set `ATP_BUILD_CARGO_HOME` to choose its location. A relative cache path
is resolved from the directory where you invoked the installer or build helper.
The cache must not contain `config` or `config.toml`. Source builds also reject
Cargo configuration inherited from directories above the temporary checkout;
choose a different temporary directory if that check fails. These checks leave
existing configuration and installed executables intact.

Pinned builds ignore an inherited `RUSTUP_TOOLCHAIN` override so the source's
`rust-toolchain.toml` selects the compiler. The PowerShell installer restores
the caller's toolchain and Cargo-home environment after success or failure.
The build helper's local `./upstream` development mode retains its existing
toolchain and configuration choices. The installers check the fetched Git
commit before compilation, and an explicit source install rebuilds even when
the installed executable has the same version string.

The default build includes TLS for QUIC. To enable negotiated Zstandard
compression on the current source pin, build both endpoints with the codec:

```bash
scripts/build-atp.sh --pinned --with-zstd
# Or install the same feature set from a checkout of main
bash install.sh --with-zstd
```

With matching feature-enabled peers, start a normal TCP receiver and add
`--compress zstd` to `atp send`. TCP delta resync stays enabled: requested
changed chunks are compressed and decoded through the same bounded worker
queue as full transfers. For QUIC source-stream compression, use
`--compress zstd --no-delta` with the usual certificate and trust settings.
Use `--compress auto` to let either sender choose when to compress. The v0.3.8
source pin predates the codec. Building from source compiles the full
asupersync runtime.

### Local directory sync, mirror, recovery and watch (Linux/glibc source builds)

To reconcile two directories on the same machine, build the standalone binary
with the local directory commands. The option also works with `--with-zstd`.

```bash
scripts/build-atp.sh --pinned --with-local-sync    # produces dist/atp
# Or install into ~/.local/bin from this checkout:
bash install.sh --with-local-sync --verify
```

**One-way mirror.** The source is authoritative. Preview first, inspect every
decision and its `review_id`, then use that ID to apply the reviewed plan.
For example, to copy missing files into an existing destination:

```bash
atp local-mirror /work/source /work/destination
(set -C
 atp local-mirror /work/source /work/destination \
   --apply REVIEW_ID --staging-dir /work/staging > /work/mirror-receipt.json)
```

Use existing, absolute, symlink-free paths. Keep the staging directory private,
outside both roots, and on their filesystem for this example. ATP refuses a
stale review ID. Replacing a file requires both `--allow-overwrite` and
`--allow-permission-change`. Moving destination-only entries into quarantine
requires `--allow-delete`.

**Two-way sync.** `local-sync` tracks the common history in a private state
directory outside both roots. Initialize history once, then preview against
that history before applying changes. Review conflicting files before choosing
a side with `--prefer-local PATH` or `--prefer-remote PATH`.

```bash
atp local-sync /work/left /work/right --state-dir /work/state --initialize
atp local-sync /work/left /work/right --state-dir /work/state
(set -C
 atp local-sync /work/left /work/right --state-dir /work/state \
   --apply --approve-review REVIEW_ID --staging-dir /work/staging > /work/sync-receipt.json)
```

**Recovery.** Give each application receipt a fresh path and keep it with its
staging directory. The examples use `set -C` to protect previous receipts. To preview
restoring the originals retained by the mirror above, run
`atp local-recover /work/mirror-receipt.json /work/source /work/destination`.
Review the retained and current file identities, then pass `--apply` with the
**recovery** review ID. Recovery operates on quarantined originals. Newly
copied files and saved sync history stay in place. Give the mirror, sync and recovery commands
exclusive access to both trees while they run. Run each command with
`--help` for metadata limitations, filesystem placement and operation limits.

**Watch for changes.** With an initialized history, `local-watch` reports
settled changes to either directory, one JSON event per line. The initial pair
counts as the first review. A second review waits for another settled change.

```bash
atp local-watch /work/left /work/right --state-dir /work/state --max-reviews 2
```

To apply future changes, grant a finite number of attempts and retain the
event stream at a fresh path. This example grants three attempts, including
the initial pair. It allows new files. Overwrite and deletion require separate
flags. A conflict stops application so the operator can review it.

```bash
(set -C
 atp local-watch /work/left /work/right --state-dir /work/state \
   --apply-changes --max-applications 3 --staging-dir /work/staging \
   > /work/watch-events.ndjson)
```

SIGINT or SIGTERM stops observation and lets an application already in progress
finish and report its outcome. The watch observes settled states by polling.
Writers must pause during each application.

### Pinned source and prebuilt release versions

The current `UPSTREAM_REV` selects the **0.7.0 source line**, including newer
receiver hardening, RQ repair retries that skip redundant staging-file reads,
and native QUIC failure receipts for staging, source-stream, and fountain-data
intake errors, with repair sprays stopping promptly on receiver refusal.
QUIC send startup also avoids allocating a per-symbol fan-out schedule solely
for diagnostics, while retaining the existing validation and trace counts.
Post-handshake native QUIC packets from foreign UDP addresses are dropped before
AEAD integrity accounting: live connection migration is **not yet supported**, so
an established transfer stays bound to its handshake peer address.
The same upstream snapshot includes supervised `atpd` transfer listeners and
compact shared journals with crash recovery. On native Unix, the standalone
binary exposes the maintained authenticated live-transfer implementation as
`atp live`; the upstream `atpd-live` executable remains another entry point to
that same implementation. The legacy `atpd` daemon remains separate.

The published ATP prebuilt release is still **v0.3.8**. Updating the source pin
does not publish new binaries; the newly pinned snapshot still needs its RCH
compilation and transfer checks before a standalone ATP release.

The command reference and limitations below describe the v0.3.8 prebuilt
release. Source builds have several deliberate behavior changes:

| Operation | Current pinned source |
|-----------|-----------------------|
| Plain TCP outside loopback | Requires `--allow-plaintext` on the sender and receiver, including a receiver bound to `0.0.0.0` |
| `--transport auto` | Keeps encrypted QUIC unless `--allow-plaintext-fallback` explicitly permits a downgrade; `--no-delta` alone does not permit it |
| RQ authentication key input | Supports `--rq-auth-key-stdin`, keeping the key out of command arguments |
| RQ delta negotiation | Uses authenticated framed control; the legacy plaintext delta sidecar opt-in is rejected |
| Strict RQ control | `--rq-authenticated-control` on `send`, `recv`, and `serve` requires authenticated control and fresh-session symbol keys for files and directories. Matching peers negotiate authenticated full transfers for trees and files outside the chunk limits. SSH startup forwards the requirement |
| RQ logical-file commitments | Peers automatically negotiate unambiguous Merkle v2 commitments on prehashed transfers, checking logical paths, sizes, and content before publication or an already-in-sync reply |
| Sender bandwidth cap | `atp send --bwlimit BYTES_PER_SEC` applies to TCP, RQ, and QUIC |
| Bonded pulls with unavailable donors | Pass `--min-donors N` to `bond-pull` or `bond-recv` to permit a verified subset to finish. The receiver requires that many successful enrollments. The default requires all requested donors to enroll. After enrollment, surviving donors can repair missing data if another donor stays connected but stops contributing. Repairs skip completed blocks and allocate fresh symbols against the outstanding deficit. |
| Bonded donor bandwidth cap | `bond-donate --bwlimit` limits one donor; `bond-pull --bwlimit` forwards the same per-donor limit to every donor, over UDP or the control stream |
| RQ completion receipts | Full-object senders and bonded donors require a committed receipt with successful SHA/Merkle checks, no failure reason, and exact logical byte/file totals. Once an ordinary RQ sender verifies the receipt, a dropped or stalled final Close preserves the successful result for full, changed-chunk, and already-in-sync transfers. |
| RQ receive staging buffers | Ordinary and bonded receivers allocate source-coalescing buffers only when needed and release them after completion; the existing 128-entry cache policy bounds their requested capacity to 32 MiB per transfer, with no such buffers for larger manifests |
| Compressed TCP delta resync | Up to four scoped blocking jobs decode requested chunks in wire order, validating requested offsets and bounding each decode by its requested chunk size; content hashes and complete reconstruction still gate publication |
| Large TCP directories and delta plans | Matching peers negotiate manifests, chunk requests, and completion receipts up to 16 MiB each, split into bounded frames; optional delta detail falls back to verified full transfer when a peer or size limit prevents its use |
| Selective source transfers | `send` and `pull` accept ordered `--include`, `--exclude`, `--filter` and local `--filter-from FILE` rules, including during dry-run |
| SSH file and directory pulls | `atp pull user@host:/path ./dest` runs the remote sender through an SSH reverse tunnel, with exclusions, delta reuse, bandwidth limits, and a retained local completion receipt |
| Durable pipeline inputs | On Unix, `atp checkpoint prepare --stdin --name FILE` retains a finite producer's bytes in a private spool. The producer can exit before the receiver is available. |
| Authenticated live workflows | `atp live` on native Unix exposes mandatory-mTLS live streams, private committed inboxes, retained resumable sessions, durable journals, and explicit recovery through the same implementation as `atpd-live` |
| Interrupted receiver journal writes | `atp live resume-receiver --recover-torn-tail` verifies the surviving history and retained data after an interrupted final append, then writes a separate `.recovered` journal. Supply the original data and, for compact journals, the original intent file. Subsequent restarts use the recovered path. |
| Authenticated outbound downloads | `atp live serve-source` and `atp live pull` move a locally selected source over mandatory mTLS, with an outbound receiving connection, verified no-clobber publication, and retained commit/Proof outcomes |
| Authenticated session status | Opt-in `atp live status` queries only the verified client's current resumable session, without opening sinks, restoring journals, consuming attempts, or refreshing retention |
| SSH auto negotiation | An SSH push with `--transport auto` starts a QUIC receiver. A permitted retry starts a fresh receiver after the prior attempt reports a confirmed pre-transfer failure. A late SSH error preserves the verified sender receipt and returns a failure exit status. |
| Durable QUIC retries | With `--quic-resume`, a retry can revalidate the retained ranges and the published file, then return a completion receipt without replacing matching output. The receiver also retains verified ranges it reconstructed from the destination or repeated chunks. A later retry can restore a missing output from that complete cache. For a regular file up to 1 GiB and 4,096 chunks, matching peers can also combine `--quic-cdc-delta` and `--quic-resume` to retain verified content-defined chunks across interruptions. For directories, combine `--quic-tree-delta` and `--quic-resume` on both peers to keep complete verified files across retries, including files stored in packs. This profile supports trees up to 1 GiB and 4,096 ranges. A partially received file is sent again. SSH retries require the same pre-provisioned RQ authentication key on every invocation. |
| SSH pushes to a free port | `atp send ./tree host:/inbox --transport rq --remote-listen 0.0.0.0:0` uses the port the receiver actually bound. TCP and QUIC support the same option. The chosen port must be reachable on the data host. All usual authentication and transport options still apply. |
| First-copy QUIC file reuse | For a regular file, `--quic-delta-chunks` and `--quic-cdc-delta` can send one verified instance of repeated blocks when the destination is new or unrelated. Enable the same negotiated profile on both peers. |
| First-copy QUIC tree reuse | When both peers negotiate `--quic-tree-delta`, the receiver can request one copy of repeated whole files and verify the reconstructed copies, even on an empty or unrelated destination tree. A later resync also finds files rotated among different-sized manifest paths, including packed members. |
| First-copy RQ reuse | For an authenticated regular-file delta, repeated chunks can be sent once even when the destination is absent or has no content in common. Choose `--rq-delta-chunks` for fixed-size blocks or `--rq-cdc-delta` for content-defined blocks on both peers. An SSH push forwards the mode to its receiver. |
| First-copy TCP reuse | When a new tree contains identical chunks, a delta-capable receiver can request each distinct chunk once and reconstruct every file. It chooses full streaming when the request would cost more than it saves. |
| Sparse TCP receive and pull | Add `--sparse-files` to `atp recv`, `atp serve`, or `atp pull` on a Unix receiver to store long runs of zeros as holes during full transfers and delta reconstruction. For an SSH push the sender can forward this option to the receiver. |
| TCP receive outcomes | Additive outcome APIs retain verified local publication independently of final receipt-delivery errors; SSH pull uses them for full, delta, and already-in-sync transfers |
| TCP and native QUIC already-in-sync receipts | Before confirming reuse, the receiver syncs and hashes each existing file through the same open handle, checks its length, digest and metadata, and syncs the parent directories. Give ATP exclusive access to the destination tree during the transfer. |
| Authenticated RQ changed chunks | For a single-file update with a usable baseline, the receiver requests each distinct missing chunk once. It verifies the received bytes before writing every matching offset. The signed payload total counts the bytes transferred. This applies to both fixed-size and content-defined chunks. |
| Authenticated RQ already-in-sync receipts | For single-file reuse, the receiver verifies the existing data and metadata and syncs the file and its parent directories before sending a signed zero-byte completion receipt. Strict authenticated peers using Merkle v2 can also confirm a matching directory tree, including packed and fragmented regular files. They recheck source contents and sync and rehash destination files before reporting zero payload. A changed tree or unsupported link topology takes the full-transfer path. |
| TCP delta resync | With a usable receiver baseline, a changed-chunk transfer requests each distinct missing chunk once and reuses it at every matching position. A change limited to supported file metadata can be published from verified local bytes with zero file payload on the wire. |
| Native QUIC changed chunks | When updating from a usable baseline, the receiver requests each distinct missing chunk once, including equal content in different files or packed directory members. It rehashes staged bytes while filling additional positions. Durable resume continues to track individual positions. |
| Native QUIC changed-chunk completion | If packets carrying the final Proof are lost after the receiver publishes a delta update, the receiver retransmits outstanding Proof stream data within its recovery deadline. A sender that receives the Proof can confirm the transfer without repeating the update. |
| Native QUIC sender completion | After the sender validates the receiver’s positive Proof, a failure while sending or flushing the final Close is reported through `atp_quic.send.terminal_close_failed`. The sender retains the verified transfer result for full, changed-chunk and already-in-sync transfers. |
| Native QUIC receive outcomes | Opt-in transport and SDK APIs retain the verified local report separately from final Proof exchange and staging-cleanup errors, including changed-chunk and already-in-sync transfers |
| Native SDK receive observations | `NativeReceiver::spawn_observed` returns a scope-owned task and a cloneable observer. After joining the task, `observer.outcome()` retains the actual receive result, including committed paths and Proof or cleanup errors, even if late cancellation won the join. |
| Native SDK send operations | `open_send_path` and `open_send_path_filtered` retain the actual transfer result alongside canonical task retirement, with a bounded progress snapshot and explicit cancellation/drain |
| Native SDK upload results | `NativeUploadWriter::retained_report()` preserves a completed upload report and cleanup diagnostics even when late cancellation leaves the canonical task join cancelled |

Use matching source versions on both peers and inspect `atp send --help` and
`atp recv --help` from the built binary when choosing flags. The loopback
verification command above checks all three transport tiers after a build.

### Distribute a pinned artifact across an SSH fleet

Start with one host that has the release file. From a Linux or macOS controller running Node.js 20 or later, supply the SHA-256 from your release record and the hosts that need a copy:

```bash
node skills/atp/scripts/fleet-seed.mjs \
  --seed build@seed --file /srv/releases/release.tar --sha256 "$RELEASE_SHA256" \
  --jobs 4 deploy@edge1 deploy@edge2 deploy@edge3 deploy@edge4
```

Each recipient pulls the regular file into the same absolute path using `atp bond-pull --expect-file-sha256`. ATP checks the donor's advertised filename and digest before starting and verifies the staged bytes before publishing. Once the controller receives a successful exit and a matching commit receipt over the requested SSH route, that recipient can serve the next host. By default each donor supplies one recipient at a time, up to `--jobs` transfers across the fleet. If more hosts already have the same artifact, repeat `--seed HOST` to put them to work immediately. `--donors-per-transfer 2` lets a recipient combine two free donors. The scheduler reserves upload slots for other waiting recipients first. By default, promotion requires every requested donor to enroll and use the SSH control stream. The payload travels between the two hosts. The controller records one JSON result per recipient and a final count, and exits unsuccessfully if a recipient failed or was left unstarted.

If a single seed has upload capacity to spare, use `--uploads-per-donor 2` to start two independent pulls from that seed at once. Each recipient verifies its own transfer and becomes eligible to donate only after success. The default is one slot per donor. Up to 128 slots are supported, subject to the overall `--jobs` limit. Each pull must still enroll distinct machines. With `--uploads-per-donor 2 --bwlimit 10485760`, each upload gets a fixed 5 MiB/s share so the donor stays within 10 MiB/s of encoded symbol traffic. Unused slots leave their share idle. Multiple simultaneous uploads require extra CPU, disk reads and SSH connections on that donor.

For donor redundancy, combine `--donors-per-transfer 3 --min-donors 2`. The controller reserves at least two free donors before starting a recipient, and accepts a verified completion from two or more enrolled donors when an extra donor is unavailable. Skipped donors must have explicit native failure records; their names and reasons remain in the recipient receipt. The requested minimum is never lowered. If too few eligible donors remain, queued recipients stay `unstarted` with an explanatory `unstarted_reason`. The minimum must not exceed `--donors-per-transfer`; make enough seed copies available, or use `--resume` to discover existing copies. `--bwlimit 10485760` caps each donor's encoded symbol traffic at 10 MiB/s, including repairs. Aggregate symbol traffic can reach the number of active donors multiplied by that cap, plus SSH overhead on the network. This cap applies to bonded donor traffic, not the initial local-source uploads described below.

On a trusted LAN or tailnet, you can authorize a specific receiver interface
for faster UDP transfers. For example, this command permits UDP to `edge1`
and keeps `edge2` on SSH.

```bash
node skills/atp/scripts/fleet-seed.mjs --seed build@seed \
  --file /srv/releases/release.tar --sha256 "$RELEASE_SHA256" \
  --allow-udp deploy@edge1=100.80.0.1 deploy@edge1 deploy@edge2
```

Repeat `--allow-udp RECIPIENT=IPv4` for each authorized receiver. Use a
specific local address where that receiver can accept TCP control and UDP
symbol traffic on dynamically assigned ports. Direct traffic is unencrypted
outside a protected network such as Tailscale. SSH still launches the donors.
The pinned ATP engine probes each donor separately before enrollment and
can use an SSH stream when UDP is unreachable. The controller checks the
reported probe endpoints, port confirmations and fallback tunnel against
the selected interface before promoting the receiver. Its receipt includes
each launched donor's selected route. Unlisted recipients stay on SSH.

The default artifact size limit is 4 GiB. For larger archives, images, or datasets,
set `--max-bytes BYTES` once on the controller; it forwards the same limit to
initial seed uploads, remote file inspections, and bonded pulls. For example,
`--max-bytes 17179869184` permits an artifact up to 16 GiB. Oversized descriptors
and completion receipts are rejected. With `--source`, preparation rejects an
oversized file before copying it or contacting any host, and bounds the copy if
the source grows during preparation. The limit controls artifact bytes; allow
temporary disk space for the actual local snapshot and receiver staging.

For bonded pulls, the pinned codec can address 256 blocks per regular file.
The controller sizes these blocks from the verified file length or, until a
length is available, the configured byte limit. With 1,400-byte symbols the
bonded file ceiling is 20,214,835,200 bytes, even with a higher `--max-bytes`.
For a larger local file use `--source` with `--controller-only` and an
explicit byte limit. A rollout configured for bonded distribution rejects
an oversized local file before staging it or contacting hosts.
Larger blocks can increase memory and repair traffic. Use the exact release
size as the limit when starting from uninspected seeds. Each newly committed
copy must report the exact requested path and agree with the known byte count
before it can serve another host. A fresh inspection checks the descriptor’s
key identifier against a new random key delivered over SSH stdin.

Install the pinned ATP source build on all participating Unix hosts. Use `--atp /path/to/atp` if needed. The controller needs noninteractive SSH access and known host keys for the recipients. Each recipient needs its own SSH access to potential donors, including promoted recipients, plus write access to its destination. Donors must permit SSH remote port forwarding to loopback. Supply SSH aliases consistently across hosts. The controller disables SSH agent forwarding. If ATP explicitly reports that donor discovery failed before the receiver started, the controller can try a different donor for that recipient. Check `atp_fleet_preflight_failed` events for the rejected donor names. A later SSH disconnect can leave the file already published. In that case, the controller records the failure and leaves the recipient out of the donor pool.

If you don't know which hosts already have the release, list the fleet once and inspect it without sending data. Use `--discover` to repeat the inspection and fill the gaps from the copies it finds.

```bash
fleet=(--file /srv/releases/release.tar --sha256 "$RELEASE_SHA256" deploy@edge{1..4})
node skills/atp/scripts/fleet-seed.mjs --inventory "${fleet[@]}"
node skills/atp/scripts/fleet-seed.mjs --discover "${fleet[@]}"
```

Both modes require Python 3 and a matching ATP source build on the listed hosts. Omit `--seed` and `--resume`. Inventory also excludes `--source`. The `atp_fleet_inventory` JSON record lists verified `donors`, explicitly `missing` paths by host, `rejected` hosts and any `unstarted` inspections. Missing files are a normal inventory result. A conflict or inspection failure gives a nonzero exit and leaves that host untouched. Discovery checks the current files before scheduling pulls. Without a local source, insufficient donor capacity leaves missing hosts unstarted. Keep the artifact paths under exclusive control during inspection and transfer.

If you have a local release and no fixed seed list, supply the source and the entire fleet.

```bash
node skills/atp/scripts/fleet-seed.mjs --source ./release.tar "${fleet[@]}"
```

This enables discovery automatically. The controller verifies its snapshot,
checks all hosts, then uploads only enough initial copies to meet
`--min-donors` (one by default). It chooses missing hosts in argument order
and rechecks the path before each upload. A failed candidate stays failed
and the next missing host can supply its place. Each subsequent bonded pull
requires the full requested minimum. If the fleet already has enough copies,
no initial upload is needed.

For machines that cannot SSH to each other, run the same command with
`--controller-only`. The controller inspects every path, uploads missing
files through SSH-stdio and verifies each copy. No peer connections or UDP
listeners are needed. This costs one outbound copy per missing host. Use
`--jobs` for concurrency and omit peer, seed and discovery options.
Both modes count each host once. The final `controller_committed` count is
the portion of `committed` delivered directly. These uploads bypass the
bonded donor bandwidth limit.

Use `--source-bwlimit BYTES_PER_SEC` to cap the controller's combined ATP
data-byte rate across initial seed uploads, direct recovery and
`--controller-only` delivery. For example, `--source-bwlimit 10485760
--jobs 4` shares a 10 MiB/s budget among at most four source uploads.
Automatic discovery without recovery reserves shares only for the initial
copies it may need. Explicit seeds reserve at most the smaller of the seed
count and `--jobs`. Shares are fixed, so idle slots may leave some of the
budget unused. SSH and TCP framing are additional wire traffic.
The limit requires `--source` or `--source-dir` and enough bytes per second
to give each source slot at least one byte. The existing `--bwlimit` controls
peer donors independently. Without `--source-bwlimit`, controller uploads
keep their existing unlimited rate.

For a fleet split across networks, add `--source-fallback-after 2` to the
automatic `--source` command. If a recipient cannot reach its donors, the
controller can place a verified copy there and use it to reach other hosts
in that network. The number limits rejected peer attempts per recipient.
If all candidates are exhausted sooner and no pull is active, the controller
tries one direct placement and lets other recipients try the new donor.
Every direct placement rechecks the destination before sending.

Only ATP's explicit preflight failure before receiver startup permits this
fallback. A timeout, disconnect, conflicting report or failed transfer can
leave published bytes and never triggers another write. The controller
reports each rejection in `atp_fleet_preflight_failed` and marks direct
recovery attempts with `stage: "source_fallback"`. Omit `--min-donors` and
`--seed` for this mode. Automatic recovery is off by default.

To start from a release file on the controller, add `--source`. The controller also needs the pinned ATP source build; `--local-atp` selects its executable independently of the remote `--atp` path. Seeds need Python 3 for inspection:

```bash
node skills/atp/scripts/fleet-seed.mjs \
  --source ./release.tar --local-atp /usr/local/bin/atp \
  --seed deploy@edge1 --file /srv/releases/release.tar --sha256 "$RELEASE_SHA256" \
  --jobs 4 deploy@edge2 deploy@edge3 deploy@edge4
```

Before connecting, the helper streams the source into a private local snapshot and verifies the release digest. The snapshot uses the requested remote filename, so the original local name may differ. Allow temporary disk space for one artifact copy. All seed uploads read that same verified snapshot, even if the original source changes afterward. Each selected seed is inspected first: matching files are reused, missing files receive an outbound SSH-stdio upload, and conflicts or unavailable inspections fail without uploading. A successful upload must then pass a fresh descriptor check of the exact remote path, digest, and byte count before the seed can donate. The initial upload needs no ATP listener or inbound SSH access to the controller, and retains strict known-host checking and disabled agent forwarding. Repeat `--seed` to prepare more initial copies; uploads are bounded by `--jobs`. Omit recipients to prepare only the selected seeds.

The private staging directory also contains the wrapper that enforces SSH
host-key policy. If the system temporary filesystem is mounted `noexec`,
set `TMPDIR` to a private directory on an executable filesystem before
running the command. Its path must not contain a colon. Failure to prepare
or execute the wrapper stops the upload.

With explicit seeds the controller emits an `atp_fleet_seed` result per attempted seed and adds `seed_committed`, `seed_already_present`, `seed_failed`, and a `seed_unstarted` list to the summary. Failed seeds do not enter the donor pool. Successful seeds can still complete the remaining rollout. Any failed or unstarted seed makes the command exit unsuccessfully. An upload that disconnects after publication is not retried automatically. After ensuring remote work is idle, rerun the command to inspect and reuse any completed seed copy.

To continue an interrupted rollout, repeat the original recipient list and add `--resume`. This mode also requires Python 3 on each recipient:

```bash
node skills/atp/scripts/fleet-seed.mjs \
  --seed build@seed --file /srv/releases/release.tar --sha256 "$RELEASE_SHA256" \
  --resume --jobs 4 deploy@edge1 deploy@edge2 deploy@edge3 deploy@edge4
```

Before transferring, the controller inspects recipients with up to `--jobs` concurrent SSH commands. A fresh ATP descriptor must identify the exact regular file, name, size, and pinned digest. Matching recipients report `status: "already_present"`, skip the transfer, and become additional donors. Only an explicit missing-path result authorizes a new copy. A different digest, link, directory, inaccessible path, missing dependency, or failed SSH inspection reports a failure and leaves that recipient untouched; healthy recipients can still proceed. If every recipient already has the artifact, the run performs no transfers. The final JSON separates `committed`, `already_present`, `failed`, and `unstarted`, covering every requested recipient exactly once. Existing copies are verified from their current contents; old controller receipts are not needed.

Keep the artifact immutable on donor hosts and give the rollout exclusive access to destination paths until it finishes. Inspection and publication are separate operations, so another writer changing a path between them can invalidate the observation. `--resume` reuses complete files; it does not continue partial byte ranges. `--timeout SECONDS` bounds each inspection or pull separately. Cancellation stops new scheduling; both cancellation and per-command timeout drain the affected local SSH process groups, including ordinary proxy descendants. Other recipients can continue after a timeout. A remote transfer may outlive its SSH connection; inspect it and ensure the destination is idle before rerunning with `--resume`.

### Distribute a multi-file release from SHA256SUMS

Use a trusted checksum list to deliver files and nested application trees
into an absolute release directory. Each file gets its own fresh inventory, so
different machines can supply different parts of a release.

```bash
# Run from a checkout with release files under ./dist.
(cd dist && sha256sum bin/app assets/model.bin config/release.json > SHA256SUMS)
release=(--checksums ./dist/SHA256SUMS --dest /srv/releases/v42)
hosts=(deploy@edge1 deploy@edge2 deploy@edge3)

node skills/atp/scripts/fleet-seed.mjs "${release[@]}" --inventory "${hosts[@]}"
node skills/atp/scripts/fleet-seed.mjs "${release[@]}" --source-dir ./dist "${hosts[@]}"

# Obtain LIST_SHA256 independently from the trusted release record.
node skills/atp/scripts/fleet-seed.mjs "${release[@]}" --verify-only \
  --checksums-sha256 "$LIST_SHA256" "${hosts[@]}"
```

The list replaces `--file` and `--sha256`. Supply `--source-dir` in place
of `--source` to make local artifacts available for seeding. Without a
local directory, the fleet must already hold a verified copy of each file.
For outbound SSH only, combine `--source-dir` with `--controller-only`.
The controller inspects recipients even with explicit `--seed` hosts.

The controller validates the entire UTF-8 list before contacting any host.
Use one regular checksum file up to 8 MiB with standard unescaped GNU
text or binary rows. Names are relative POSIX paths of at most 4,095 UTF-8
bytes, with each component limited to 255 bytes. One leading `./` is
accepted, including ordinary `find`/`sha256sum` output. Shared directories
retain their exact spelling, and different directories may contain files
with the same basename. Absolute paths, empty or dot components,
backslashes, control characters, ATP staging and delta names, reserved
device names, case or Unicode aliases, and file/directory collisions are
rejected. Use `--checksums-sha256 HEX` during
distribution or verification to require a specific list before contacting
any host. The digest covers the exact file bytes including line endings.
The final `checksums_sha256` identifies the list used.

Native receivers create the required destination parents. Local snapshot
preparation rejects symlinks inside the source tree and rechecks parent
identities after copying. Remote inventory and whole-release verification
open each directory component without following symlinks; verification
also rechecks those identities before reporting success or activating the
release. Keep source and destination trees under exclusive control until
the rollout finishes, including their parent directories.

Files run in list order. For each file the controller verifies the local
snapshot if supplied and schedules up to `--jobs` concurrent recipients.
This bounds local staging to one file and keeps `--max-bytes` a per-file
limit. A conflict or failed transfer leaves other files eligible. Every
event identifies the destination file and its digest. The final
`atp_fleet_release_complete` record counts file/host pairs and lists
`failed_files`. Cancellation or a failure to clean up a snapshot stops
further files. Any failure or unstarted work produces a nonzero exit.

Artifact publication is per file. Use a fresh versioned release directory.
The optional activation step below switches consumers after whole-release
verification. The summary
lists `complete_hosts` and `incomplete_hosts` based on the individual
files verified during that run. To check a deployment again, `--verify-only`
reads every destination afresh and exits unsuccessfully if even one file
is missing, inaccessible or different. Verification uses one SSH call and
one Python 3 process per host for the whole list, with up to `--jobs` hosts
running concurrently. It streams each file through SHA-256, checks that
files and the directory remain unchanged during inspection, and binds the
response to a fresh request. It needs Python 3 on the hosts and does not
require an ATP executable. The `--timeout` applies to each host's whole
inspection and `--max-bytes` still applies to each individual file.
The per-host `atp_fleet_release_recipient` record includes the outcome of
every listed artifact. The summary retains file/host counts and adds
`unstarted_hosts` for inspections cancelled before they began, plus
`verified_releases` with each complete host's canonical directory and byte
count. Files
outside the list are left alone and do not affect verification.
A normal `--inventory` scan treats
missing files as expected. After ensuring remote writers have stopped,
repeat the distribution command to reuse completed files.

### Set executable and private file permissions

SHA256SUMS pins file contents. Specify permission bits explicitly when
deploying executable programs or files that need different access rules.
Use `--file-mode OCTAL` as a default for every listed file and repeat
`--path-mode OCTAL:RELATIVE_PATH` for individual overrides.

```bash
release=(--checksums ./dist/SHA256SUMS --checksums-sha256 "$LIST_SHA256"
         --dest /srv/app/releases/v42)
modes=(--file-mode 0644 --path-mode 0755:bin/app
       --path-mode 0600:config/private.json)
hosts=(deploy@edge1 deploy@edge2 deploy@edge3)

node skills/atp/scripts/fleet-seed.mjs "${release[@]}" "${modes[@]}" \
  --source-dir ./dist --activate /srv/app/current \
  --expect-current /srv/app/releases/v41 "${hosts[@]}"

# Check the same content and permission policy without repairing anything.
node skills/atp/scripts/fleet-seed.mjs "${release[@]}" "${modes[@]}" \
  --verify-only "${hosts[@]}"
```

Override paths must identify an exact listed file, with one optional `./`
prefix. Omit `--file-mode` to change only individually selected paths.
Modes accept three octal digits or a leading zero, retain owner-read
permission, and exclude world-write and special permission bits. The
policy covers regular files; directory access, ownership and ACLs follow
the destination's existing setup. Use `--verify-only` to inspect a mode
policy; the per-artifact `--inventory` scan does not accept mode options.

The controller starts permission preparation only after every file
placement succeeds on all deployment targets, including locally supplied
seed hosts. Each host verifies the entire release before changing any
mode, checks every proposed change first, and refuses to change a file
with multiple hard links. It applies modes through verified open file
descriptors, rehashes changed files, syncs selected files, and rechecks
file and directory identities. The controller's private source snapshot
stays read-only throughout transfer.

`--verify-only` and `--activate-only` check the requested modes without
applying them. Activation performs a fresh content and permission check
on every host before any switch, then verifies again under the host's
activation lock. Keep the same mode options when verifying or activating
a prepared release. Each proof and the final summary include
`file_modes_sha256`, identifying the ordered policy alongside the checksum
list's digest.

The summary's `permissions` section reports `prepared_hosts`,
`failed_hosts`, `unstarted_hosts`, and a completion status. Transfer counts
continue to describe file copies; `complete_hosts` additionally requires
successful permission preparation. A failure or cancellation produces a
nonzero exit and blocks activation. Permission changes are per file, so
an interrupted preparation can leave some requested modes applied. After
confirming remote work has stopped, rerun the distribution command to
revalidate content and finish the policy; already-correct modes are reused.

### Activate or roll back a complete release

Add `--activate /srv/app/current` to switch a symlink after distributing a
checksum release. Provide either `--expect-current TARGET`, containing the
exact text currently stored in that symlink, or `--expect-absent` for an
initial deployment. Existing relative targets such as `releases/v41` are
accepted as literal expectations. The new pointer stores the canonical
absolute release directory, resolving any ancestor aliases.

```bash
release=(--checksums ./dist/SHA256SUMS --checksums-sha256 "$LIST_SHA256"
         --dest /srv/app/releases/v42)
hosts=(deploy@edge1 deploy@edge2 deploy@edge3)

node skills/atp/scripts/fleet-seed.mjs "${release[@]}" \
  --source-dir ./dist --source-bwlimit 10485760 \
  --activate /srv/app/current --expect-current /srv/app/releases/v41 \
  "${hosts[@]}"
```

Every requested destination must finish distribution successfully. The
controller then rechecks every listed artifact on every host before it
starts any pointer changes. Each host checks its current pointer and hashes
the whole release again while holding an advisory lock, then atomically
renames a private symlink over the active pointer. Its canonical target and
verified byte count must still match that host's preceding verification,
so redirecting an ancestor alias between the two phases cannot change the
published target. A conflicting pointer,
regular file, directory, missing artifact or corrupt artifact cannot
authorize that host's switch. The active path must be outside the release
directory and its ancestors. Its parent directory must already exist.

Use `--activate-only` to switch an already distributed release without
transferring files. This also supports an explicit rollback using the older
release's trusted checksum list and the currently active target.

```bash
node skills/atp/scripts/fleet-seed.mjs \
  --checksums ./retained/v41/SHA256SUMS --checksums-sha256 "$V41_LIST_SHA256" \
  --dest /srv/app/releases/v41 --activate-only \
  --activate /srv/app/current --expect-current /srv/app/releases/v42 \
  "${hosts[@]}"
```

Activation never changes the retained release files or deletes an older
release. If the pointer already names the requested canonical directory,
the helper still rehashes all required files before reporting `already_active`.
After an interrupted invocation, ensure remote work has stopped and repeat
`--activate-only` to reconcile the current state. Never infer an unchanged
pointer from a disconnected SSH session.

The final summary's `activation` object reports `verified_hosts`,
`activated_hosts`, `already_active_hosts`, `failed_hosts`, `uncertain_hosts`
and `unstarted_hosts`. An activation error stops new switches and waits for
started calls to finish. A missing or invalid receipt leaves publication
uncertain. If pointer replacement succeeds but its parent-directory sync
fails, the receipt explicitly reports `status: "uncertain"`,
`published: true` and `durable: false`. The command exits unsuccessfully
unless every target is active with a verified receipt. It does not
automatically retry a write or reverse a successful switch.

The atomic operation is one pointer replacement on one host. Hosts can be
on different versions after interruption or partial failure. Readers that
need several files from one version should resolve or open the versioned
directory once and retain that directory while reading. Keep release
content and parent directories under exclusive control during verification
and activation. The persistent `.atp-activate-*.lock` file coordinates ATP
activators and must remain in place. It does not lock unrelated writers.
Successful `durable` evidence applies to the active pointer's parent
directory sync. Artifact durability follows the existing transfer behavior.
Unlisted files are outside the checksum list's verification scope.

With `--source-dir`, explicitly named seed hosts are also deployment targets
and participate in activation. Seeds that only supply existing remote data
are donors and are not activation targets. `--activate-only` accepts a host
list without source, seed or discovery flags. `--verify-only` and
`--inventory` remain read-only and exclude activation options.

### Prepare a piped upload for later delivery (Unix source builds)

`checkpoint prepare` can read standard input through EOF, verify its size
against `--max-bytes`, and retain the bytes and their SHA-256 before contacting
a receiver. Give the output its destination filename and use an existing
private spool directory:

```bash
set -o pipefail
install -d -m 700 "$HOME/.atp-spool"
tar -cf - ./project | atp checkpoint prepare --stdin --name project.tar \
  --spool-dir "$HOME/.atp-spool" --remote 192.0.2.10:8472 \
  --server-name receiver.example --peer-id backup --ca ./team-ca.pem
```

Check that the pipeline succeeded before sending. The checkpoint records the
bytes it received through EOF. Use the returned `checkpoint.directory` with
`atp checkpoint send DIRECTORY` and the same remote address, server name,
peer ID and trust configuration. A stalled producer can reach the input idle
timeout, and oversized or timed-out input does not publish a checkpoint.

### Transfer through an SSH-only connection (source builds)

When both Unix endpoints have this source build, use `--ssh-stdio` to send a
file or directory through one remote command, including on SSH servers with
TCP forwarding disabled:

```bash
atp send ./project user@receiver:/srv/inbox --ssh-stdio --exclude '.git/'
```

To pull from a remote Unix source through one SSH command, run:

```bash
atp pull user@sender:/srv/project ./inbox --ssh-stdio --exclude '.git/'
```

The remote account needs read access to the source. The local receiver verifies the result and keeps its completion receipt even if the SSH process later exits unsuccessfully. Add `--dry-run` to preview selected paths.

For a push, the local sender finishes source preflight before starting SSH. The remote ATP
process reads and writes protocol frames on the command's standard streams.
It needs a POSIX shell and write access to the destination. No ATP listener is
opened. The sender's JSON identifies this path as `ssh-stdio` and retains its
verified receipt if SSH exits unsuccessfully afterward.

For a remote ATP that only supports a listening receiver, a Unix sender can
use the existing SSH forwarding mode:

```bash
atp send ./project user@receiver:/srv/inbox --ssh-tunnel --exclude '.git/'
```

The SSH account needs permission for TCP forwarding to remote loopback. ATP
starts the receiver on a free loopback port and opens a second SSH session
for the data stream. The sender uses a private local socket. Regular files,
directories, selection rules, delta reuse and final receipt verification all
use the TCP transfer protocol. The sender records `path: "ssh"` in the JSON.
If an SSH process exits unsuccessfully after a verified receipt, the report
includes the receipt and the error, and the command exits unsuccessfully.

### Automatic transport for SSH pushes (source builds)

For a QUIC-first push, give the remote receiver its certificate and key paths.
Give the local sender the CA and the hostname covered by the certificate:

```bash
atp send ./project receiver.example:/srv/inbox --transport auto \\
  --server-cert /etc/atp/receiver.pem --server-key /etc/atp/receiver.key \\
  --ca ./team-ca.pem --server-name receiver.example
```

Add `--dry-run` to preview the selected files and permitted transports offline.
With `--allow-plaintext-fallback`, a confirmed pre-transfer failure can permit
TCP. RQ joins the retry order only when explicitly configured. Each attempt
starts a fresh one-shot receiver and uses its actual listening port. TLS trust
failures, lost SSH sessions, and uncertain transfer outcomes stop the operation.
If SSH fails after the sender has verified its receipt, the JSON preserves that
receipt and records the error. Check the exit status before retrying.

### Authenticated RQ control in the pinned source

Use `--rq-authenticated-control` with `--transport rq` to require authenticated
handshake and manifest negotiation, sequenced control frames, and UDP symbol
keys derived for the fresh transfer session. For an SSH target, the sender
starts the receiver with the same requirement and provisions a per-transfer
key over SSH stdin when you have not supplied a shared key:

```bash
atp send ./payload.bin user@receiver:/backups \
  --transport rq --rq-authenticated-control
```

For a directly addressed receiver, configure the same shared key on both
machines using `ATP_RQ_AUTH_KEY_HEX` or `--rq-auth-key-stdin`, and select the
option on both endpoints:

```bash
# Receiver, with the shared key already provisioned in its environment:
atp recv ./inbox --listen 0.0.0.0:8472 --once \
  --transport rq --rq-authenticated-control

# Sender, with the same shared key in its environment:
atp send ./payload.bin receiver.example.com:8472 \
  --transport rq --rq-authenticated-control
```

This mode authenticates possession of the shared key. Control and data travel
unencrypted. Matching peers can transfer a directory tree or a regular file
beyond the chunk-manifest limits using authenticated full-object transfer.
The sender checks the receiver's capability before sending that manifest.
For a bounded regular file, a matching destination can return a signed
already-in-sync receipt. Add `--rq-cdc-delta` on both peers for content-defined
chunk reuse, or `--rq-delta-chunks` for fixed-size chunk reuse. Authenticated negotiation requires delta support,
so `--no-delta` and `--rq-allow-unauthenticated-lab` conflict with the option.
It also requires explicit `--transport rq`, preventing an automatic transport
change from dropping the requirement. The v0.3.8 prebuilt binaries do not
provide this option.

### RQ logical-file commitments in the pinned source

RQ transfers that hash their input before sending now offer the shared Merkle
v2 format automatically. The commitment covers each logical file's relative
path, byte length, content identifier, and SHA-256 digest using an unambiguous
encoding. Receivers verify the reconstructed logical files before publishing
them, including files unpacked from combined objects or reassembled from
fragments. Successful completion proofs echo the verified root, and the sender
checks it against the root it retained.

This covers prehashed UDP transfers, prehashed reliable source streams,
authenticated full-object transfers, fixed-size and content-defined changed
chunks, and authenticated already-in-sync completion. The no-op path checks
the destination again before issuing its proof. These checks reuse existing
content-hashing passes; they do not add another read of the source file.
Authenticated delta sessions also bind the v2 negotiation and root records to
the handshake, transfer, and exact manifest or proof payload.

Older peers can continue with the legacy commitment. Once v2 is negotiated,
missing, malformed, or mismatched commitments fail verification. Compatibility
negotiation does not require v2 or prevent an attacker from stripping the entire
optional offer and response; use the strict control option above when control
authentication is required. The optimized path that hashes while streaming,
and bonded transfers, retain their existing commitment format. The v2 logical
file root does not itself commit filesystem metadata such as permissions or
symlink targets; existing metadata checks remain separate.

### Bandwidth limits for bonded source transfers

For example, limit each donor to 8 MiB/s with the pinned source build on the
receiver and every donor:

```bash
atp bond-pull /data/big.tar ./inbox \
  --donors ubuntu@h1,ubuntu@h2,ubuntu@h3 \
  --advertise 10.0.0.5:8473 --bwlimit 8388608
```

The three donors can send up to 24 MiB/s in aggregate. Each donor keeps one
encoded-data budget across its initial spray, every UDP socket, and all repair
rounds; reconnecting is a new donor session. Control-stream symbol frames
include their framing bytes in the budget. Enrollment and feedback remain
unthrottled. A zero limit is rejected, while omitting the flag leaves sends
unlimited. One bounded write or datagram may burst immediately, and extremely
low limits must fit the receiver's existing progress deadlines.

Rust embedders can use `transport_rq::BondedSendOptions` with
`donate_bonded_with_options`, `donate_bonded_over_control_with_options`, or
the initial-spray-only `donate_path_with_options`. Existing entry points keep
their unlimited defaults.
The fluent SDK builder accepts
`BondedTransfer::donate(source, address).donor_bandwidth_limit(Some(8388608))`;
passing `None` clears the cap. Receiver builders reject a donor cap instead of
silently ignoring it.

### Selective transfers in the pinned source

Use repeatable `--exclude` patterns to leave build output, caches, and other
unwanted paths out of a transfer. Preview the selected tree before sending:

```bash
atp send ./project 127.0.0.1:8472 \
  --exclude 'target/' --exclude '.git/' --exclude '*.tmp' --dry-run
```

To keep only `src/main.rs`, include its parent before the final exclusion:

```bash
atp send ./project 127.0.0.1:8472 \
  --include '/src/' --include '/src/main.rs' --exclude '*' --dry-run
```

The first matching rule wins. `--filter '+ PATTERN'` and `--filter '- PATTERN'`
can be mixed with either flag. Save one rule per line in a UTF-8 file and use
`--filter-from ./backup.rules` to insert it at that point in the argument order.
Blank lines and lines beginning with `#` are ignored. SSH pulls read the rule
file locally and send its expanded patterns to the remote sender. Both hosts
need source builds for include rules. For example:

```bash
atp pull storage:/srv/project ./backup --filter-from ./backup.rules --dry-run
```

Remove `--dry-run` to send that selection to a listening receiver. The same
selection works with `--transport rq`, `quic`, and `auto`; those transports
keep their normal authentication and TLS requirements.

| Pattern | Meaning |
|---------|---------|
| `target/` | Skip directories named `target` at any depth, including their contents |
| `*.tmp` | Skip matching basenames at any depth |
| `/secrets.json` | Skip only `secrets.json` directly inside the source root |
| `assets/**` | Skip paths under `assets`, relative to the source root |

Patterns support `*`, `?`, and `**`. A leading or internal slash anchors a
pattern to the source root; a trailing slash selects directories. Quote globs
so the shell passes them to ATP unchanged. The source directory's own name
is outside this relative namespace.

Excluded directories are pruned before their children are read or validated.
Selection also precedes metadata capture, hardlink discovery, packing,
hashing, and delta preparation. Dry-run output and source byte limits use the
selected entries. Physical empty directories can still be transferred;
excluding all children of a nonempty directory does not manufacture an empty
directory entry. A directory with every child excluded remains a valid empty
root transfer. Excluding an explicitly named single file returns an error
before connecting.

Exclusions do not delete paths already present at the receiver. The library's
additive filtered send and integrity-root APIs also accept ordered
`FilterSet` rules; existing APIs keep their unfiltered defaults.

The [native SDK](https://github.com/Dicklesworthstone/asupersync/blob/main/src/net/atp/sdk/native.rs)
accepts these rules through `send_path_filtered` and
`send_path_with_progress_filtered`, with corresponding `spawn_send_path_filtered`
and `spawn_send_path_with_progress_filtered` methods for scoped sends.

### Large TCP directories and delta plans (source builds)

Matching current source builds can transfer directory manifests, delta chunk
requests, and completion receipts larger than one TCP control frame. Each
logical JSON message is bounded to **16 MiB**, with **256 KiB fragments** and
at most 64 fragments. The existing **1 MiB encoded-frame limit** remains in
place. File contents continue streaming through bounded buffers to staging on
disk; the control-message limit is separate from `--max-bytes`.

Both peers must support and explicitly negotiate this profile. Small messages
keep their existing format for older peers. If only optional delta detail
exceeds the older peer's one-frame budget, the sender leaves that detail out
and uses verified full transfer. Optional detail exceeding the new aggregate
budget also falls back to full transfer. A mandatory file list that needs
segmentation fails explicitly before file data is sent when the peer does not
support it. Receivers also check that the final destination-path list will fit
the applicable receipt limit before publishing files.

Ordinary `atp pull` benefits through its TCP-over-SSH path when **both the local
receiver and remote ATP sender use matching upgraded source builds**. The
network hop remains encrypted by SSH. These extensions do not change the RQ
or QUIC control protocols, and they are not included in the **v0.3.8 prebuilt
binaries**; updating this repository's source pin does not publish new binaries.

A later receipt-delivery failure can still follow successful publication.
The TCP outcome APIs and SSH pull preserve the complete local commit report,
including when an earlier receipt fragment was sent before a later write
failed; inspect that report before retrying.

### Retained transfer outcomes in the pinned source

For ordinary file and directory sends, `NativeTransferClient::open_send_path`
and `open_send_path_filtered` return a scope-owned `NativeSendOperation`.
`progress()` reads one current snapshot; `terminal()` polls completion without
waiting; `finish().await` and `cancel_and_wait(reason).await` wait for worker
retirement. Dropping an unfinished operation requests cancellation, and its
scope owns the drain. Dropping only a pending `finish` wait leaves the operation
available to await again.

The returned `NativeSendTerminal` keeps `join` and `outcome` separately. A late
cancelled join can coexist with a successful, verified peer receipt in
`outcome`. Inspect both before retrying. Full byte progress does not establish a
commit, and an absent or failed outcome does not establish remote rollback.
Existing `NativeSendTask` methods retain their original API.

Native SDK receivers can use `NativeReceiver::receive_with_outcome` or
`spawn_with_outcome` to retain complete verified local publication even when
the final Proof exchange or staging cleanup fails. The `NativeReceiveOutcome`
contains the local `report`, an independent `receipt_error`, and an independent
`cleanup_error`. The listener and admission slot remain owned until the native
operation finishes its receipt exchange and cleanup. Scoped calls still expose
canonical task join errors separately from the inner transport outcome.

The same behavior is available through the native QUIC transport's
`receive_path_with_outcome` and `receive_on_endpoint_with_outcome`, with explicit
options variants. `into_result()` restores the original report/error behavior,
giving a receipt error precedence over a later cleanup error. Retain the report
before consuming that projection when local commitment matters. A receipt with
no reported error preserves the existing bounded retry behavior; it does not
independently prove that the sender observed it. Earlier failures can still
follow partial publication without producing a complete report.

For native SDK uploads, keep both terminal facts when deciding whether to
retry: `finish()` retains the canonical task result, while
`retained_report()` can expose a known peer commit and any spool-cleanup
failure after a cancelled join. It is populated only when the upload returned
its report; cancellation or a panic before that point cannot manufacture a
receipt.

TCP receivers can opt into `receive_once_with_outcome` or
`receive_connection_with_outcome`. Their `ReceiveOutcome` contains the complete
local `report` and an independent `receipt_error`. This preserves verified
publication when the final receipt cannot be encoded or delivered. Calling
`into_result()` restores the original receive error behavior; retain the report
first if local commitment matters. A successful receipt write still does not
prove that the sender received it. Earlier failures can leave a partially
published multi-file transfer without a complete report.

### Pull files and directories over SSH (source builds)

`atp pull` is source-build functionality; the v0.3.8 prebuilt binaries do not
include it. Use matching source revisions on both machines. The remote SSH
account needs `atp` on its PATH, or an explicit `--remote-atp PATH`:

```bash
# Pull a directory, skipping Git metadata and capping the sender at 8 MiB/s.
atp pull user@host:/data/project ./dest --exclude=.git/ --bwlimit=8388608

# Read the remote source and print its plan without creating ./dest.
atp pull user@host:/data/project ./dest --exclude=.git/ --dry-run
```

The directory arrives as `./dest/project/`; a single file arrives under its
basename. Existing receiver-only files remain in place. Delta reuse is enabled
by default, so repeating the pull transfers changed data; `--no-delta` requests
the full selection. Repeat `--exclude` for additional patterns. `--max-bytes`
bounds the selected source size on both endpoints, and `--compress zstd`
requires codec-enabled source builds on both.

ATP starts a local loopback receiver and requests an SSH reverse forward on
remote loopback. The remote sender uses TCP through that tunnel; SSH authenticates and
encrypts the network hop. The SSH server must permit reverse port forwarding.
`--ssh-forward-port PORT` selects another remote loopback port if the default
port is occupied. Remote paths are literal, with no expansion of `~`, variables,
or shell globs.

The default `--remote-shell auto` probes for Windows OpenSSH and otherwise uses
a POSIX shell. Select `--remote-shell posix` or `--remote-shell powershell` to
choose the interpreter explicitly. `--accept-timeout-secs` defaults to 60 and
bounds startup and remote source hashing before connection, as well as a
dry-run; automatic shell detection has its own timeout of that duration.
`--idle-timeout-secs` also defaults to 60 and bounds gaps between receiver
protocol frames and the wait for the remote sender to exit after receipt.

The final `atp_pull` JSON includes `committed`, the local `receiver` receipt,
the remote `sender` report when available, and `remote_exit_ok`. A late SSH
error can produce a nonzero exit with `committed: true` and
`delivery_uncertain: true`; the verified local receipt is retained so callers
can inspect delivery before deciding to retry. A receive error without a
receipt also sets `delivery_uncertain: true`: `committed: false` means no
confirmed receipt, and does not guarantee that no files were published.

The bundled report checker accepts this combined pull report directly:

```bash
atp pull user@host:/data/project ./dest > pull.json 2> pull.log
skills/atp/scripts/check-report.sh pull.json
```

A passing verdict requires a confirmed local commit, a successful remote exit,
and matching sender/receiver transfer IDs, transports, integrity flags and
reported byte/file totals. A late SSH failure or uncertain delivery remains a
failed verdict even when local files were committed. Inspect the retained
receipt and destination before retrying; keep the pull command's exit status
and diagnostics as well as its JSON. Dry-run plans are not transfer receipts.

---

### Authenticated live transfers and durable recovery (source builds)

The standalone Unix binary now includes the maintained live-transfer command:

```bash
atp live --help
atp live serve --config /srv/atp/receiver.json
atp live send --config /srv/atp/sender.json --input /srv/atp/source.bin
```

Provision the explicit JSON settings, certificate chains, trust roots, private
keys, and client certificate allowlist described in the upstream
[live-transfer configuration guide](https://github.com/Dicklesworthstone/asupersync/blob/717afb4d736317c05ba0c785de2e55adc55b1144/docs/atpd_live.md).
Its `atpd-live` examples can also be invoked as `atp live`. Both peers require
fresh mutual TLS authentication; the verified client certificate selects its
private receiving inbox. The peer cannot choose a destination path. The
receiver verifies the completed stream and synchronizes a no-clobber file
publication before sending final Proof. Reports retain local publication state
separately from interrupted Proof delivery.

The same command group exposes `send-resumable`/`serve-resumable`,
`send-checkpointed`/`recover-proof`, and sender/receiver journal commands.
Each uses explicit session, attempt, storage, and recovery settings; choose the
matching workflow and inspect its `--help` before enabling it. See the upstream
[resumable CLI guide](https://github.com/Dicklesworthstone/asupersync/blob/717afb4d736317c05ba0c785de2e55adc55b1144/docs/atpd_live_resume_cli.md)
and [persistent receiver guide](https://github.com/Dicklesworthstone/asupersync/blob/717afb4d736317c05ba0c785de2e55adc55b1144/docs/atpd_receiver_journal.md).

This command group uses distinct TCP/mTLS live profiles. It is available in the
current Unix source build; it is not part of the v0.3.8 prebuilt release or the
Windows command surface. The source integration still needs its authorized RCH
compilation and executable-transfer receipts; documentation is not evidence of
runtime validation.

#### Native authenticated downloads

The destination can now initiate a live download over mutual TLS. The source
operator selects the file locally, and the downloader selects a new output:

```bash
# Source host: serve one explicitly selected file to one authorized connection.
atp live serve-source --config /srv/atp/source.json --input /srv/atp/export.bin

# Destination host: connect outward and publish into an existing private directory.
atp live pull --config /srv/atp/download.json --output /srv/atp/downloads/export.bin
```

Use the receiver settings for `source.json` and sender settings for
`download.json`, as described in the
[authenticated download guide](https://github.com/Dicklesworthstone/asupersync/blob/dd87d61463548c301fb800b05d86f361aae53e39/docs/atpd_live.md#destination-initiated-authenticated-download).
The source's configured client certificates authorize access to that selected
file. The downloader verifies the server's chain and expected name.
The distinct `atp-live-pull/1` profile carries no remote path selector.

`--output` must name an absolute, new file in a private Unix directory.
Existing files and symlinks are refused; publication also refuses replacement
if a destination appears during the transfer. The client verifies the complete
stream and actual staging bytes, synchronizes file and directory publication,
and then writes final Proof. The source succeeds only after receiving that
Proof. Both endpoints print their actual result and confirmed runtime drain.

A failed final exchange can leave a complete local file, so the pull result
retains publication state and its private staging path separately from transfer
success. SIGINT/TERM cancels and joins the owned attempt, including any started
commit. This first native pull profile handles one selected byte stream and one
connection attempt; it does not automatically resume, retry, browse remote
paths, or mirror directories. Ordinary SSH file/directory pull remains available
as `atp pull`.

#### Verify live transfer reports

Use `--stream` on the saved JSON lines from `live serve`, `live serve-source`,
or `live pull`. Readiness and clean shutdown are lifecycle events. A passing
stream requires at least one completed transfer. For `live send`, the
single `send_result` can go directly into the checker. Retain the command
exit status as well, since the sender emits its result before runtime shutdown.

To verify both ends of one transfer, select the corresponding terminal records
from each log. For example, after an authenticated download:

```bash
jq -c 'select(.event == "source_result")' source.ndjson > source-result.json
jq -c 'select(.event == "pull_result")' download.ndjson > pull-result.json
skills/atp/scripts/check-report.sh --pair live source-result.json pull-result.json
```

The same command accepts a `send_result` and its matching `completion` for a
push. It checks that the receiving side reported durable publication and wrote
final Proof, that the sending side received Proof, and that their receipts
agree on the stream nonce, integrity chain, SHA-256, epoch count and byte
count. A local commit with interrupted Proof delivery returns a failed
verdict. A successful status query or recovery observation alone supplies no
transfer verdict.

#### Inspect an authenticated resumable session

Native Unix builds expose owner-bound status through `atp live status`.
Enable it explicitly on the shared receiver:

```bash
atp live serve-resumable --config /srv/atp/receiver.json \
  --max-sessions 32 --max-sessions-per-client 16 \
  --max-session-keys 128 --attempts-per-session 8 --allow-status-queries

atp live status --config /srv/atp/sender.json --stream-nonce STREAM_NONCE_HEX
```

The same flag also works with `serve-durable` and `serve-journaled`, alongside
their required ledger/catalog options. Status defaults to disabled. Both
endpoints use the existing explicit mutual-TLS settings, and the verified
client certificate determines which session the caller can inspect.

Replace `STREAM_NONCE_HEX` with the original session's exact 64 hexadecimal
digits. Resumable, checkpoint, and journal sender reports now include
`transfer.stream_nonce`, retaining the chosen or saved identifier through
cancellation and failed recovery. To list identifiers from retained output:

```bash
jq -r 'select(.transfer.stream_nonce != null) | .transfer.stream_nonce' /srv/atp/attempts.jsonl
```

`unknown`, `active`, `idle`, and `retired` describe the current receiver
process. An active snapshot can lag the worker, and `unknown` does not establish
that an earlier process never accepted or committed the transfer. Queries do
not restore disk history, allocate sessions, consume transfer attempts, or
extend retention. They share the listener's connection limit, so leave
headroom for queries during transfers.

A successful status command confirms its authenticated observation. A
receiver's stored commit receipt remains separate from the sender's final
Proof; use the original recovery workflow after an uncertain delivery.
The client cancels and joins its owned query on SIGINT/TERM and reports
confirmed runtime drain. See the
[authenticated status guide](https://github.com/Dicklesworthstone/asupersync/blob/d0eb8d07176141def55eba8d3e1c843592ca35f4/docs/atpd_live.md#authenticated-retained-session-status)
for configuration, observations, and shutdown behavior.



## Command Reference

`atp` has four subcommands. Run any of them with `--help` for the full flag list.

### `atp send <SOURCE> <TARGET>`

Send a file or directory tree. `TARGET` is `host:port` (a listening `atp recv`/
`atp serve`) or `user@host:/path` (SSH bootstrap: atp starts a remote receiver over
ssh, then streams over the chosen transport).

```
--transport auto|tcp|rq|quic   Transport (default tcp; rq = RaptorQ/UDP;
                               auto = quic→rq→tcp, needs --no-delta; delta-enabled auto sends TCP only)
--rq-auth-key-hex HEX          Per-symbol auth key (or ATP_RQ_AUTH_KEY_HEX)
--rq-allow-unauthenticated-lab Lab tier: explicitly disable symbol auth
--ca PATH --server-name NAME   QUIC: verify the receiver's TLS certificate
--bwlimit BYTES_PER_SEC        Hard pacing cap (quic/auto transports)
--max-bytes N                  Transfer size ceiling (default 4 GiB; raise for bigger)
--workers N                    Parallel workers (default 4)
--symbol-size N                RaptorQ symbol size (default: 1400 on rq; auto-sized to fit a QUIC datagram on quic)
--repair-overhead X            Proactive repair factor (e.g. 1.1 = +10% repair symbols)
--rq-round0-loss-pct P         Size round-0 repair for an expected loss rate
--streams N                    UDP fan-out sockets for the symbol spray
--dry-run                      Print the transfer plan as JSON; send nothing
--no-delta                     Force whole-object transfer (skip delta re-sync)
```

### `atp recv <DEST>` / `atp serve <DEST>`

Receive into `DEST`. `recv --once` handles a single transfer and exits; `serve` is
the persistent daemon-style form of the same thing.

```
--listen ADDR:PORT             Bind address (default 0.0.0.0:8472)
--transport tcp|rq|quic        Must match the sender's data plane
--once                         Exit after one transfer (recv)
--server-cert PATH --server-key PATH   QUIC: TLS certificate + key to present
--rq-auth-key-hex HEX          Per-symbol auth key (must match sender)
--max-bytes N / --workers N / --symbol-size N   As on the sender (symbol size must match;
                               automatic when neither end sets it, since the defaults agree per transport)
```

Note on ports: the receiver's delta-planning sidecar listens on **listen-port + 1**
(e.g. `8472` → sidecar `8473`). If a firewall blocks it, transfers still work; the
sender logs a warning and falls back to full-object transfer. This sidecar is
currently plaintext, unauthenticated, serial, and lacks a message-size cap; do not
expose it to untrusted networks. Use `--no-delta` on both ends or restrict the port
to trusted senders.

### `atp bond-pull` / `atp bond-recv` / `atp bond-donate`

Multi-donor bonding (binaries after v0.3.7). `bond-pull` is the one-command
orchestrator, run on the receiving machine:

```
atp bond-pull <SRC-ON-DONORS> <DEST> --donors user@h1,user@h2,…
    --advertise IP:PORT            Control address donors dial — explicit; a
                                   wildcard --listen with no --advertise fails closed
    [--listen 0.0.0.0:8473] [--udp-bind IP] [--remote-atp PATH]
    [--remote-shell auto|posix|powershell] [--ssh-option OPT]*
    [--descriptor-timeout-secs N] [rq tuning + auth flags as on atp send]
```

It fetches the transfer descriptor from the first donor over ssh, runs the
bonded receiver in-process, and ssh-launches one `bond-donate` per host with
a per-transfer auth key (or your `--rq-auth-key-hex`). The manual legs:

```
atp bond-recv <DEST> <SOURCE> --expect-donors N [--listen ...] [--udp-bind IP]
    # <SOURCE> = local byte-identical copy, used only to derive the descriptor
    # (never transmitted; enrollment fail-closes on any mismatch)
atp bond-donate <SOURCE> --to <RECEIVER-CONTROL-HOST:PORT>
    # donor identity (index/count) is assigned server-side at enrollment;
    # exits nonzero unless the receiver actually committed
```

The receiver's JSON report adds `enrolled_donors`, per-donor `donor_ingress`
(symbols received/accepted/duplicates), and `reallocated_repair_windows`.

### `atp rq-keygen`

Print a fresh 32-byte symbol-authentication key as hex. Share it with both ends
(e.g. via your secrets manager) and pass it as `--rq-auth-key-hex` or
`ATP_RQ_AUTH_KEY_HEX`.

### Encrypted-tier example (QUIC + TLS 1.3)

```bash
# Receiver: present a TLS certificate (any serverAuth-EKU leaf works: step-ca,
# mkcert, or your internal CA)
atp recv ./inbox --listen 0.0.0.0:8472 --transport quic --once \
  --server-cert cert.pem --server-key key.pem

# Sender: verify that certificate; fail-closed, no skip-verify option
atp send ./dataset receiver.example.com:8472 --transport quic \
  --ca ca.pem --server-name receiver.example.com
```

That's the whole invocation. Symbol sizing is automatic per transport (QUIC picks
the largest symbol that fits one datagram; an explicitly oversized `--symbol-size`
still fails closed with a clear error). No `--rq-auth-key-hex` is needed: QUIC's
TLS 1.3 AEAD already authenticates every symbol datagram, and atp prints a notice
if you pass one anyway. In v0.3.7 the CLI does **not** load system roots into this
QUIC verifier, despite the current `--help` text; pass `--ca` explicitly.

---

## Limitations

Read this section before deploying:

- **Encrypted clean-large is rsync's turf today.** On pristine gigabit links moving
  huge single files, rsync-over-ssh beats atp's QUIC tier by ~1.5× (and ~1.3–1.6×
  on big trees). This is a known architectural frontier (userspace QUIC vs kernel TCP)
  with active work; the plaintext/authenticated tiers do not have this gap.
- **Sender memory on lossy links.** The fountain encoder's forward-repair state can
  peak at ~10× rsync's RSS on 2–10% loss cells. Recent receiver examples range from
  ~12 MB for a 5 GB encrypted stream to ~49 MB on a large/lossy cell. If your sender
  is memory-starved *and* your link is lossy, budget for it.
- **Linux is the primary benchmark platform.** The benchmark matrix and production
  hardening are Linux (epoll/io_uring). macOS (kqueue) and native Windows x64
  (MSVC) are supported release targets, but neither has been through the same
  benchmark gauntlet as Linux.
- **Not an rsync drop-in.** No `--exclude` filters, no `--delete`, no permissions-
  preserving mirror mode semantics beyond what the manifest carries. atp moves data
  fast and verified; it is not (yet) a full mirroring toolchain.
- **Transfers above 4 GiB need `--max-bytes`** raised explicitly (a deliberate
  fail-closed default).
- **`--transport auto` restricts itself to TCP while delta planning is enabled**
  (the default). Explicit `--transport rq` / `--transport quic` work fine with
  delta on (the planner simply falls back to full-object transfer when the
  receiver has no delta state), but `auto`'s QUIC→RQ→TCP ladder only engages
  with `--no-delta`.
- **`auto --no-delta` is not a security policy.** It falls back after any transport
  error, including QUIC certificate failures and RQ authentication failures, and can
  ultimately select plaintext TCP. Pin `--transport quic` or `--transport rq` when
  downgrade is unacceptable.
- **RQ HMAC does not protect its control plane.** Symbols are authenticated, but the
  TCP handshake/manifest/feedback transcript and the delta sidecar are not. Use the
  QUIC tier or an authenticated tunnel on hostile networks.
- **SSH bootstrap exposes its generated RQ key in process arguments.** The key is
  short-lived, but local process observers on either host can see it. Prefer direct
  QUIC or supply RQ keys through `ATP_RQ_AUTH_KEY_HEX` where that threat matters.
- **Nightly Rust for source builds.** Prebuilt binaries don't care, but building
  from source uses the nightly toolchain pinned by the asupersync tree.

---

## Troubleshooting

### "RQ transport requires symbol authentication"

The RaptorQ/UDP transport refuses to run unauthenticated unless you explicitly opt
into the lab tier. Either share a key (`atp rq-keygen` → `--rq-auth-key-hex` on both
ends), use the `user@host:/path` SSH bootstrap (atp generates a per-transfer key for
you over the ssh channel), or, on a trusted lab link only, pass
`--rq-allow-unauthenticated-lab` on both ends.

### QUIC handshake fails with a certificate error

That's the point: the sender verifies the receiver's certificate chain, hostname,
and validity, and there is no `--insecure` bypass. Make sure `--ca` points at the CA
that signed the receiver's `--server-cert`; v0.3.7 does not load system roots for
this CLI path. Also ensure `--server-name` matches a SAN in that certificate
(`--server-name` defaults to the target host).

### "transfer exceeds maximum size (N > 4294967296 bytes)"

Raise `--max-bytes` on **both** ends (e.g. `--max-bytes 6442450944` for a 6 GiB
ceiling). The default is a fail-closed guard, not a hard capability limit.

### "max_datagram_size (1200) must be at least symbol_size (…) + the 56-byte authenticated envelope header"

The QUIC transport carries one symbol per 1200-byte datagram, and each symbol
wears a 56-byte envelope. Since v0.3.7 the QUIC symbol size is chosen
automatically, so this error only appears when you **explicitly** pass
`--symbol-size` larger than 1144 with `--transport quic`. Drop the flag (or use
≤ 1144 on both ends). On older releases the flag was required; upgrade instead.

### Transfers are slow in a debug build

Always use release binaries. Debug-profile RaptorQ decode is orders of magnitude
slower at large block counts; the released artifacts and
`scripts/build-atp.sh` are release builds.

### `Address already in use` right after a previous run

The previous socket is in TIME_WAIT. Wait a few seconds or bind a different
`--listen` port.

---

## FAQ

### What does "atp" stand for?

Asupersync Transfer Protocol. It began as the file-transfer subsystem of the
[asupersync](https://github.com/Dicklesworthstone/asupersync) async runtime and
earned a standalone CLI.

### Why is it faster than rsync? Really?

On lossy/latent links: fountain coding converts loss from a round-trip problem into
a bandwidth problem, and a purpose-built congestion controller (delivery-rate
sampling + gain cycling) keeps the pipe full without collapsing it. On clean links:
a paced reliable stream at line rate, 1-RTT setup, and packed small-file trees. The
[benchmark section](#benchmarks-atp-vs-rsync) links the full evidence ledger; every
number is a SHA-verified median against optimally-flagged rsync, and the cells rsync
still wins are listed right next to the ones it doesn't.

### When should I still use rsync?

Encrypted transfers of huge single files over pristine fast links (atp's honest
losing cell today); workflows that need rsync's filter/delete/mirror semantics; or
anywhere you can't run an atp binary on both ends.

### Is my data verified even on the lab tier?

Yes. SHA-256 verification and fail-closed commit are structural and apply on every
tier. They prove the received bytes match the received manifest; only QUIC/TLS also
authenticates that manifest to the certificate identity. Lab TCP/RQ permits active
MITM substitution, and RQ HMAC protects symbol payloads but not its control
transcript. The encrypted tier authenticates everything with TLS 1.3 AEAD and
certificate verification.

### Does it work over the public internet?

Use the explicit QUIC/TLS tier on the public internet. Raw RQ's UDP symbols can be
HMAC-protected, but its TCP control transcript and delta sidecar are not yet
authenticated; use it only on a trusted network or through an authenticated tunnel.
The `user@host:/path` SSH bootstrap needs ssh access plus an `atp` binary on the
remote host (point `--remote-atp` at the binary if it isn't on `PATH`). NAT-traversal
machinery exists in the underlying stack but is not wired into the CLI yet; today
you need a reachable address or ssh.

### Why does the sender use more memory than rsync on lossy links?

That memory is outstanding fountain-repair state that lets atp converge at 10% loss
where single-stream TCP grinds. Receiver memory is lower than the sender's in these
measurements, but is workload-dependent (~12–49 MB in the examples cited above).

### Where do I file bugs?

https://github.com/Dicklesworthstone/atp/issues (CLI/distribution issues) or the
[asupersync issue tracker](https://github.com/Dicklesworthstone/asupersync/issues)
for protocol/engine internals. Bug reports are genuinely welcome.

---

## Relationship to asupersync

This repository is the **product/distribution home** for the `atp` CLI: README,
installer, release automation, and a pin (`UPSTREAM_REV`) of the exact
[asupersync](https://github.com/Dicklesworthstone/asupersync) commit each release is
built from. The canonical source (`src/bin/atp.rs`, `src/atp/`, `src/net/atp/`,
`src/raptorq/`, the benchmark harness, and the evidence ledger) lives in asupersync
and is developed there. Release binaries here contain *only* the `atp` tool, built
with `cargo build --release --locked --bin atp --features atp-cli`.

atp inherits asupersync's engineering discipline: structured concurrency (every
transfer task is owned by a region that closes to quiescence), cancel-correctness
(an interrupted transfer drains cleanly and never exposes unverified output), and
deterministic lab testing (the congestion-controller changes above were gated by a
deterministic network lab before ever touching a wire).

---

## Contributing

> *About Contributions:* Please don't take this the wrong way, but I do not accept outside contributions for any of my projects. I simply don't have the mental bandwidth to review anything, and it's my name on the thing, so I'm responsible for any problems it causes; thus, the risk-reward is highly asymmetric from my perspective. I'd also have to worry about other "stakeholders," which seems unwise for tools I mostly make for myself for free. Feel free to submit issues, and even PRs if you want to illustrate a proposed fix, but know I won't merge them directly. Instead, I'll have Claude or Codex review submissions via `gh` and independently decide whether and how to address them. Bug reports in particular are welcome. Sorry if this offends, but I want to avoid wasted time and hurt feelings. I understand this isn't in sync with the prevailing open-source ethos that seeks community contributions, but it's the only way I can move at this velocity and keep my sanity.

---

## License

MIT License (with OpenAI/Anthropic Rider). See [`LICENSE`](./LICENSE).
